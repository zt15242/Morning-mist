part of 'ledger_identity.dart';

/// A distinct synthetic registry profile. No URL, credential, provider config
/// or socket factory is accepted from the application or from a ticket.
abstract interface class OfflineMessagesAuthority
    implements OfflineDispatchAuthority {
  OfflineLoopback get receiver;
  Future<OfflineLease?> issue(String ticket);
  Future<bool> recheck(String ticket, OfflineLease lease);
  bool currentDependencies(String ticket);
  bool approvedPlan(String evidence);
}

typedef OfflineLease = ({String id, DateTime expires});

enum MessageStep { headers, delivery, stopped, decision }

abstract interface class OfflineMessageProbe {
  void messageBoundary(MessageStep step, bool committed);
}

/// The test has to own a fresh listening socket in this process. There is no
/// constructor accepting a port or path and no release-build opt-in switch.
final class OfflineLoopback {
  OfflineLoopback._(this.listener);
  final ServerSocket listener;
  static Future<OfflineLoopback> bind() async {
    var testing = false;
    assert(testing = true);
    _require(testing, 'Loopback test fixture unavailable');
    return OfflineLoopback._(
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
    );
  }

  String get _origin => 'http://127.0.0.1:${listener.port}';
  Uri get uri => Uri.parse('$_origin/v1/messages?beta=true');
}

final class _FixtureConfig extends ApiConfig {
  _FixtureConfig(OfflineLoopback receiver)
    : super(
        baseUrl: receiver._origin,
        apiKey: 'offline-placeholder',
        maxRetries: 0,
      );
  @override
  bool get firstParty => true;
}

final class _Direct extends HttpOverrides {
  _Direct(this.receiver);
  final OfflineLoopback receiver;
  HttpClient open() {
    final client = super.createHttpClient(null);
    client.findProxy = (_) => 'DIRECT';
    var connecting = false;
    client.connectionFactory = (uri, proxy, port) {
      _require(
        !connecting && uri == receiver.uri && proxy == null && port == null,
        'Not a local Messages attempt',
      );
      connecting = true;
      return Socket.startConnect(
        InternetAddress.loopbackIPv4,
        receiver.listener.port,
      );
    };
    return client;
  }
}

final class OfflineMessage {
  OfflineMessage._(this._host, this.task, this._receiver, [this._contract]) {
    _client = AnthropicClient(
      _FixtureConfig(_receiver),
      httpClient: _Direct(_receiver).open,
    );
    _encoding = _client.freezeOnce(LiveProposalCodec._request(task, _contract));
  }
  final _RebateContract? _contract;
  int get maxTokens =>
      _contract == null ? LiveProposalCodec.maxTokens : _RebateContract.tokens;
  final OfflineLedger _host;
  final OfflineLoopback _receiver;
  final MessageTask task;
  late final AnthropicClient _client;
  late final ({ModelRequest request, List<int> bytes}) _encoding;
  List<int> get bytes => _encoding.bytes;
  String get route => _digest([
    'offline.messages.v1',
    'POST',
    _receiver.uri.toString(),
    AnthropicClient.apiVersion,
    'application/json',
    'baocode-agent',
    'x-api-key',
  ]);
}

final class MessageLimits {
  const MessageLimits({
    this.connect = const Duration(seconds: 5),
    this.first = const Duration(seconds: 5),
    this.idle = const Duration(seconds: 5),
    this.total = const Duration(seconds: 30),
  });
  final Duration connect, first, idle, total;
}

final class _MessageRun {
  _MessageRun(this.intent, this.key, this.limits);
  final String intent, key;
  final MessageLimits limits;
  final cancel = CancelToken();
  final elapsed = Stopwatch()..start();
  Timer? first;
  OfflineLease? lease;
  bool valid(OfflineLedger host, String id) =>
      !cancel.isCancelled &&
      elapsed.elapsed < limits.total &&
      lease?.id == id &&
      host._checkedNow().isBefore(lease!.expires);
}

