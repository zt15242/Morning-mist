part of 'ledger_identity.dart';

// Unlike entry (a desktop-owned mirror), these rows originate only in the
// project. In particular there is no repair path from consumed to starting.
const _requestSchema = '''
  CREATE TABLE request_event(
    seq INTEGER PRIMARY KEY, kind TEXT NOT NULL, id TEXT NOT NULL,
    body TEXT NOT NULL, UNIQUE(kind,id)
  ) STRICT;
  CREATE UNIQUE INDEX request_permit ON request_event(json_extract(body,'\$.permit')) WHERE kind='bound';
  CREATE UNIQUE INDEX request_attempt ON request_event(json_extract(body,'\$.attempt')) WHERE kind='bound';
  CREATE UNIQUE INDEX request_call ON request_event(json_extract(body,'\$.call')) WHERE kind='starting';
''';

/// Opt-in, synthetic host. All gate lookups (including UTC, approvals and
/// pricing attestations) must be synchronous in-memory views on this isolate.
/// currentGrant checks the exact signed ticket against current task ownership,
/// dependencies, revocation, generation, and, when present, the one-use lease.
abstract interface class OfflineDispatchAuthority
    implements OfflineBudgetAuthority {
  bool currentGrant(String ticketDigest, String? lease);
  DispatchRiskPolicy? get riskPolicy;
}

enum DispatchStep {
  reserved,
  projectBound,
  desktopBound,
  prepared,
  starting,
  consumed,
  running,
  notStarted,
  evidence,
  posted,
  acknowledged,
  synced,
}

/// Optional fault observation on the synthetic registry, never a transport.
abstract interface class OfflineDispatchProbe {
  void boundary(DispatchStep step, bool committed);
}

final class DispatchGrant {
  const DispatchGrant({
    required this.member,
    required this.ownerEpoch,
    required this.action,
    required this.version,
    required this.dependencies,
    this.trial,
    this.independent = false,
  });
  final String member, dependencies;
  final int ownerEpoch, action, version;
  final String? trial;
  final bool independent;
  _Json _binding(OfflineLedger host, TeamQuote quote) {
    _names([member, dependencies, ?trial]);
    _require(
      ownerEpoch > 0 && action > 0 && version > 0,
      'Incomplete dispatch grant',
    );
    return {
      'projectDb': host.projects[quote.project],
      'boot': host.bootId,
      'generation': host.hostGeneration,
      'member': member,
      'ownerEpoch': ownerEpoch,
      'action': action,
      'version': version,
      'dependencies': dependencies,
      'trial': trial,
      'independent': independent,
    };
  }
}

/// The host supplies only the currently approved policy. Its scope and
/// signature are checked again for every isolation, reservation and handoff.
final class DispatchRiskPolicy {
  DispatchRiskPolicy({
    required this.amount,
    required this.count,
    required this.concurrent,
    required this.owner,
    required this.reason,
    required this.expires,
    required this.version,
  });
  final BigInt amount;
  final int count, concurrent, version;
  final String owner, reason;
  final DateTime expires;
  _Json _terms(OfflineLedger ledger) => {
    'identity': ledger._billingIdentity,
    'currency': ledger._authority.budgetCurrency,
    'owner': owner,
    'reason': reason,
    'version': version,
    'amount': amount.toString(),
    'count': count,
    'concurrent': concurrent,
    'expires': expires.microsecondsSinceEpoch,
  };
  String digestFor(OfflineLedger ledger) => _digest(_terms(ledger));
}

/// Only this process-local object holds the frozen bytes. Neither a recovered
/// row nor a desktop confirmation can be passed back as a handoff capability.
final class DispatchPreparation {
  DispatchPreparation._(this._host, this.intent, this._marker, this._wire);
  final OfflineLedger _host;
  final String intent, _marker;
  final List<int> _wire;
  bool _used = false;
}

/// Deliberately final: the offline B can only record a digest in memory.
final class OfflineReceiver {
  final _calls = <String, String>{};
  Map<String, String> get calls => Map.unmodifiable(_calls);
  void _receive(String call, String digest) {
    _require(!_calls.containsKey(call), 'Repeated handoff');
    _calls[call] = digest;
  }
}

