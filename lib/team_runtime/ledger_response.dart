part of 'ledger_identity.dart';

/// R7b exercises the protocol independently of the R7c business schemas.
/// The fixture has no free-form prompt, history, provider or identity fields.
enum MessageTask {
  plan('PM'),
  requirements('BA'),
  expectation('QA'),
  candidate('implementation'),
  review('QA'),
  summary('PM');

  const MessageTask(this.role);
  final String role;
}

enum MessageOutcome {
  accepted,
  format,
  truncated,
  refused,
  protocol,
  interrupted,
  invalidEvidence,
}

final class LiveProposalCodec {
  const LiveProposalCodec._();
  static const model = 'offline-text-v1';
  static const maxTokens = 128;
  static ModelRequest _request(MessageTask step, [_RebateContract? contract]) =>
      ModelRequest({
        'model': model,
        'messages': [
          {
            'role': 'user',
            'content': jsonEncode(
              contract?._prompt ??
                  {
                    'role': step.role,
                    'step': step.name,
                    'source': 'S1',
                    'contract': {'ref': 'S1', 'result': 'boolean'},
                  },
            ),
          },
        ],
        'max_tokens': contract == null ? maxTokens : _RebateContract.tokens,
        'stream': true,
      });

  static _Json? _proposal(String raw) {
    try {
      final value = _object(raw);
      if (value.length == 2 &&
          value['ref'] == 'S1' &&
          value['result'] is bool) {
        return value;
      }
    } on FormatException {
      /* Never log rejected text. */
    }
    return null;
  }
}

/// Check depth and duplicate keys *before* jsonDecode collapses an object.
/// Decode only key literals here so that escaped spellings compare equally.
_Json _object(String source) {
  final stack = <Set<String>>[];
  for (var i = 0; i < source.length; ++i) {
    final c = source.codeUnitAt(i);
    if (c == 123 || c == 91) {
      if (stack.length >= 12) throw const FormatException();
      stack.add({});
    } else if (c == 125 || c == 93) {
      if (stack.isEmpty) throw const FormatException();
      stack.removeLast();
    } else if (c == 34) {
      final start = i;
      while (++i < source.length && source.codeUnitAt(i) != 34) {
        if (source.codeUnitAt(i) == 92) i++;
      }
      if (i >= source.length) throw const FormatException();
      var next = i + 1;
      while (next < source.length && source.codeUnitAt(next) <= 32) {
        next++;
      }
      if (next < source.length && source.codeUnitAt(next) == 58) {
        if (stack.isEmpty ||
            !stack.last.add(
              jsonDecode(source.substring(start, i + 1)) as String,
            )) {
          throw const FormatException();
        }
      }
    }
  }
  final value = jsonDecode(source);
  if (value is! _Json) throw const FormatException();
  return value;
}

void _frameCheck(bool ok) {
  if (!ok) throw const FormatException('Invalid Messages stream');
}

/// One response, including the parts that survive an error. The transport
/// exposes bytes after decompression; cap them before constructing SSE lines.
final class _MessageResponse {
  _MessageResponse(this.contract);
  final _RebateContract? contract;
  String? rejection;
  final _text = StringBuffer();
  final _counts = <String, int>{};
  final _snapshots = <_Json>[];
  int? status;
  String? request, message, model, reason, tier;
  int _phase = 0, _events = 0, _size = 0;
  bool _invalidUsage = false, _finalOutput = false, terminal = false;
  MessageOutcome outcome = MessageOutcome.interrupted;
  _Json? proposal;

  static String? _idOf(Object? value) =>
      value is String && RegExp(r'^[a-zA-Z0-9_-]{1,128}$').hasMatch(value)
      ? value
      : null;

  Future<void> read(
    HttpClientResponse response,
    _MessageRun run,
    void Function() register,
  ) async {
    status = response.statusCode;
    final ids = response.headers['request-id'];
    request = ids?.length == 1 ? _idOf(ids!.single) : null;
    register();
    _frameCheck(
      status == 200 &&
          request != null &&
          response.headers.contentType?.mimeType == 'text/event-stream',
    );
    // Never consume an error body. A non-200 cannot establish termination.
    final lines = response
        .map<List<int>>((chunk) {
          run.cancel.check();
          run.first?.cancel();
          _size += chunk.length;
          _frameCheck(_size <= 262144);
          return chunk;
        })
        .timeout(run.limits.idle)
        .transform(utf8.decoder)
        .transform(const LineSplitter());
    String? event, data;
    await for (final line in lines) {
      run.cancel.check();
      if (line.isEmpty) {
        if (event == null && data == null) continue;
        _frameCheck(data != null && ++_events <= 1024 && _phase != 5);
        final json = _object(data!);
        _frameCheck(event == null || json['type'] == event);
        _consume(json);
        event = data = null;
      } else if (line.startsWith('event:') && event == null && data == null) {
        event = line.substring(6).trimLeft();
      } else if (line.startsWith('data:') && data == null) {
        data = line.substring(5).trimLeft();
      } else {
        throw const FormatException();
      }
    }
    run.cancel.check();
    _frameCheck(_phase == 5 && event == null && data == null);
    terminal = true;
    if (reason == 'max_tokens') {
      outcome = MessageOutcome.truncated;
    } else if (reason == 'refusal') {
      outcome = MessageOutcome.refused;
    } else if (contract != null) {
      try {
        final body = _object(_text.toString());
        contract!.validate(body);
        proposal = body;
        outcome = MessageOutcome.accepted;
      } on _Rejected catch (e) {
        rejection = e.reason;
        outcome = e.semantic
            ? MessageOutcome.invalidEvidence
            : MessageOutcome.format;
      } on FormatException {
        rejection = 'json';
        outcome = MessageOutcome.format;
      }
    } else {
      proposal = LiveProposalCodec._proposal(_text.toString());
      outcome = proposal == null
          ? MessageOutcome.format
          : MessageOutcome.accepted;
    }
  }

