part of 'ledger_identity.dart';

enum ReviewRole { finance, technical }

typedef ReviewAuthority = ({
  String subject,
  ReviewRole role,
  String domain,
  int version,
});
typedef EvidenceRef = ({int version, String digest});

/// The registry must check original records (including the author, submitter,
/// evidence versions, exact ownership and exclusion), not a screenshot or a
/// role asserted by the submitter. Approval of the decision is a separate act.
abstract interface class OfflineReviewEvidence {
  bool verifiesOriginals(String digest);
}

enum ReviewStep { appended, projecting, installed, committed, acknowledging }

abstract interface class OfflineReviewProbe {
  void reviewBoundary(ReviewStep step);
}

/// A claim against a single intent. On priced ledgers the amounts are checked
/// against replay, never used to manufacture a charge or a credit.
final class LedgerDispute {
  const LedgerDispute({
    required this.id,
    required this.project,
    required this.domain,
    required this.basis,
    required this.quote,
    required this.proof,
    required this.intent,
    required this.call,
    required this.freezeReason,
    required this.target,
    required this.replacement,
    required this.submitter,
    required this.originalAuthor,
    required this.held,
    required this.afterExclusion,
    required this.disputed,
  });

  final String id,
      project,
      domain,
      basis,
      quote,
      proof,
      intent,
      call,
      freezeReason;
  final String submitter, originalAuthor;
  final EvidenceRef target, replacement;
  final BigInt held, afterExclusion, disputed;

  _Json _body() {
    final fields = {
      'id': id,
      'project': project,
      'domain': domain,
      'basis': basis,
      'quote': quote,
      'proof': proof,
      'intent': intent,
      'call': call,
      'freeze': freezeReason,
      'submitter': submitter,
      'author': originalAuthor,
      'target': target.digest,
      'replacement': replacement.digest,
    };
    _require(
      fields.values.every((s) => s.isNotEmpty && s.trim() == s && s != '*') &&
          target.version > 0 &&
          replacement.version > 0 &&
          target != replacement &&
          held >= afterExclusion &&
          afterExclusion >= BigInt.zero &&
          disputed > BigInt.zero,
      'Incomplete dispute',
    );
    return {
      ...fields,
      'targetVersion': target.version,
      'replacementVersion': replacement.version,
      'held': held.toString(),
      'after': afterExclusion.toString(),
      'disputed': disputed.toString(),
    };
  }
}

final class ReviewDecision {
  const ReviewDecision({
    required this.id,
    required this.identity,
    required this.target,
    required this.scope,
    required this.auditHead,
    required this.reviewer,
    required this.reason,
    required this.expiresUtcMs,
  });

  final String id, identity, target, scope, auditHead, reason;
  final ReviewAuthority reviewer;
  final int expiresUtcMs;
  String get scopeDigest => _digest(scope);
  String get text => jsonEncode([
    id,
    identity,
    target,
    scope,
    scopeDigest,
    auditHead,
    'exclude-unrelated',
    reviewer.subject,
    reviewer.role.name,
    reviewer.domain,
    reviewer.version,
    reason,
    expiresUtcMs,
  ]);
  String get digest => _digest(text);
}

typedef ReviewPosition = ({
  BigInt held,
  BigInt disputed,
  int consumed,
  bool frozen,
});

extension LedgerReviews on OfflineLedger {
  void recordDispute(LedgerDispute dispute) => _exclusive(() {
    _require(projects.containsKey(dispute.project), 'Unknown project');
    final row = dispute._body();
    final body = jsonEncode(row);
    final prior = _db.select(
      "SELECT body FROM entry WHERE kind='dispute' AND id=?",
      [dispute.id],
    );
    if (prior.isNotEmpty) {
      _require(prior.single['body'] == body, 'Conflicting dispute');
      return;
    }
    if (_registry is OfflinePricingAuthority) {
      final p = _pricing()._positions[dispute.quote];
      _require(
        p != null &&
            p.quote.project == dispute.project &&
            p.quote.pricingBasisId == dispute.basis &&
            p.quote._data['basis']['domain'] == dispute.domain &&
            !p._unsent &&
            (_budgeted
                ? (_tickets[dispute.intent]?['quoteId'] == dispute.quote)
                : p.quote.attempt == dispute.intent) &&
            (dispute.freezeReason == 'ownership' ||
                dispute.freezeReason == 'fork' ||
                dispute.freezeReason == 'invalid') &&
            !_records('dispute').values.any(
              (e) =>
                  e['target'] == dispute.target.digest &&
                  e['quote'] == dispute.quote,
            ),
        'Unmatched or duplicate pricing dispute',
      );
    }
    _append('dispute', dispute.id, body, project: dispute.project);
  });