typedef DispatchPosition = ({
  bool reserved,
  bool consumed,
  bool seated,
  bool isolated,
  bool unsent,
  bool terminal,
  String? call,
  BigInt held,
  int postings,
});

extension LedgerDispatch on OfflineLedger {
  bool get _dispatchEnabled => _registry is OfflineDispatchAuthority;
  OfflineDispatchAuthority get _dispatch {
    _require(_dispatchEnabled, 'Dispatch profile required');
    return _registry as OfflineDispatchAuthority;
  }

  void _boundary(DispatchStep step, bool committed) {
    final source = _registry;
    if (source is OfflineDispatchProbe) {
      (source as OfflineDispatchProbe).boundary(step, committed);
    }
  }

  Database _projectDb(String project) => _connections[_projectFile(project)]!;
  _Json? _request(String project, String kind, String id) {
    final rows = _projectDb(project).select(
      'SELECT body FROM request_event WHERE kind=? AND id=?',
      [kind, id],
    );
    return rows.isEmpty
        ? null
        : jsonDecode(rows.single['body'] as String) as _Json;
  }

  int _next(Database db, String table) =>
      (db
              .select('SELECT coalesce(max(seq),0) AS last FROM $table')
              .single['last']
          as int) +
      1;
  void _projectEvent(String project, String kind, String id, _Json body) =>
      _projectDb(project).execute(
        'INSERT INTO request_event(kind,id,body) VALUES (?,?,?)',
        [kind, id, jsonEncode(body)],
      );
  void _desktopEvent(String kind, String id, _Json body) => _db.execute(
    'INSERT INTO entry(kind,id,body) VALUES (?,?,?)',
    [kind, id, jsonEncode(body)],
  );
  _Json _ticket(String intent) {
    _require(_dispatchEnabled, 'Dispatch profile required');
    final t = _records('budgetTicket')[intent];
    _require(
      t != null && t['identity'] == _billingIdentity,
      'Unknown dispatch',
    );
    return t!;
  }

  String _marker(_Json t) => jsonEncode([
    _billingIdentity,
    t['dispatch']['boot'],
    t['project'],
    t['intent'],
    _digest(t),
  ]);

  // One precommitted root per independent SQLite transaction, including all
  // its rows. No project write is ever inferred from a desktop mirror here.
  void _dispatchWrite(
    Database db,
    DispatchStep? step,
    void Function() write, {
    MessageStep? message,
  }) {
    void notify(bool committed) {
      if (step != null) {
        _boundary(step, committed);
      } else {
        _messageBoundary(message!, committed);
      }
    }

    db.execute('BEGIN IMMEDIATE');
    try {
      _verify();
      write();
      notify(false);
      if (db == _db) {
        _changed(step == DispatchStep.reserved ? 'budgetTicket' : step!.name);
        _installProjection();
      }
      _checkVersions();
      _publish({
        'dispatchStage': _checkpoint(),
        if (step == DispatchStep.reserved)
          'stagedReservation': _db
              .select('SELECT id FROM entry ORDER BY seq DESC LIMIT 1')
              .single['id'],
      });
      db.execute('COMMIT');
      notify(true);
    } finally {
      if (!db.autocommit) {
        db.execute('ROLLBACK');
        _resetVerification();
      }
    }
    _finishDispatchCheckpoint();
  }

  void _finishDispatchCheckpoint() {
    final stage = _state['dispatchStage'];
    final window = _state['window'] as List?;
    if (stage == null && window == null) return;
    _checkFiles();
    _checkVersions();
    final actual = _checkpoint();
    _require(
      _registry.read() == _raw &&
          (stage == null || window == null) &&
          (window != null
              ? _state['pending'] != null && window.contains(actual)
              : actual == stage || actual == _state['checkpoint']),
      'Unproven dispatch history',
    );
    final reservation = _state['stagedReservation'];
    _publish({
      'checkpoint': actual,
      'window': null,
      'dispatchStage': null,
      'stagedReservation': null,
      if (reservation != null && actual == stage) 'unarmed': reservation,
    });
  }

  Set<String> _risks(_BudgetBook book) => {
    for (final id in _records('isolated').keys)
      if (!book.position(book.tickets[id]!).terminal) id,
  };
  Set<String> _seats(_BudgetBook book) {
    final isolated = _records('isolated');
    return {
      for (final t in book.tickets.values)
        if (!book.position(t)._unsent &&
            !book.position(t).terminal &&
            !isolated.containsKey(t['intent']))
          t['intent'] as String,
    };
  }