  void _addText(Object? value) {
    _frameCheck(value is String && _text.length + value.length <= 32768);
    _text.write(value);
  }

  void _consume(_Json json) {
    final index = json['index'];
    final zero = index is int && index == 0;
    switch (json['type']) {
      case 'ping':
        _frameCheck(json.length == 1);
      case 'message_start':
        _frameCheck(
          _phase == 0 && json.length == 2 && json['message'] is _Json,
        );
        final m = json['message'] as _Json;
        model = _idOf(m['model']);
        message = _idOf(m['id']);
        _usage(m['usage'], finalDelta: false);
        _frameCheck(
          message != null &&
              model == LiveProposalCodec.model &&
              m.keys.every(
                const {
                  'model',
                  'id',
                  'type',
                  'role',
                  'content',
                  'usage',
                  'stop_reason',
                  'stop_sequence',
                }.contains,
              ) &&
              m['stop_sequence'] == null &&
              m['role'] == 'assistant' &&
              m['type'] == 'message' &&
              m['content'] is List &&
              (m['content'] as List).isEmpty &&
              m['stop_reason'] == null,
        );
        _phase = 1;
      case 'content_block_start':
        final block = json['content_block'];
        _frameCheck(
          _phase == 1 &&
              zero &&
              json.length == 3 &&
              block is _Json &&
              block.length == 2 &&
              block['type'] == 'text',
        );
        _addText(block['text']);
        _phase = 2;
      case 'content_block_delta':
        final delta = json['delta'];
        _frameCheck(
          _phase == 2 &&
              zero &&
              delta is _Json &&
              json.length == 3 &&
              delta.length == 2 &&
              delta['type'] == 'text_delta',
        );
        _addText(delta['text']);
      case 'content_block_stop':
        _frameCheck(_phase == 2 && zero && json.length == 2);
        _phase = 3;
      case 'message_delta':
        final delta = json['delta'];
        _frameCheck(
          _phase == 3 &&
              json.keys.every(const {'type', 'usage', 'delta'}.contains) &&
              delta is _Json &&
              delta.keys.every(
                const {'stop_reason', 'stop_sequence'}.contains,
              ) &&
              delta['stop_sequence'] == null,
        );
        reason = _idOf(delta['stop_reason']);
        _usage(json['usage'], finalDelta: true);
        _frameCheck(
          const {'end_turn', 'max_tokens', 'refusal'}.contains(reason),
        );
        _phase = 4;
      case 'message_stop':
        _frameCheck(_phase == 4 && json.length == 1);
        _phase = 5;
      default:
        throw const FormatException();
    }
  }

  void _usage(Object? raw, {required bool finalDelta}) {
    if (raw == null) return;
    if (raw is! _Json) {
      _invalidUsage = true;
      return;
    }
    final snapshot = <String, dynamic>{};
    _snapshots.add({'final': finalDelta, 'values': snapshot});
    for (final e in raw.entries) {
      final v = e.value;
      if (e.key == 'service_tier') {
        final current = _idOf(v);
        if (current == null || (tier != null && tier != current)) {
          _invalidUsage = true;
        }
        snapshot[e.key] = tier = current;
      } else if (const {
            'input_tokens',
            'output_tokens',
            'cache_read_input_tokens',
            'cache_creation_input_tokens',
          }.contains(e.key) &&
          v is int &&
          v >= 0) {
        if (v < (_counts[e.key] ?? 0)) _invalidUsage = true;
        _counts[e.key] = v;
        snapshot[e.key] = v;
        if (finalDelta && e.key == 'output_tokens') _finalOutput = true;
      } else {
        _invalidUsage = true;
      }
    }
  }

  TokenCounts? get counts {
    final input = _counts['input_tokens'], output = _counts['output_tokens'];
    final read = _counts['cache_read_input_tokens'],
        create = _counts['cache_creation_input_tokens'];
    // This fixture's quote has a single cache rate and excludes cache writes.
    if (_invalidUsage ||
        !_finalOutput ||
        tier == null ||
        input == null ||
        output == null ||
        read == null ||
        create == null) {
      return null;
    }
    return (
      input: input,
      output: output,
      cache: (BigInt.from(read) + BigInt.from(create)).toInt(),
    );
  }

  _Json get receipt => {
    'status': status,
    'request': request,
    'message': message,
    'model': model,
    'reason': reason,
    'terminal': terminal,
    'outcome': outcome.name,
    'usage': _snapshots,
    'tier': tier,
    'invalidUsage': _invalidUsage,
    'complete': counts != null,
    'textDigest': _digest(_text.toString()),
    if (rejection != null) 'rejection': rejection,
    if (proposal != null) 'proposal': proposal,
  };
}