  void _reviewBoundary(ReviewStep step) {
    final source = _registry;
    if (source is OfflineReviewProbe) {
      (source as OfflineReviewProbe).reviewBoundary(step);
    }
  }

  String originalsDigest(LedgerDispute dispute) =>
      _originalsDigest(dispute._body());
  String _originalsDigest(_Json row) =>
      _digest(['originals.v1', _identity, row]);
  void _validateOriginals(_Json d) {
    final source = _registry;
    _require(
      source is OfflineReviewEvidence &&
          (source as OfflineReviewEvidence).verifiesOriginals(
            _originalsDigest(d),
          ),
      'Verified originals required',
    );
    final facts = _records('pricingFact');
    final replacement = facts[d['replacement']];
    final fork = d['freeze'] == 'fork';
    if (d['freeze'] == 'invalid') {
      final invalid = _records('quarantine')[d['target']];
      _require(
        invalid != null &&
            invalid['version'] == d['targetVersion'] &&
            (d['replacementVersion'] as int) >= (invalid['version'] as int) &&
            invalid['quote'] == d['quote'] &&
            invalid['call'] == d['call'] &&
            invalid['source'] == replacement?['receipt'],
        'Wrong quarantined receipt',
      );
    }
    final target = facts[d['target']];
    final quote = d['quote'] as String;
    final current = _pricing()._positions[quote]!;
    final next = fork
        ? _replayPricing(alsoExclude: d['target'] as String)._positions[quote]!
        : current;
    _require(
      replacement != null &&
          d['target'] != d['replacement'] &&
          replacement['quote'] == quote &&
          replacement['call'] == d['call'] &&
          replacement['version'] == d['replacementVersion'] &&
          replacement['kind'] == 'debit' &&
          next.terminal &&
          next.actual != null &&
          !next._conflict &&
          !facts.values.any(
            (e) =>
                e['quote'] == quote &&
                e['kind'] == 'debit' &&
                (e['version'] as int) > (replacement['version'] as int),
          ) &&
          next.actual == _money(replacement['amount']) &&
          next._baseHeld == _money(d['after']) &&
          (d['proof'] == next._proof || d['proof'] == d['replacement']) &&
          (fork
              ? (target != null &&
                    target['quote'] == quote &&
                    target['call'] == d['call'] &&
                    target['kind'] == 'debit' &&
                    target['version'] == d['targetVersion'] &&
                    target['version'] == replacement['version'] &&
                    target['amount'] == d['disputed'] &&
                    current._conflict &&
                    current._baseHeld == _money(d['held']))
              : target == null),
      'Evidence does not establish this exclusion',
    );
  }