typedef MessagePosition = ({
  MessageOutcome? outcome,
  bool delivered,
  bool canRegenerate,
  String? evidence,
  int? status,
  String? request,
  String? usage,
  String? reason,
});

extension LedgerMessages on OfflineLedger {
  bool get _messagesEnabled => _registry is OfflineMessagesAuthority;
  OfflineMessagesAuthority get _messages =>
      _registry as OfflineMessagesAuthority;
  void _messageBoundary(MessageStep step, bool after) {
    final source = _registry;
    if (source is OfflineMessageProbe) {
      (source as OfflineMessageProbe).messageBoundary(step, after);
    }
  }

  OfflineMessage previewMessage(MessageTask task) => _exclusive(() {
    _require(
      _messagesEnabled && !_rebateEnabled,
      'Synthetic Messages profile required',
    );
    return OfflineMessage._(this, task, _messages.receiver);
  });

  String _key(_Json t) => _digest([
    _billingIdentity,
    t['intent'],
    t['permit'],
    t['quote']['attempt'],
  ]);
  String dispatchKey(BudgetPreview preview) => _key(preview.approval._data);
  _Json? _response(_Json t) {
    final project = t['project'] as String;
    final ref = _request(project, 'response', t['intent'] as String);
    if (ref == null) return null;
    final key = ref['key'] as String;
    final body = _request(project, 'evidence', key)!;
    _require(
      _digest(body) == key &&
          body['ticket'] == _digest(t) &&
          body['intent'] == t['intent'],
      'Mismatched reply',
    );
    return body;
  }

  bool _usable(_Json t, _BudgetBook book, _Json event) {
    final id = t['intent'] as String;
    final p = book.position(t);
    final key = _digest(event);
    return !book.unsafe(t) &&
        p.terminal &&
        p.kind != ChargeKind.unknown &&
        event['reply']['terminal'] == true &&
        event['reply']['complete'] == true &&
        _records('synced').containsKey(key) &&
        _outbox().isEmpty &&
        _records('consumed')[id]?['call'] == event['data']['call'] &&
        !_records('isolated').containsKey(id) &&
        _request(t['project'] as String, 'stopped', id) == null &&
        _messages.currentDependencies(_digest(t));
  }

  bool _eligibleParent(_Json t, _BudgetBook book, {String? except}) {
    if (t['step'] == 'plan' || t['regeneration'] != null) return false;
    if (_rebateEnabled) {
      final f = _flow(t['project'] as String, book: book, except: except);
      if (f.parent != t['intent'] || f.batch != RebateBatch.regeneration) {
        return false;
      }
    }
    final event = _response(t);
    return event != null &&
        const {'format', 'truncated'}.contains(event['reply']['outcome']) &&
        _usable(t, book, event) &&
        !book.tickets.values.any(
          (other) =>
              other['intent'] != except &&
              other['project'] == t['project'] &&
              other['regeneration'] != null &&
              book.countsAttempt(other),
        );
  }

  _Json _regenerationTerms(
    String intent,
    String? project,
    String? batch,
    Set<String> steps,
    int? attempts,
    _BudgetBook book,
  ) {
    final parent = book.tickets[intent];
    _require(
      _messagesEnabled &&
          parent != null &&
          project == parent['project'] &&
          batch != null &&
          batch != parent['batch'] &&
          steps.length == 1 &&
          steps.single == parent['step'] &&
          attempts == 1 &&
          _eligibleParent(parent, book),
      'No regeneration entitlement',
    );
    return {
      'parent': intent,
      'attempt': parent!['quote']['attempt'],
      'failure': _digest(_response(parent)!),
      'charge': book.position(parent).held.toString(),
      'estimate': book.position(parent).estimate?.toString(),
      'ledgerVersion': book.position(parent)._lastEvent,
      'reason': _response(parent)!['reply']['outcome'],
    };
  }