  bool _withinPolicy(
    _BudgetBook book,
    Set<String> risks,
    DateTime now, {
    required bool addingCall,
  }) {
    final policy = _dispatch.riskPolicy;
    if (policy == null) return risks.isEmpty;
    final sum = risks.fold(
      BigInt.zero,
      (s, id) => s + book.position(book.tickets[id]!).held,
    );
    return policy.version > 0 &&
        policy.reason.trim().isNotEmpty &&
        policy.owner.trim().isNotEmpty &&
        policy.expires.isUtc &&
        now.isBefore(policy.expires) &&
        _authority.authorizesBudget(policy.digestFor(this), policy.owner) &&
        sum <= policy.amount &&
        risks.length <= policy.count &&
        risks.length + (addingCall ? 1 : 0) <= policy.concurrent;
  }

  bool _allowsDispatch(
    _Json t,
    _BudgetBook book,
    DateTime now, {
    required bool preparing,
  }) {
    final grant = t['dispatch'] as _Json?;
    if (grant == null ||
        grant['boot'] != bootId ||
        grant['generation'] != hostGeneration ||
        grant['projectDb'] != projects[t['project']]) {
      return false;
    }
    if (_messagesEnabled && !_allowsMessage(t, book, preparing)) return false;
    final risks = _risks(book), seats = _seats(book);
    if (preparing
        ? (seats.length != 1 || !seats.contains(t['intent']))
        : seats.isNotEmpty) {
      return false;
    }
    if (!_withinPolicy(book, risks, now, addingCall: true)) return false;
    if (risks.isNotEmpty &&
        (grant['independent'] != true ||
            risks.any((id) => book.tickets[id]!['project'] == t['project']))) {
      return false;
    }
    for (final other in book.tickets.values) {
      if (preparing && other['intent'] == t['intent']) continue;
      final p = book.position(other);
      if (other['project'] == t['project'] &&
          p.terminal &&
          p.kind == ChargeKind.unknown) {
        return false;
      }
      if (grant['trial'] != null &&
          other['dispatch']['trial'] == grant['trial']) {
        return false;
      }
    }
    return true;
  }

  DispatchPosition dispatchPosition(String intent) => _exclusive(() {
    final t = _ticket(intent);
    final book = _book(t['month'] as String);
    final p = book.position(t);
    final a = _request(t['project'] as String, 'starting', intent);
    return (
      reserved: a == null && !p._unsent,
      consumed: a != null,
      seated: _seats(book).contains(intent),
      isolated: _risks(book).contains(intent),
      unsent: p._unsent,
      terminal: p.terminal,
      call: a?['call'] as String?,
      held: p.held,
      postings: _records('posted').values
          .where((e) => e['intent'] == intent)
          .length,
    );
  });

  bool _gate(_Json t, _BudgetBook book, {String? lease}) {
    final a = BudgetApproval._(t);
    final now = _checkedNow();
    return _month(now) == book.month &&
        _authority.authorizesBudget(a.digest, a.owner) &&
        _authority.verifiesPricing(t['quoteId'] as String) &&
        _dispatch.currentGrant(a.digest, lease) &&
        _preview(a, book, now, preparing: true, adjudicating: true).canReserve;
  }

  DispatchPreparation prepareDispatch(String intent, List<int> wire) {
    _require(!_messagesEnabled, 'Use sendMessage');
    return _prepareDispatch(intent, List<int>.unmodifiable(wire));
  }