  // Follow shared rules and colliding receipt owners across projects.
  Object _pricingScope(List<_Json> cases) {
    final prices = _pricing();
    final facts = _records('pricingFact');
    final linked = {for (final d in cases) d['quote'] as String};
    final byQuote = <String, List<String>>{};
    for (final e in facts.entries) {
      (byQuote[e.value['quote'] as String] ??= []).add(e.key);
    }
    final index = <(String, Object), List<String>>{};
    final keys = <String, List<(String, Object)>>{};
    for (final e in prices._positions.entries) {
      final terms = e.value.quote._data['basis'] as _Json;
      final refs = <(String, Object)>[
        ('basis', e.value.quote.pricingBasisId),
        for (final rule in [
          ...terms['initial'] as List,
          ...terms['convergence'] as List,
        ])
          ('rule', rule as String),
        for (final id in byQuote[e.key] ?? const <String>[]) ...[
          ('call', facts[id]!['call'] as String),
          if (facts[id]!['receipt'] != null)
            (
              'receipt',
              (terms['domain'] as String, facts[id]!['receipt'] as String),
            ),
        ],
      ];
      keys[e.key] = refs;
      for (final ref in refs) {
        (index[ref] ??= []).add(e.key);
      }
    }
    final queue = linked.toList();
    while (queue.isNotEmpty) {
      for (final ref in keys[queue.removeLast()]!) {
        for (final id in index.remove(ref) ?? const <String>[]) {
          if (linked.add(id)) queue.add(id);
        }
      }
    }
    final dependencies = <String>{_formula};
    final ticketIds = <String>{};
    final affected = <Object>[];
    for (final id in linked.toList()..sort()) {
      final p = prices._positions[id]!;
      final terms = p.quote._data['basis'] as _Json;
      dependencies.addAll([
        terms['domain'] as String,
        ...(terms['initial'] as List).cast<String>(),
        ...(terms['convergence'] as List).cast<String>(),
      ]);
      for (final f in byQuote[id] ?? const <String>[]) {
        if (facts[f]!['proof'] != null) {
          dependencies.add(facts[f]!['proof'] as String);
        }
      }
      affected.add([
        id,
        p.quote.project,
        projects[p.quote.project],
        p.quote.pricingBasisId,
        _chargeState(p),
        byQuote[id],
      ]);
    }
    final intents = <Object>[];
    for (final e in _tickets.entries) {
      if (!linked.contains(e.value['quoteId'])) continue;
      ticketIds.add(e.key);
      intents.add([e.key, _digest(e.value)]);
    }
    return [
      affected,
      intents,
      for (final kind in [
        'receiptPending',
        'receiptProcessed',
        'quarantine',
        'pricingLoss',
        'statement',
        'statementBreach',
        'dispute',
        'isolated',
        'budgetUnsent',
        'consumed',
        'budgetRevoked',
        'posted',
      ])
        for (final e in _records(kind).entries)
          if (ticketIds.contains(e.key) ||
              ticketIds.contains(e.value['intent']) ||
              linked.contains(e.value['quote']) ||
              dependencies.contains(e.key) ||
              dependencies.contains(e.value['domain']) ||
              dependencies.contains(e.value['ref']) ||
              e.value['unresolved'] == true ||
              e.value['loss'] == 'desktop' ||
              (kind == 'budgetRevoked' &&
                  (e.value['intents'] as List).any(ticketIds.contains)))
            [kind, e.key, _digest(e.value)],
      for (final row in _db.select(
        "SELECT id,body FROM entry WHERE kind='bound' ORDER BY id",
      ))
        if (ticketIds.contains(row['id']))
          [row['id'], _digest(row['body'] as String)],
    ];
  }

  // The absence of a final sync is a durable admission fence. Restart only
  // completes missing mirrors, never reconsumes a disposition.
  void _finishReviews() {
    if (_registry is! OfflinePricingAuthority) return;
    final synced = _records('reviewSync');
    for (final e in _records('review').entries) {
      if (synced.containsKey(e.key)) continue;
      for (final project in projects.keys) {
        final key = _digest([e.key, project]);
        final body = jsonEncode({
          'decision': e.value['digest'],
          'db': projects[project],
        });
        final prior = _db.select(
          "SELECT body FROM entry WHERE kind='reviewAck' AND id=?",
          [key],
        );
        if (prior.isEmpty) {
          _reviewBoundary(ReviewStep.acknowledging);
          _append('reviewAck', key, body, project: project);
        } else {
          _require(
            prior.single['body'] == body,
            'Contradictory review acknowledgement',
          );
        }
      }
      _append(
        'reviewSync',
        e.key,
        jsonEncode({'decision': e.value['digest'], 'projects': projects}),
      );
      if (_dispatchEnabled && _state['armed'] != null) {
        final d = _records('dispute')[e.value['target']]!;
        if (d['intent'] == _state['armed']) {
          _retireMarker(_ticket(d['intent'] as String));
        }
      }
    }
  }