  _Json _messageTerms(
    TeamQuote q,
    String step,
    String batch,
    _BudgetBook book,
  ) {
    final limit = book.limits[_scope(q.project, batch, book.month)];
    final task = MessageTask.values.byName(step);
    final flow = _rebateEnabled ? _flow(q.project, book: book) : null;
    _require(flow == null || flow.next == task, 'Unexpected rebate step');
    final msg = OfflineMessage._(
      this,
      task,
      _messages.receiver,
      flow?.contract(task),
    );
    final terms = q._data;
    _require(
      q.wireDigest == sha256.convert(msg.bytes).toString() &&
          terms['route'] == msg.route &&
          terms['basis']['model'] == LiveProposalCodec.model &&
          (terms['basis']['tiers'] as Map).containsKey('standard') &&
          terms['limits'][1] == msg.maxTokens &&
          terms['limits'][2] == 0,
      'Different encoded Messages request',
    );
    return {
      if (flow != null) 'rebate': flow.binding,
      if (limit?['regeneration'] != null)
        'regeneration': limit!['regeneration'],
    };
  }

  bool _allowsMessage(_Json t, _BudgetBook book, bool preparing) {
    final id = t['intent'] as String;
    final project = t['project'] as String;
    final task = MessageTask.values.byName(t['step'] as String);
    final grant = t['dispatch'] as _Json;
    final regeneration = t['regeneration'] as _Json?;
    if (grant['member'] != task.role ||
        (task == MessageTask.plan) != (grant['trial'] != null) ||
        !_messages.currentDependencies(_digest(t))) {
      return false;
    }
    if (preparing && _request(project, 'stopped', id) != null) return false;
    final previous = book.tickets.values.where(
      (e) => e['project'] == project && (!preparing || e['intent'] != id),
    );
    if (previous.any((e) => e['dispatch']['action'] == grant['action'])) {
      return false;
    }
    if (_rebateEnabled) return _allowsRebate(t, book, preparing);
    final attempts = previous.where(book.countsAttempt);
    final same = attempts.where((e) => e['step'] == t['step']);
    if (regeneration == null) {
      if (same.isNotEmpty) return false;
    } else {
      if (same.length != 1) return false;
      final parent = same.single;
      if (parent['intent'] != regeneration['parent'] ||
          parent['batch'] == t['batch'] ||
          parent['quote']['wire'] != t['quote']['wire'] ||
          parent['binding'] != t['binding'] ||
          parent['dispatch']['dependencies'] != grant['dependencies'] ||
          !_eligibleParent(parent, book, except: id) ||
          regeneration['failure'] != _digest(_response(parent)!) ||
          regeneration['ledgerVersion'] != book.position(parent)._lastEvent ||
          regeneration['charge'] != book.position(parent).held.toString()) {
        return false;
      }
    }
    if (task == MessageTask.plan) return attempts.isEmpty;
    for (final required in MessageTask.values.take(task.index)) {
      final prior = attempts.where((e) => e['step'] == required.name);
      if (prior.isEmpty) return false;
      // Desktop records are keyed by ID, not chronology. A regeneration
      // is the only permitted successor, regardless of lexical ordering.
      final last = prior.singleWhere(
        (e) => e['regeneration'] != null,
        orElse: () => prior.single,
      );
      final evidence = _response(last);
      if (evidence == null ||
          _request(project, 'delivered', last['intent'] as String) == null ||
          !_usable(last, book, evidence)) {
        return false;
      }
      if (last['quote']['basis']['domain'] != t['quote']['basis']['domain'] ||
          last['quote']['route'] != t['quote']['route'] ||
          (required == MessageTask.plan &&
              !_messages.approvedPlan(_digest(evidence)))) {
        return false;
      }
    }
    return true;
  }