  DispatchPreparation _prepareDispatch(String intent, List<int> bytes) =>
      _exclusive(() {
        final t = _ticket(intent);
        final project = t['project'] as String;
        final now = _observeBudget();
        _require(
          _state['pending'] == null &&
              !_records('bound').containsKey(intent) &&
              bytes.every((b) => b >= 0 && b <= 255) &&
              sha256.convert(bytes).toString() == t['quote']['wire'],
          'Invalid preparation',
        );
        final db = _projectDb(project);
        final binding = {
          'ticket': _digest(t),
          'permit': t['permit'],
          'attempt': t['quote']['attempt'],
          'version': _next(db, 'request_event'),
        };
        _dispatchWrite(db, DispatchStep.projectBound, () {
          _require(_gate(t, _book(_month(now))), 'Invalid grant');
          _projectEvent(project, 'bound', intent, binding);
        });
        _dispatchWrite(_db, DispatchStep.desktopBound, () {
          _require(
            _digest(_request(project, 'bound', intent)!) == _digest(binding) &&
                _gate(t, _book(_month(now))),
            'Binding changed',
          );
          _desktopEvent('bound', intent, binding);
        });
        final marker = _marker(t);
        _boundary(DispatchStep.prepared, false);
        _require(_state['unarmed'] == intent, 'Missing reservation witness');
        _publish({'pending': marker, 'armed': intent, 'unarmed': null});
        _boundary(DispatchStep.prepared, true);
        return DispatchPreparation._(this, intent, marker, bytes);
      });

  _Json _confirmation(_Json t, _Json starting) => {
    'ticket': _digest(t),
    'call': starting['call'],
    'seq': starting['seq'],
    'digest': _digest(starting),
  };

  /// Revalidate the already-verified projection by data_version while holding
  /// the host lock. Only this connection's own writes leave its value unchanged.
  List<int> _versions() => [
    for (final db in _connections.values)
      db.select('PRAGMA data_version').single.values.first as int,
  ];

  String commitDispatch(
    DispatchPreparation preparation, {
    required String lease,
    required OfflineReceiver receiver,
  }) {
    _require(!_messagesEnabled, 'Use sendMessage');
    return _commitDispatch(preparation, lease, receiver._receive);
  }

  String _commitDispatch(
    DispatchPreparation preparation,
    String lease,
    void Function(String, String) submit,
  ) => _exclusive(() {
    _names([lease]);
    final id = preparation.intent;
    final t = _ticket(id);
    final project = t['project'] as String;
    final db = _projectDb(project);
    _require(
      identical(preparation._host, this) &&
          !preparation._used &&
          _state['pending'] == preparation._marker &&
          _state['armed'] == id &&
          preparation._marker == _marker(t),
      'Inactive preparation',
    );
    preparation._used = true;
    final now = _observeBudget();
    final versions = _versions();
    // A replacement can leave the original SQLite handles healthy. Check the
    // live directory entries as well as data_version, without reaching into
    // registry storage or waiting for any asynchronous work in A/B.
    final files = [
      for (final name in [_owner, _desktop, _projectFile(project)])
        File(p.join(_root, name)),
    ];
    final stamped = [for (final file in files) file.statSync().changed];
    final book = _book(_month(now));
    final binding = _records('bound')[id]!;
    final wire = sha256.convert(preparation._wire).toString();
    final call = _id();
    final seq = _next(db, 'request_event');
    final a = {
      'seq': seq,
      'call': call,
      'binding': _digest(binding),
      'ticket': _digest(t),
      'wire': wire,
    };
    final consumed = _confirmation(t, a);
    final aRow = [seq, 'starting', id, jsonEncode(a)];
    final cRow = [
      _next(_db, 'entry'),
      'consumed',
      id,
      jsonEncode(consumed),
      null,
    ];
    final runRow = [
      seq + 1,
      'running',
      id,
      jsonEncode({'call': call, 'confirmation': _digest(consumed)}),
    ];
    final proofRow = [
      seq + 1,
      'notStarted',
      id,
      jsonEncode({
        'call': call,
        'confirmation': _digest(consumed),
        'nonce': _id(),
      }),
    ];
    // Anchor the only possible committed prefixes before A. Store hashes, not
    // rows or a capability to manufacture a proof after a crash. No external
    // registry reads or writes occur from BEGIN A through COMMIT B.
    _require(_gate(t, book, lease: lease), 'Preparation no longer eligible');
    _verify();
    _publish({
      'window': [
        _state['checkpoint'],
        _checkpoint(projectId: project, extra: [aRow]),
        for (final end in [null, runRow, proofRow])
          _checkpoint(
            projectId: project,
            extra: [aRow, ?end],
            confirmation: cRow,
          ),
      ],
    });
    void owns() {
      _require(
        !_closed &&
            !_connections[_owner]!.autocommit &&
            _digest(_versions()) == _digest(versions) &&
            files.indexed.every(
              (e) =>
                  FileSystemEntity.typeSync(e.$2.path, followLinks: false) ==
                      FileSystemEntityType.file &&
                  e.$2.statSync().changed == stamped[e.$1],
            ),
        'Lost dispatch ownership',
      );
    }

    bool eligible() =>
        wire == t['quote']['wire'] &&
        binding['ticket'] == _digest(t) &&
        _digest(_request(project, 'bound', id)!) == _digest(binding) &&
        _gate(t, book, lease: lease) &&
        (!_messagesEnabled || _activeMessage!.valid(this, lease));
    void commit(Database target, DispatchStep step, void Function() action) {
      target.execute('BEGIN IMMEDIATE');
      try {
        owns();
        action();
        _boundary(step, false);
        target.execute('COMMIT');
        _boundary(step, true);
      } finally {
        if (!target.autocommit) target.execute('ROLLBACK');
      }
    }

    commit(db, DispatchStep.starting, () {
      _require(eligible(), 'A denied');
      owns();
      db.execute('INSERT INTO request_event VALUES (?,?,?,?)', aRow);
    });
    commit(_db, DispatchStep.consumed, () {
      _require(
        _digest(_request(project, 'starting', id)!) == _digest(a) &&
            _digest(_records('bound')[id]!) == _digest(binding),
        'Unconfirmed project A',
      );
      _insert(_db, cRow);
      _verifiedBook = null;
    });
    var sent = false;
    db.execute('BEGIN IMMEDIATE');
    try {
      owns();
      _require(
        _digest(_request(project, 'starting', id)!) == _digest(a) &&
            _digest(_records('consumed')[id]!) == _digest(consumed),
        'Missing confirmation',
      );
      sent = eligible();
      owns();
      if (sent) submit(call, wire);
      db.execute(
        'INSERT INTO request_event VALUES (?,?,?,?)',
        sent ? runRow : proofRow,
      );
      final step = sent ? DispatchStep.running : DispatchStep.notStarted;
      _boundary(step, false);
      db.execute('COMMIT');
      _boundary(step, true);
    } finally {
      if (!db.autocommit) {
        db.execute('ROLLBACK');
        _resetVerification();
      }
    }
    _finishDispatchCheckpoint();
    if (!sent) {
      _recoverDispatch();
      throw StateError('B denied before handoff');
    }
    return call;
  });