  /// No raw call, project, account, reviewer, evidence or reason in exports.
  String exportReview() => _exclusive(() {
    final done = _records('review').values.map((r) => r['target']).toSet();
    final archived = _records('reviewArchive');
    return jsonEncode([
      for (final e in _records('dispute').entries)
        if (!done.contains(e.key))
          {
            'case': _digest([_billingIdentity, e.key]),
            'disputed': e.value['disputed'],
            'held':
                _pricing()._positions[e.value['quote']]?.held.toString() ??
                e.value['held'],
            'archived': archived.containsKey(e.key),
            'requires': [
              'verified-originals',
              'independent-review',
              'project-sync',
            ],
          },
    ]);
  });
  void archiveReview(String id, String reason) => _exclusive(() {
    _names([id, reason]);
    _require(_records('dispute').containsKey(id), 'Unknown dispute');
    final prior = _records('reviewArchive')[id];
    if (prior != null) {
      _require(prior['reason'] == reason, 'Changed archive reason');
      return;
    }
    _append('reviewArchive', id, jsonEncode({'reason': reason}));
  });

  Map<String, _Json> _records(String kind) => {
    for (final row in _db.select(
      'SELECT id,body FROM entry WHERE kind=? ORDER BY id',
      [kind],
    ))
      row['id'] as String: jsonDecode(row['body'] as String) as _Json,
  };

  /// The consumed entry is itself the disposition; no second, mutable release
  /// flag can get out of sync with it. Never sum this with a budget balance.
  ReviewPosition get reviewPosition => _exclusive(() {
    final decisions = _records('review');
    final excluded = decisions.values.map((r) => r['target']).toSet();
    final priced = _registry is OfflinePricingAuthority;
    var held = priced ? _pricing().held : BigInt.zero;
    var disputed = BigInt.zero;
    for (final row in _records('dispute').values) {
      final resolved = excluded.contains(row['id']);
      if (!priced) {
        held += BigInt.parse(row[resolved ? 'after' : 'held'] as String);
      }
      if (!resolved) disputed += BigInt.parse(row['disputed'] as String);
    }
    return (
      held: held,
      disputed: disputed,
      consumed: decisions.length,
      frozen:
          disputed != BigInt.zero ||
          _state['pending'] != null ||
          (priced &&
              (_pricing().paused ||
                  _pricing()._positions.values.any((p) => p.frozen))),
    );
  });

  // Follow transitive dependencies, including newly linked projects. Bind
  // reviewed and unresolved versions alike, but not unrelated journal traffic.
  String _scope(String target, ReviewAuthority reviewer) {
    final all = _records('dispute');
    final row = all[target];
    _require(
      row != null &&
          reviewer.domain == row['domain'] &&
          reviewer.version > 0 &&
          reviewer.subject.trim().isNotEmpty &&
          reviewer.subject == reviewer.subject.trim() &&
          reviewer.subject != '*' &&
          reviewer.subject != row['submitter'] &&
          reviewer.subject != row['author'],
      'Independent reviewer required',
    );
    final resolved = _records('review').values.map((r) => r['target']).toSet();
    _require(!resolved.contains(target), 'Already resolved');
    // The same evidence can change roles between two disputes. Index both
    // sides in one namespace; other identifiers retain their own namespaces.
    final index = <(String, String), List<String>>{};
    for (final entry in all.entries) {
      for (final field in [
        'basis',
        'quote',
        'proof',
        'intent',
        'call',
        'target',
        'replacement',
      ]) {
        final key = (
          field == 'replacement' ? 'target' : field,
          entry.value[field] as String,
        );
        (index[key] ??= []).add(entry.key);
      }
    }
    final linked = {target};
    final queue = [target];
    while (queue.isNotEmpty) {
      final current = all[queue.removeLast()]!;
      for (final field in [
        'basis',
        'quote',
        'proof',
        'intent',
        'call',
        'target',
        'replacement',
      ]) {
        final key = (
          field == 'replacement' ? 'target' : field,
          current[field] as String,
        );
        for (final id in index.remove(key) ?? const <String>[]) {
          if (linked.add(id)) queue.add(id);
        }
      }
    }
    return jsonEncode([
      if (_registry is OfflinePricingAuthority)
        _pricingScope([for (final id in linked.toList()..sort()) all[id]!]),
      for (final id in linked.toList()..sort())
        [projects[all[id]!['project']], all[id], resolved.contains(id)],
    ]);
  }