  MessagePosition messagePosition(String intent) => _exclusive(() {
    final t = _ticket(intent);
    final event = _response(t);
    final reply = event?['reply'] as _Json?;
    final project = t['project'] as String;
    final header = _request(project, 'headers', intent);
    return (
      outcome: reply == null
          ? null
          : MessageOutcome.values.byName(reply['outcome'] as String),
      delivered: _request(project, 'delivered', intent) != null,
      canRegenerate: _eligibleParent(t, _book(_month(_checkedNow()))),
      evidence: event == null ? null : _digest(event),
      status: header?['status'] as int?,
      request: header?['request'] as String?,
      usage: reply == null ? null : jsonEncode(reply['usage']),
      reason: reply?['reason'] as String?,
    );
  });

  bool replayMessage(String intent) => _exclusive(() {
    final t = _ticket(intent);
    final project = t['project'] as String;
    if (_request(project, 'delivered', intent) != null) return false;
    final event = _response(t);
    if (event == null ||
        event['reply']['outcome'] != 'accepted' ||
        !_usable(t, _book(_month(_checkedNow())), event)) {
      return false;
    }
    if (_rebateEnabled) return _deliverRebate(t, event);
    final proposal = event['reply']['proposal'] as _Json;
    _require(
      LiveProposalCodec._proposal(jsonEncode(proposal)) != null,
      'Invalid proposal',
    );
    _dispatchWrite(_projectDb(project), null, () {
      _projectEvent(project, 'delivered', intent, {
        'evidence': _digest(event),
        'proposal': _digest(proposal),
        'ticket': _digest(t),
      });
    }, message: MessageStep.delivery);
    return true;
  });

  /// Stop first even when the database has lost ownership. Never infer from a
  /// socket close that no remote execution was started.
  bool interruptMessage(String key) {
    final run = _activeMessage;
    if (run == null || run.key != key) return false;
    run.cancel.cancel('interrupted');
    if (!_busy && !_closed) {
      _exclusive(() => _stopRun(_ticket(run.intent), run));
    }
    return true;
  }

  void _stopRun(_Json t, _MessageRun run) {
    final project = t['project'] as String;
    if (_request(project, 'stopped', run.intent) != null) return;
    _dispatchWrite(_projectDb(project), null, () {
      _projectEvent(project, 'stopped', run.intent, {
        'key': run.key,
        'boot': bootId,
        'reason': run.cancel.reason,
      });
    }, message: MessageStep.stopped);
  }

  bool _claimHeader(_Json t, _MessageResponse reply) {
    final project = t['project'] as String;
    final id = t['intent'] as String;
    final unique =
        reply.request != null &&
        projects.keys.every(
          (p) => _projectDb(p).select(
            "SELECT 1 FROM request_event WHERE kind='headers' AND json_extract(body,'\$.request')=? LIMIT 1",
            [reply.request],
          ).isEmpty,
        );
    _dispatchWrite(_projectDb(project), null, () {
      _projectEvent(project, 'headers', id, {
        'call': _records('consumed')[id]!['call'],
        'status': reply.status,
        'request': reply.request,
        'unique': unique,
      });
    }, message: MessageStep.headers);
    return unique;
  }