  // A project evidence event is also the outbox. A posting includes all
  // projects conservatively: a corrected proof may affect even archived peers.
  Iterable<_Json> _outbox() sync* {
    final done = _records('synced');
    for (final project in projects.keys) {
      for (final row in _projectDb(project).select(
        "SELECT id,body FROM request_event WHERE kind='evidence' ORDER BY seq",
      )) {
        if (!done.containsKey(row['id'])) {
          yield jsonDecode(row['body'] as String) as _Json;
        }
      }
    }
  }

  void _storeEvidence(_Json t, String type, _Json data, {_Json? reply}) {
    final project = t['project'] as String;
    final id = t['intent'] as String;
    final event = {
      'intent': id,
      'ticket': _digest(t),
      'type': type,
      'reply': ?reply,
      'data': data,
    };
    final key = _digest(event);
    final existing = _request(project, 'evidence', key);
    if (existing == null) {
      _require(_outbox().isEmpty, 'Reconcile the previous posting first');
      _dispatchWrite(_projectDb(project), DispatchStep.evidence, () {
        _projectEvent(project, 'evidence', key, event);
        if (reply != null) _projectEvent(project, 'response', id, {'key': key});
      });
    } else {
      _require(_digest(existing) == key, 'Changed evidence');
    }
    _finishPosting(event);
  }