  /// Produces unsigned material only. The host must acquire an independent
  /// approval for the complete text outside the ledger transaction.
  ReviewDecision propose({
    required String id,
    required String target,
    required ReviewAuthority reviewer,
    required String reason,
    required DateTime expires,
  }) => _exclusive(() {
    _require(
      id.trim().isNotEmpty && reason.trim().isNotEmpty,
      'Missing decision details',
    );
    return ReviewDecision(
      id: id,
      identity: _identity,
      target: target,
      scope: _scope(target, reviewer),
      auditHead: _state['checkpoint'] as String,
      reviewer: reviewer,
      reason: reason,
      expiresUtcMs: expires.millisecondsSinceEpoch,
    );
  });

  /// Returns the original ledger sequence on exact replay, never another release.
  int consume(ReviewDecision decision) => _exclusive(() {
    _require(
      decision.identity == _identity &&
          decision.id.trim().isNotEmpty &&
          decision.reason.trim().isNotEmpty,
      'Wrong review identity',
    );
    final prior = _db.select(
      "SELECT seq,body FROM entry WHERE kind='review' AND id=?",
      [decision.id],
    );
    if (prior.isNotEmpty) {
      final consumed = jsonDecode(prior.single['body'] as String) as _Json;
      _require(
        consumed['text'] == decision.text &&
            consumed['digest'] == decision.digest,
        'Conflicting decision',
      );
      _finishReviews();
      return prior.single['seq'] as int;
    }
    final priced = _registry is OfflinePricingAuthority;
    if (_budgeted) _observeBudget(posting: true);
    final dispute = _records('dispute')[decision.target];
    _require(dispute != null, 'Unknown dispute');
    // The result records rules already breached before an exclusion. Replaying
    // without the rejected branch must not erase a previously observed breach.
    final body = jsonEncode({
      'target': decision.target,
      'text': decision.text,
      'digest': decision.digest,
      if (priced && dispute!['freeze'] == 'fork')
        'retainedConvergence': _pricing()._convergence.toList()..sort(),
    });
    _append(
      'review',
      decision.id,
      body,
      validate: () {
        _require(
          _scope(decision.target, decision.reviewer) == decision.scope,
          'Stale review scope',
        );
        final d = dispute!;
        if (_state['pending'] != null) {
          // A fork can precede terminal usage, in which case the conflict
          // itself prevents retirement. Only reconcile that exact consumed A.
          _require(
            _dispatchEnabled &&
                d['freeze'] == 'fork' &&
                _state['armed'] == d['intent'] &&
                _state['pending'] == _marker(_ticket(d['intent'] as String)) &&
                _records('consumed')[d['intent']]?['call'] == d['call'],
            'Unrelated pending preparation',
          );
        }
        if (priced) {
          _require(!_dispatchEnabled || _outbox().isEmpty, 'Pending posting');
          _validateOriginals(d);
        }
        _require(
          _registry.approvalFor(decision.digest) == decision.reviewer &&
              (_pricingTime ~/ 1000) < decision.expiresUtcMs,
          'Invalid approval',
        );
      },
    );
    final seq =
        _db.select("SELECT seq FROM entry WHERE kind='review' AND id=?", [
              decision.id,
            ]).single['seq']
            as int;
    if (priced) _finishReviews();
    return seq;
  });
}
