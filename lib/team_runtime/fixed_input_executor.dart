import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart';
import 'package:crypto/crypto.dart';

import 'project_store.dart';

String _digest(List<Object?> fields) =>
    sha256.convert(utf8.encode(jsonEncode(fields))).toString();

/// Already authorized, host-assembled text. No history, tools or session state.
final class FixedInput {
  FixedInput(this.text, {required this.model, required this.maxTokens}) {
    if (text.isEmpty || model.trim().isEmpty || maxTokens <= 0) {
      throw ArgumentError('Invalid fixed input');
    }
  }

  final String text;
  final String model;
  final int maxTokens;

  String get inputDigest => _digest(['fixed-text-v1', text]);

  ModelRequest get _request => ModelRequest({
    'model': model,
    'messages': [
      {'role': 'user', 'content': text},
    ],
    'max_tokens': maxTokens,
    'stream': true,
  });
}

/// Evidence for the host, not authorization to publish or a price. Usage is
/// cumulative: message_delta replaces fields from message_start. An absent
/// field remains absent; only a trusted cost receipt can release the hold.
typedef FixedReply = ({
  String callId,
  String? requestId,
  String text,
  Map<String, Object?> usage,
});

/// One per local project host. Control commands and settlement go through
/// [gate]; the HTTP submission is available only on the synchronous stack.
final class FixedInputExecutor implements TeamExecutor {
  FixedInputExecutor(this.store, ApiConfig route)
    : _simulate = null,
      _client = AnthropicClient(
        ApiConfig(
          baseUrl: route.baseUrl,
          apiKey: route.apiKey,
          authToken: route.authToken,
          idleTimeout: route.idleTimeout,
          maxRetries: 0,
        ),
        httpClient: () => HttpClient()..findProxy = (_) => 'DIRECT',
      );

  final ProjectStore store;

  /// Offline transport: no client, credentials, sockets or HTTP fallback. Only
  /// the fixed body is delivered, at the same last cancellable handoff.
  FixedInputExecutor.local(this.store, String Function(String) respond)
    : _simulate = respond,
      _client = null;

  final String Function(String)? _simulate;
  final AnthropicClient? _client;
  Uri get messagesUri => _client?.messagesUri ?? Uri.parse('local:fixed-v1');
  late final gate = StartGate(store, this);
  final _active = <String, CancelToken>{};
  ({QueuedAction ticket, CancelToken cancel, void Function() send})?
  _submission;

  String requestDigest(
    FixedInput input,
    TaskRef target, {
    required String run,
    required int ordinal,
  }) => _digest([
    'fixed-messages-v1',
    store.projectId,
    target.task,
    target.revision,
    target.epoch,
    run,
    ordinal,
    input.inputDigest,
    messagesUri.toString(),
    input._request.body,
  ]);

  /// Null means no handoff. Once submitted, even a failed or interrupted
  /// transport leaves the call pending until the host reconciles it.
  Future<FixedReply?> execute(QueuedAction ticket, FixedInput input) async {
    if (input.inputDigest != ticket.inputDigest ||
        requestDigest(
              input,
              ticket.target,
              run: ticket.run,
              ordinal: ticket.ordinal,
            ) !=
            ticket.requestDigest) {
      throw StateError('DIGEST_MISMATCH');
    }
    if (!store.isReady(ticket)) return null;
    final cancel = CancelToken();
    String? id;
    String? requestId;
    final text = StringBuffer();
    final usage = <String, Object?>{};
    var stopped = false;
    try {
      final simulate = _simulate;
      if (simulate != null) {
        _submission = (
          ticket: ticket,
          cancel: cancel,
          send: () => text.write(simulate(input.text)),
        );
        try {
          id = gate.start(ticket);
        } finally {
          _submission = null;
        }
        if (id == null) return null;
        return (
          callId: id,
          requestId: null,
          text: text.toString(),
          usage: const <String, Object?>{},
        );
      }
      final stream = _client!.streamOnce(
        input._request,
        cancel: cancel,
        commit: (send) {
          _submission = (ticket: ticket, cancel: cancel, send: send);
          try {
            id = gate.start(ticket);
          } finally {
            _submission = null;
          }
        },
      );
      await for (final event in stream) {
        cancel.check();
        switch (event['type']) {
          case 'message_start':
            final message = event['message'] as Map;
            requestId = message['_request_id'] as String?;
            if (message['usage'] case final Map<String, Object?> counts) {
              usage.addAll(counts);
            }
          case 'content_block_start':
            if (event['content_block'] case {
              'type': 'text',
              'text': final String value,
            }) {
              text.write(value);
            }
          case 'content_block_delta':
            if (event['delta'] case {
              'type': 'text_delta',
              'text': final String value,
            }) {
              text.write(value);
            }
          case 'message_delta':
            if (event['usage'] case final Map<String, Object?> counts) {
              usage.addAll(counts);
            }
          case 'message_stop':
            stopped = true;
        }
      }
      cancel.check();
      final callId = id;
      if (callId == null) return null;
      if (!stopped) throw const ApiError('Missing message_stop');
      return (
        callId: callId,
        requestId: requestId,
        text: text.toString(),
        usage: Map<String, Object?>.unmodifiable(usage),
      );
    } finally {
      _active.removeWhere((_, token) => identical(token, cancel));
    }
  }

  @override
  StartEvidence start(String callId, QueuedAction action) {
    final submission = _submission;
    if (submission == null || submission.ticket != action) {
      throw StateError('No prepared HTTP request');
    }
    _active[callId] = submission.cancel;
    submission.send();
    return StartEvidence.accepted;
  }

  @override
  void requestStop(String callId) => _active[callId]?.cancel();
}