  void _finishPosting(_Json event) {
    final key = _digest(event);
    if (_records('synced').containsKey(key)) return;
    final id = event['intent'] as String;
    final t = _ticket(id);
    final project = t['project'] as String;
    final data = event['data'] as _Json;
    _require(
      _digest(t) == event['ticket'] &&
          _digest(_request(project, 'evidence', key)!) == key,
      'Evidence not owned',
    );
    if (!_records('posted').containsKey(key)) {
      _observeBudget(posting: true);
      _dispatchWrite(_db, DispatchStep.posted, () {
        switch (event['type']) {
          case 'pricing':
            _require(
              data['quote'] == t['quoteId'] &&
                  _records('consumed')[id]?['call'] == data['call'] &&
                  !_records('budgetUnsent').containsKey(id),
              'Foreign evidence',
            );
            _desktopEvent('pricingFact', _digest(data), data);
          case 'unsent':
            _require(
              !_pricing()._positions[t['quoteId']]!._hasFacts &&
                  _request(project, 'running', id) == null,
              'Conflicting proof',
            );
            _desktopEvent('budgetUnsent', id, {
              'quote': t['quoteId'],
              'digest': key,
            });
          case 'isolation':
            _desktopEvent('isolated', id, data);
          default:
            throw StateError('Unsupported evidence');
        }
        _desktopEvent('posted', key, {
          'intent': id,
          'event': key,
          'version': _next(_db, 'entry'),
          'projects': projects,
        });
      });
    }
    final posting = _records('posted')[key]!;
    _require(
      posting['intent'] == id &&
          posting['event'] == key &&
          _digest(posting['projects'] as Map) == _digest(projects),
      'Posting mismatch',
    );
    final ack = {
      'event': key,
      'version': posting['version'],
      'posting': _digest(posting),
    };
    for (final peer in projects.keys) {
      if (_request(peer, 'ack', key) == null) {
        _dispatchWrite(_projectDb(peer), DispatchStep.acknowledged, () {
          _projectEvent(peer, 'ack', key, ack);
        });
      }
    }
    _dispatchWrite(_db, DispatchStep.synced, () {
      _require(
        projects.keys.every(
          (peer) => _digest(_request(peer, 'ack', key)!) == _digest(ack),
        ),
        'Missing project confirmation',
      );
      _desktopEvent('synced', key, ack);
    });
    _retireMarker(t);
  }

  void _retireMarker(_Json t) {
    final id = t['intent'] as String;
    if (_state['armed'] != id) return;
    final p = _pricing()._positions[t['quoteId']]!;
    if (!p._unsent && !p.terminal && !_records('isolated').containsKey(id)) {
      return;
    }
    _verify();
    _require(
      _state['pending'] == _marker(t) && _outbox().isEmpty,
      'Unconfirmed retirement',
    );
    _publish({'pending': null, 'armed': null});
  }

  /// The attested usage evidence reference identifies the managed reply. The
  /// full fact binds it to the call and lock; no reply bytes are persisted.
  void postDispatchEvidence(String intent, PricingFact fact) => _exclusive(() {
    final t = _ticket(intent);
    final data = fact._data;
    _require(
      data['quote'] == t['quoteId'] &&
          _records('consumed')[intent]?['call'] == data['call'] &&
          !_records('budgetUnsent').containsKey(intent),
      'Unmatched dispatch evidence',
    );
    if (!_records('pricingFact').containsKey(fact.digest)) _attest(fact.digest);
    _storeEvidence(t, 'pricing', data);
  });

  /// The external witness must independently prove the armed preparation
  /// never entered A. A missing local row or an expired lease is insufficient.
  String preStartProofDigest(String intent, String proof) =>
      _exclusive(() => _preStartProof(_ticket(intent), proof));
  String _preStartProof(_Json t, String proof) {
    _names([proof]);
    return _digest(['no-project-A', _marker(t), proof]);
  }

  void reconcilePreStart(String intent, String proof) => _exclusive(() {
    final t = _ticket(intent);
    final witness = _preStartProof(t, proof);
    _require(
      _state['armed'] == intent &&
          _state['pending'] == _marker(t) &&
          t['dispatch']['boot'] != bootId &&
          _request(t['project'] as String, 'starting', intent) == null &&
          !_records('consumed').containsKey(intent) &&
          _authority.verifiesBudgetEvidence(witness),
      'No independent pre-start proof',
    );
    _storeEvidence(t, 'unsent', {
      'fenced': t['dispatch']['boot'],
      'witness': witness,
    });
  });