  /// Only explicit submission may open a connection. Replaying a command or
  /// reopening a ledger can never create a new preparation or run this stack.
  Future<void> sendMessage(
    BudgetPreview preview,
    OfflineMessage message, {
    MessageLimits limits = const MessageLimits(),
  }) async {
    final t = preview.approval._data;
    final id = t['intent'] as String;
    _require(
      _messagesEnabled &&
          identical(message._host, this) &&
          identical(message._receiver, _messages.receiver) &&
          message.task.name == t['step'] &&
          t['quote']['route'] == message.route &&
          message._client.messagesUri == message._receiver.uri &&
          t['quote']['wire'] == sha256.convert(message.bytes).toString() &&
          [
            limits.connect,
            limits.first,
            limits.idle,
            limits.total,
          ].every((d) => d > Duration.zero && d <= const Duration(minutes: 1)),
      'Unapproved Messages request',
    );
    final prior = _exclusive(() => _tickets[id]);
    if (prior != null) {
      _require(_digest(prior) == preview.approval.digest, 'Changed submission');
      return;
    }
    _require(_activeMessage == null, 'Desktop busy');
    reserveBudget(preview);
    final prep = _prepareDispatch(id, message.bytes);
    final run = _activeMessage = _MessageRun(id, _key(t), limits);
    final total = Timer(limits.total, () => run.cancel.cancel('timeout'));
    final response = _MessageResponse(message._contract);
    final ticket = preview.approval.digest;
    Timer? connect;
    String? call;
    DateTime? at;
    bool commitFailed = false;
    try {
      try {
        try {
          run.lease = await run.cancel.guard(_messages.issue(ticket));
        } on Object {
          // The source may be locked or unavailable. Its exception is not a
          // loggable diagnostic and no client has been subscribed yet.
          throw const Cancelled();
        }
        final lease = run.lease;
        if (lease == null || !lease.expires.isUtc || lease.id.isEmpty) {
          throw const Cancelled();
        }
        bool valid() => _exclusive(
          () =>
              run.valid(this, lease.id) &&
              _gate(t, _book(_month(_checkedNow())), lease: lease.id),
        );
        if (!valid()) throw const Cancelled();
        connect = Timer(limits.connect, () => run.cancel.cancel('connect'));
        await message._client
            .streamOnce(
              message._encoding.request,
              cancel: run.cancel,
              ready: () async {
                connect?.cancel();
                if (!valid() ||
                    !await _messages.recheck(ticket, lease) ||
                    !valid()) {
                  throw const Cancelled();
                }
              },
              commit: (send) {
                commitFailed = true;
                _commitDispatch(prep, lease.id, (value, digest) {
                  call = value;
                  at = _checkedNow();
                  send();
                });
                commitFailed = false;
                run.first = Timer(
                  limits.first,
                  () => run.cancel.cancel('first'),
                );
              },
              readResponse: (http) => response.read(http, run, () {
                _frameCheck(_exclusive(() => _claimHeader(t, response)));
              }),
            )
            .drain<void>();
      } on FormatException {
        response.outcome = MessageOutcome.protocol;
      } on Cancelled {
        run.cancel.cancel();
      } on ApiError {
        if (commitFailed) rethrow;
        run.cancel.cancel('transport');
      } on IOException {
        run.cancel.cancel('transport');
      } on TimeoutException {
        run.cancel.cancel('idle');
      }
      if (_closed) return;
      _exclusive(() {
        if (run.cancel.isCancelled) _stopRun(t, run);
        if (call == null) {
          _require(
            !prep._used &&
                _state['pending'] == prep._marker &&
                _request(t['project'] as String, 'starting', id) == null,
            'Uncertain handoff',
          );
          prep._used = true;
          _storeEvidence(t, 'unsent', {'fenced': bootId, 'key': run.key});
          return;
        }
        final evidence = response.receipt;
        if (_rebateEnabled &&
            (!_messages.currentDependencies(ticket) ||
                (_registry as OfflineRebateAuthority).rebateEpoch !=
                    t['dispatch']['ownerEpoch'])) {
          evidence['stale'] = true;
        }
        final quote = TeamQuote._(t['quote'] as _Json);
        final fact = usageFact(
          quote,
          call: call!,
          version: 1,
          evidence: _digest(evidence),
          model: response.model ?? LiveProposalCodec.model,
          tier: response.tier ?? 'standard',
          chargedAt: at!,
          counts: response.counts,
          terminal: response.terminal,
        );
        _storeEvidence(t, 'pricing', fact._data, reply: evidence);
      });
      if (response.outcome == MessageOutcome.accepted) replayMessage(id);
    } finally {
      total.cancel();
      run.first?.cancel();
      connect?.cancel();
      run.lease = null;
      _activeMessage = null;
    }
  }
}