  /// Independent evidence must cover local stop, revoked execution, absence
  /// of external operations, and the owner's approval of this exact exposure.
  BudgetApproval proposeIsolation(
    String intent, {
    required String owner,
    required String reason,
    required String stopEvidence,
  }) => _exclusive(() {
    _names([owner, reason, stopEvidence]);
    final t = _ticket(intent);
    final now = _observeBudget();
    final book = _book(_month(now));
    final policy = _dispatch.riskPolicy;
    final risks = _risks(book)..add(intent);
    _require(
      policy != null &&
          _state['armed'] == intent &&
          _activeMessage?.intent != intent &&
          book.consumed.contains(intent) &&
          _seats(book).contains(intent) &&
          !book.unsafe(t) &&
          _withinPolicy(book, risks, now, addingCall: false),
      'Isolation denied',
    );
    return BudgetApproval._({
      ..._header('isolate:$intent', owner, _month(now)),
      'kind': 'isolation',
      'ticket': _digest(t),
      'intent': intent,
      'reason': reason,
      'stop': stopEvidence,
      'policy': policy!._terms(this),
      'risks': {
        for (final id in risks.toList()..sort())
          id: book.position(book.tickets[id]!).held.toString(),
      },
    });
  });
  void isolateDispatch(BudgetApproval approval) => _exclusive(() {
    final d = approval._data;
    _require(d['kind'] == 'isolation', 'Wrong approval');
    final id = d['intent'] as String;
    final t = _ticket(id);
    final now = _observeBudget();
    final book = _book(_month(now));
    _approve(approval);
    _require(
      d['month'] == book.month &&
          _state['armed'] == id &&
          _activeMessage?.intent != id &&
          _seats(book).contains(id) &&
          book.consumed.contains(id) &&
          !book.unsafe(t) &&
          _authority.verifiesBudgetEvidence(approval.digest) &&
          _dispatch.riskPolicy?.digestFor(this) ==
              _digest(d['policy'] as Map) &&
          _withinPolicy(book, _risks(book)..add(id), now, addingCall: false),
      'Invalid stop or risk approval',
    );
    _storeEvidence(t, 'isolation', d);
  });

  // Called after changing boot under the exclusive owner lock. Only project A
  // may drive consumption forward. There is intentionally no edge back to B.
  void _recoverDispatch() {
    final tickets = _records('budgetTicket');
    final confirmations = _records('consumed');
    final bindings = _records('bound');
    final refunded = _records('budgetUnsent');
    final armed = _state['armed'] as String?;
    _require(
      armed == null
          ? _state['pending'] == null
          : tickets.containsKey(armed) &&
                _state['pending'] == _marker(tickets[armed]!),
      'Unmatched pending marker',
    );
    for (final entry in tickets.entries) {
      final t = entry.value;
      final id = entry.key;
      final project = t['project'] as String;
      final binding = _request(project, 'bound', id);
      final bound = bindings[id];
      final a = _request(project, 'starting', id);
      final confirmation = confirmations[id];
      _require(
        (binding == null || binding['ticket'] == _digest(t)) &&
            (bound == null ||
                (binding != null && _digest(binding) == _digest(bound))) &&
            (a == null ||
                (bound != null &&
                    a['ticket'] == _digest(t) &&
                    a['binding'] == _digest(bound))) &&
            (confirmation == null ||
                (a != null &&
                    _digest(_confirmation(t, a)) == _digest(confirmation))),
        'Missing or contradictory project A',
      );
      if (a != null && confirmation == null) {
        _require(armed == id, 'Missing preparation for A');
        _dispatchWrite(_db, DispatchStep.consumed, () {
          _desktopEvent('consumed', id, _confirmation(t, a));
        });
      }
    }
    for (final event in _outbox().toList()) {
      _finishPosting(event);
    }
    for (final entry in tickets.entries) {
      final t = entry.value;
      final id = entry.key;
      final project = t['project'] as String;
      if (!refunded.containsKey(id)) {
        final proof = _request(project, 'notStarted', id);
        if (proof != null) {
          _require(
            _records('consumed')[id]?['call'] == proof['call'],
            'Unmatched no-handoff proof',
          );
          _storeEvidence(t, 'unsent', proof);
        } else if (_request(project, 'starting', id) == null && armed != id) {
          // A verified checkpoint for an earlier generation which never crossed
          // the protected arming boundary. Fence both sides before releasing.
          _require(
            _state['unarmed'] == id &&
                t['dispatch']['boot'] != bootId &&
                t['dispatch']['generation'] < hostGeneration,
            'Live reservation',
          );
          _storeEvidence(t, 'unsent', {
            'fenced': t['dispatch']['boot'],
            'head': _state['checkpoint'],
          });
        }
      }
      _retireMarker(t);
    }
  }
}
