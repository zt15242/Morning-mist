part of 'ledger_identity.dart';

/// The same protected registry supplies a monotone UTC clock and independently
/// checks the entire approval or evidence. Never accept these from a request.
abstract interface class OfflineBudgetAuthority
    implements OfflinePricingAuthority {
  String get budgetAuthorityId;
  String get budgetCurrency;
  DateTime? get trustedUtc;
  bool authorizesBudget(String digest, String owner);
  bool verifiesBudgetEvidence(String digest);
}

String? _budgetProfile(OfflineLedgerRegistry registry) {
  if (registry is! OfflineBudgetAuthority) return null;
  final source = registry as OfflineBudgetAuthority;
  _names([source.budgetAuthorityId]);
  _require(
    RegExp(r'^[A-Z]{3}$').hasMatch(source.budgetCurrency),
    'Invalid currency',
  );
  return jsonEncode([
    'budget.v1',
    if (registry is OfflineDispatchAuthority) 'dispatch.v1',
    if (registry is OfflineMessagesAuthority) 'offline.messages.v1',
    if (registry is OfflineRebateAuthority) 'offline.quarterly-rebate.v1',
    source.budgetAuthorityId,
    source.budgetCurrency,
  ]);
}

String _month(DateTime utc) => utc.toIso8601String().substring(0, 7);
DateTime _utc(int us) => DateTime.fromMicrosecondsSinceEpoch(us, isUtc: true);
BigInt _positive(BigInt n) => n.isNegative ? BigInt.zero : n;
BigInt _money(dynamic s) => BigInt.parse(s as String);
String _scope(String? project, String? batch, String month) =>
    jsonEncode(project == null ? [month] : [project, batch]);

final class BudgetBalance {
  BudgetBalance._(this.limit, this.held, BigInt additional, this.paused)
    : worst = held + additional;
  final BigInt limit, held, worst;
  final bool paused;
  BigInt get available => paused ? BigInt.zero : _positive(limit - held);
  BigInt get excess => _positive(held - limit);
  bool get fits => !paused && worst <= limit;
}

/// A limit change is signed separately for each scope; the previous value and
/// immutable journal head are part of the text shown to the approving owner.
final class BudgetApproval {
  BudgetApproval._(this._data);
  final _Json _data;
  String get reviewText => jsonEncode(_data);
  String get digest => _digest(_data);
  String get owner => _data['owner'] as String;
}

final class BudgetPreview {
  BudgetPreview._(
    this.approval,
    this.desktop,
    this.project,
    this.batch,
    this.single,
    this.carry,
    this.supplement,
    this.attempts,
    this.eligible,
  );
  final BudgetApproval approval;
  final BudgetBalance desktop, project, batch, single;
  final BigInt carry, supplement;
  final int attempts;
  final bool eligible;
  bool get canReserve =>
      eligible && [desktop, project, batch, single].every((b) => b.fits);
}

/// One row per intent even when a provisional hold survives multiple closes.
final class BudgetMonth {
  BudgetMonth._(this._data);
  final _Json _data;
  String get month => _data['month'] as String;
  BigInt get held => _money(_data['held']);
  BigInt get limit => _money(_data['limit']);
  BigInt get carry => _money(_data['carry']);
  BigInt get supplement => _money(_data['supplement']);
  BigInt covered(String intent) =>
      _money(_data['entries'][intent]?['covered'] ?? '0');
  String get snapshot => jsonEncode(_data);
}

// Only the desktop journal is counted. Project mirrors, estimates, risk and
// statement amounts are deliberately absent from this projection.
final class _BudgetBook {
  _BudgetBook(
    this.month,
    this.pricing,
    this.tickets,
    this.limits,
    this.closed,
    this.bound,
    this.consumed,
    this.revoked,
    this.statements,
    this.frozenDomains,
  ) {
    for (final t in tickets.values) {
      _record(t);
    }
    totals[_desktopKey] = current + carry + supplement;
  }

  late final _desktopKey = _scope(null, null, month);
  final _projectKeys = <String, String>{};
  final _batchKeys = <(String, String), String>{};

  void record(_Json t) {
    _record(t);
    totals[_desktopKey] = current + carry + supplement;
  }

  void _record(_Json t) {
    final intent = t['intent'] as String;
    final p = position(t);
    final held = p.held;
    final project = p.quote.project;
    final batch = t['batch'] as String;
    (batches[(project, batch)] ??= []).add(t);
    permits.add(t['permit'] as String);
    commands[t['command'] as String] = t;
    attempts.add(p.quote.attempt);
    if (!bound.contains(intent) &&
        !revoked.contains(intent) &&
        t['archived'] != true) {
      active.add(t);
      approvalHashes[intent] = _digest(t);
    }
    for (final key in [
      _projectKeys[project] ??= _scope(project, null, month),
      _batchKeys[(project, batch)] ??= _scope(project, batch, month),
    ]) {
      totals[key] = (totals[key] ?? BigInt.zero) + held;
    }
    if (t['month'] == month) {
      current += held;
    } else if (!p._unsent &&
        !(p.terminal &&
            p.actual != null &&
            !p._conflict &&
            p._reviewHold == null)) {
      carry += held;
    } else {
      supplement += _positive(held - (closed?.covered(intent) ?? BigInt.zero));
    }
  }

  final String month;
  final PricingSnapshot pricing;
  final Map<String, _Json> tickets, limits;
  final BudgetMonth? closed;
  final Set<String> bound, consumed, revoked;
  bool countsAttempt(_Json t) =>
      consumed.contains(t['intent']) || !position(t)._unsent;
  final Map<String, StatementCheck> statements;
  final Set<String> frozenDomains;
  final totals = <String, BigInt>{};
  BigInt current = BigInt.zero, carry = BigInt.zero, supplement = BigInt.zero;
  ChargePosition position(_Json t) => pricing._positions[t['quoteId']]!;
  BigInt limit(String key) => _money(limits[key]?['limit'] ?? '0');
  bool blocked(String domain) =>
      frozenDomains.contains(domain) ||
      statements.values.any((s) => s.domain == domain && s.breach);
  final batches = <(String, String), List<_Json>>{};
  final permits = <String>{}, attempts = <String>{};
  final commands = <String, _Json>{};
  final active = <_Json>[];
  final approvalHashes = <String, String>{};
  Iterable<_Json> inBatch(String project, String batch) =>
      batches[(project, batch)] ?? const [];
  List<String> keys(String project, String batch) => [
    _scope(null, null, month),
    _scope(project, null, month),
    _scope(project, batch, month),
  ];
  bool unsafe(_Json t) {
    final p = position(t);
    return pricing.paused ||
        p.frozen ||
        blocked(p.quote._data['basis']['domain'] as String) ||
        keys(
          p.quote.project,
          t['batch'] as String,
        ).any((key) => (totals[key] ?? BigInt.zero) > limit(key));
  }

  _Json close(Map<String, List<String>> evidence) {
    final key = _scope(null, null, month);
    final entries = <_Json>[];
    for (final t in tickets.values) {
      final p = position(t);
      final intent = t['intent'] as String;
      final prior = closed?.covered(intent) ?? BigInt.zero;
      entries.add({
        'intent': intent,
        'origin': t['month'],
        'held': p.held.toString(),
        'covered': (p.held > prior ? p.held : prior).toString(),
        'versions': evidence[p.quote.quoteId] ?? <String>[],
        'terminal': p.terminal,
        'actual': p.actual?.toString(),
        'proof': p.convergenceProofId,
      });
    }
    return {
      'month': month,
      'limit': limit(key).toString(),
      'held': totals[key].toString(),
      'carry': carry.toString(),
      'supplement': supplement.toString(),
      'entries': {for (final e in entries) e['intent'] as String: e},
    };
  }
}

extension LedgerBudget on OfflineLedger {
  bool get _budgeted => _state['budget'] != null;
  OfflineBudgetAuthority get _authority {
    _require(_budgeted, 'No budget authority');
    return _registry as OfflineBudgetAuthority;
  }

  int get _pricingTime => _budgeted
      ? _checkedNow().microsecondsSinceEpoch
      : DateTime.now().microsecondsSinceEpoch;
  DateTime _checkedNow() {
    final now = _authority.trustedUtc;
    final watermark = _state['clock'] as int?;
    _require(
      now != null &&
          now.isUtc &&
          now.year >= 1 &&
          now.year <= 9999 &&
          _state['uncertain'] != true &&
          (watermark == null || now.microsecondsSinceEpoch >= watermark),
      'Uncertain budget clock',
    );
    return now!;
  }

  Map<String, _Json> get _tickets => _verifiedTickets ??= _readTickets();

  Map<String, _Json> _readTickets() {
    // Keep the original id order (also used by closes and reviews) without
    // holding every serialized approval alongside the decoded ticket graph.
    final query = _db.prepare(
      "SELECT id,body FROM entry WHERE kind='budgetTicket' ORDER BY id",
    );
    final tickets = <String, _Json>{};
    // A locked quote binds the canonical terms by their SHA-256 basisId. Only
    // share these immutable terms within this read of the anchored journal.
    final bases = <String, _Json>{};
    try {
      final cursor = query.selectCursor();
      while (cursor.moveNext()) {
        if (tickets.length % 512 == 0) _checkStop();
        final row = cursor.current;
        final ticket = jsonDecode(row['body'] as String) as _Json;
        final quote = ticket['quote'] as _Json;
        final id = quote['basisId'] as String;
        quote['basis'] = bases[id] ??= quote['basis'] as _Json;
        tickets[row['id'] as String] = ticket;
      }
      return tickets;
    } finally {
      query.close();
    }
  }

  _BudgetBook _book(String month) {
    final cached = _verifiedBook;
    if (cached != null && cached.month == month && cached.statements.isEmpty) {
      return cached;
    }
    return _verifiedBook = _buildBook(month);
  }

  _BudgetBook _buildBook(String month) {
    final limits = <String, _Json>{};
    for (final row in _db.select(
      "SELECT body FROM entry WHERE kind='budgetLimit' ORDER BY seq",
    )) {
      final l = jsonDecode(row['body'] as String) as _Json;
      limits[l['scope'] as String] = l;
    }
    final tickets = _tickets;
    final pricing = _pricing();
    final history = _records('budgetClose');
    final last = history.isEmpty ? null : BudgetMonth._(history.values.last);
    final bound = {
      for (final row in _db.select("SELECT id FROM entry WHERE kind='bound'"))
        row['id'] as String,
    };
    return _BudgetBook(
      month,
      pricing,
      tickets,
      limits,
      last,
      bound,
      _records('consumed').keys.toSet(),
      {
        for (final r in _records('budgetRevoked').values)
          ...(r['intents'] as List).cast<String>(),
      },
      _checkStatements(pricing, tickets, bound),
      _records('statementBreach').keys.toSet(),
    );
  }

  // Before any write that could heal an excess, preserve the revocations it
  // caused. A crash between the fact and this barrier is safe: every admission
  // and correction goes through the same barrier again after reopening.
  DateTime _observeBudget({bool posting = false}) {
    final previous = _state['clock'] as int?;
    DateTime now;
    try {
      now = _checkedNow();
    } on StateError {
      if (!posting) rethrow;
      // Keep receiving evidence, but never invent a period for an unplaceable
      // correction. Reconciliation is required before new commitments.
      if (_state['uncertain'] != true) _publish({'uncertain': true});
      return _utc(previous ?? 0);
    }
    var cursor = previous == null ? now : _utc(previous);
    // A close can survive a lost registry clock acknowledgement. A closed
    // month is never writable, even with a stale (lower) clock watermark.
    final history = _records('budgetClose');
    if (history.isNotEmpty) {
      final last = history.keys.last;
      _require(last.compareTo(_month(now)) < 0, 'Period already closed');
      final start = DateTime.parse('$last-01T00:00:00Z');
      cursor = DateTime.utc(start.year, start.month + 1);
    }
    var book = _book(_month(cursor));
    // A later overlap or an incomplete replacement cannot erase a proven
    // domain breach. Clearing this fence requires separate review.
    for (final check in book.statements.entries) {
      final s = check.value;
      if (s.breach && book.frozenDomains.add(s.domain)) {
        _append(
          'statementBreach',
          s.domain,
          jsonEncode({
            'record': check.key,
            'version': s.version,
            'head': _state['checkpoint'],
          }),
        );
      }
    }
    final revoked = [
      for (final t in book.active)
        if (!book.bound.contains(t['intent']) &&
            !book.revoked.contains(t['intent']) &&
            (book.unsafe(t) ||
                (!posting &&
                    !book.position(t)._hasFacts &&
                    !book.position(t)._unsent &&
                    (!_authority.authorizesBudget(
                          book.approvalHashes[t['intent']]!,
                          t['owner'] as String,
                        ) ||
                        !_authority.verifiesPricing(t['quoteId'] as String))) ||
                t['month'] != _month(now) ||
                (t['expires'] as int) <= now.microsecondsSinceEpoch))
          t['intent'],
    ];
    if (revoked.isNotEmpty) {
      _append(
        'budgetRevoked',
        _digest(revoked),
        jsonEncode({'intents': revoked, 'head': _state['checkpoint']}),
      );
    }
    while (_month(cursor) != _month(now)) {
      final month = _month(cursor);
      if (!_records('budgetClose').containsKey(month)) {
        final evidence = <String, List<String>>{};
        for (final f in _records('pricingFact').values) {
          (evidence[f['quote'] as String] ??= []).add(
            '${f['kind']}:${f['version']}:${_digest(f)}',
          );
        }
        _append(
          'budgetClose',
          month,
          jsonEncode({
            ...book.close(evidence),
            'head': _state['checkpoint'],
            'currency': _authority.budgetCurrency,
          }),
        );
      }
      cursor = DateTime.utc(cursor.year, cursor.month + 1);
      book = _book(_month(cursor));
    }
    if (previous != now.microsecondsSinceEpoch) {
      _publish({'clock': now.microsecondsSinceEpoch});
    }
    return now;
  }

  void _checkTime(String month, int? deadline) {
    final now = _checkedNow();
    _require(
      _month(now) == month &&
          (deadline == null || now.microsecondsSinceEpoch < deadline),
      'Budget period or deadline changed',
    );
    if (now.microsecondsSinceEpoch != _state['clock']) {
      _publish({'clock': now.microsecondsSinceEpoch});
    }
  }

  BudgetMonth? closedBudget(String month) => _exclusive(() {
    _observeBudget();
    final data = _records('budgetClose')[month];
    return data == null ? null : BudgetMonth._(data);
  });
  _Json _header(String command, String owner, String month) {
    _names([command, owner]);
    return {
      'identity': _billingIdentity,
      'head': _state['checkpoint'],
      'command': command,
      'owner': owner,
      'currency': _authority.budgetCurrency,
      'month': month,
    };
  }

  void _approve(BudgetApproval a) {
    final d = a._data;
    _require(
      d['identity'] == _billingIdentity &&
          d['head'] == _state['checkpoint'] &&
          d['currency'] == _authority.budgetCurrency &&
          _authority.authorizesBudget(a.digest, a.owner),
      'Stale or unverified budget approval',
    );
  }

  // A desktop approval may be issued before its UTC month starts. Lifetime
  // scopes are never reset, including after a batch renewal.
  BudgetApproval proposeLimit({
    required String command,
    required String owner,
    required String reason,
    required BigInt limit,
    String? project,
    String? batch,
    DateTime? period,
    String? regenerationOf,
    Set<String> steps = const {},
    int? attempts,
    DateTime? expires,
  }) => _exclusive(() {
    final now = _observeBudget();
    final month = _month(now);
    _names([reason, ?project, ?batch, ...steps]);
    _require(
      !limit.isNegative &&
          (project == null ||
              (projects.containsKey(project) && period == null)) &&
          (period == null ||
              (period.isUtc &&
                  period == DateTime.utc(period.year, period.month) &&
                  period.year <= 9999 &&
                  _month(period).compareTo(month) >= 0)),
      'Invalid budget scope',
    );
    final target = period == null ? month : _month(period);
    final scope = _scope(project, batch, target);
    final book = _book(month);
    final old = book.limits[scope];
    if (batch != null) {
      _require(
        project != null &&
            steps.isNotEmpty &&
            attempts != null &&
            attempts > 0 &&
            expires != null &&
            expires.isUtc &&
            expires.isAfter(now),
        'Incomplete batch',
      );
      final used = book.inBatch(project!, batch).where(book.countsAttempt);
      _require(
        old == null ||
            ((old['steps'] as List).toSet().containsAll(steps) &&
                attempts! <= (old['attempts'] as int) &&
                ((expires!.microsecondsSinceEpoch == old['expires'] &&
                        attempts == old['attempts'] &&
                        steps.containsAll(
                          (old['steps'] as List).cast<String>(),
                        )) ||
                    used.every((t) => !steps.contains(t['step'])))),
        'Renewal expands or repeats batch',
      );
    } else {
      _require(
        steps.isEmpty && attempts == null && expires == null,
        'Unexpected batch terms',
      );
    }
    return BudgetApproval._({
      ..._header(command, owner, month),
      'kind': 'limit',
      if (regenerationOf != null)
        'regeneration': _regenerationTerms(
          regenerationOf,
          project,
          batch,
          steps,
          attempts,
          book,
        ),
      'scope': scope,
      'project': project,
      'batch': batch,
      'period': project == null ? target : null,
      'reason': reason,
      'previous': book.limit(scope).toString(),
      'limit': limit.toString(),
      'steps': steps.toList()..sort(),
      'attempts': attempts,
      'expires': expires?.microsecondsSinceEpoch,
    });
  });
  void applyLimit(BudgetApproval approval) => _exclusive(() {
    final d = approval._data;
    _require(d['kind'] == 'limit', 'Wrong approval type');
    final key = d['command'] as String;
    final prior = _records('budgetLimit')[key];
    if (prior != null) {
      _require(_digest(prior) == approval.digest, 'Changed limit command');
      return;
    }
    _observeBudget();
    _append(
      'budgetLimit',
      key,
      approval.reviewText,
      validate: () {
        _approve(approval);
        _checkTime(d['month'] as String, d['expires'] as int?);
      },
    );
  });
  BudgetPreview previewBudget(
    TeamQuote quote, {
    required String command,
    required String intent,
    required String batch,
    required String step,
    required String workspace,
    required String permit,
    required String bindingDigest,
    required String owner,
    required BigInt cap,
    required DateTime expires,
    DispatchGrant? dispatch,
  }) => _exclusive(() {
    _require(_dispatchEnabled == (dispatch != null), 'Wrong dispatch profile');
    final now = _observeBudget();
    _names([intent, batch, step, workspace, permit, bindingDigest]);
    _require(
      quote._data['identity'] == _billingIdentity &&
          quote._data['basis']['currency'] == _authority.budgetCurrency &&
          !cap.isNegative &&
          expires.isUtc,
      'Invalid budget request',
    );
    final month = _month(now);
    final book = _book(month);
    final data = {
      ..._header(command, owner, month),
      'kind': 'ticket',
      if (_messagesEnabled) ..._messageTerms(quote, step, batch, book),
      if (dispatch != null) 'dispatch': dispatch._binding(this, quote),
      'intent': intent,
      'batch': batch,
      'step': step,
      'workspace': workspace,
      'permit': permit,
      'binding': bindingDigest,
      'cap': cap.toString(),
      'expires': expires.microsecondsSinceEpoch,
      'project': quote.project,
      'quoteId': quote.quoteId,
      'quote': quote._data,
      'grants': [
        for (final key in book.keys(quote.project, batch))
          _digest(book.limits[key] ?? {}),
      ],
    };
    return _preview(BudgetApproval._(data), book, now);
  });
  BudgetPreview _preview(
    BudgetApproval a,
    _BudgetBook book,
    DateTime now, {
    bool preparing = false,
    bool adjudicating = false,
  }) {
    final d = a._data;
    final quote = TeamQuote._(d['quote'] as _Json);
    final terms = quote._data['basis'] as _Json;
    final batch = d['batch'] as String;
    final keys = book.keys(quote.project, batch);
    final limits = keys.map((k) => book.limits[k]).toList();
    final b = limits.last;
    final used = book.inBatch(quote.project, batch).where(book.countsAttempt);
    final add = preparing ? BigInt.zero : quote.u0;
    // A correction may arrive after its preparation marker has been retired.
    // Even a posted decrease is not spendable until every project confirms.
    final paused =
        book.pricing.paused || (_dispatchEnabled && _outbox().isNotEmpty);
    final levels = [
      for (final key in keys)
        BudgetBalance._(
          book.limit(key),
          book.totals[key] ?? BigInt.zero,
          add,
          paused,
        ),
    ];
    final single = BudgetBalance._(
      _money(d['cap']),
      preparing ? book.position(d).held : BigInt.zero,
      add,
      paused,
    );
    final eligible =
        (adjudicating || _state['pending'] == null) &&
        (!_dispatchEnabled ||
            _allowsDispatch(d, book, now, preparing: preparing)) &&
        d['archived'] != true &&
        book.month == d['month'] &&
        quote._currentAt(now.microsecondsSinceEpoch) &&
        !book.revoked.contains(d['intent']) &&
        (adjudicating || !book.bound.contains(d['intent'])) &&
        book.pricing._allows(terms) &&
        !book.blocked(terms['domain'] as String) &&
        (d['expires'] as int) > now.microsecondsSinceEpoch &&
        (d['expires'] as int) <= (quote._data['until'] as int) &&
        b != null &&
        (b['steps'] as List).contains(d['step']) &&
        (d['expires'] as int) <= (b['expires'] as int) &&
        used.length + (preparing ? 0 : 1) <= (b['attempts'] as int) &&
        (preparing ||
            (!used.any((t) => t['step'] == d['step']) &&
                !book.tickets.containsKey(d['intent']) &&
                !book.permits.contains(d['permit']) &&
                !book.attempts.contains(quote.attempt))) &&
        limits.indexed.every(
          (e) =>
              e.$2 != null &&
              e.$2!['identity'] == _billingIdentity &&
              _digest(e.$2!) == d['grants'][e.$1] &&
              _authority.authorizesBudget(
                _digest(e.$2!),
                e.$2!['owner'] as String,
              ),
        );
    return BudgetPreview._(
      a,
      levels[0],
      levels[1],
      levels[2],
      single,
      book.carry,
      book.supplement,
      used.length,
      eligible &&
          (!preparing ||
              (!book.position(d)._hasFacts && !book.position(d)._unsent)),
    );
  }

  /// Balance of an existing commitment, including a late debit above its cap.
  BudgetPreview budgetPosition(String intent) => _exclusive(() {
    final now = _observeBudget();
    final book = _book(_month(now));
    final t = book.tickets[intent];
    _require(t != null, 'Unknown ticket');
    return _preview(BudgetApproval._(t!), book, now, preparing: true);
  });

  /// The only lock path on a budgeted ledger. Quote and ticket are one row,
  /// so stage/commit/recover and exact retry cannot leave half a reservation.
  String reserveBudget(BudgetPreview preview) => _exclusive(() {
    final a = preview.approval;
    final d = a._data;
    final intent = d['intent'] as String;
    _require(d['identity'] == _billingIdentity, 'Foreign reservation');
    final previous = _book(d['month'] as String).commands[d['command']];
    if (previous != null) {
      _require(_digest(previous) == a.digest, 'Changed reservation');
      return intent;
    }
    _observeBudget();
    if (_dispatchEnabled) {
      _dispatchWrite(_db, DispatchStep.reserved, () {
        _approve(a);
        _require(
          _dispatch.currentGrant(a.digest, null),
          'Revoked dispatch grant',
        );
        _attest(d['quoteId'] as String);
        final now = _checkedNow();
        _require(
          _preview(a, _book(_month(now)), now).canReserve,
          'Dispatch denied',
        );
        _checkTime(d['month'] as String, d['expires'] as int);
        _desktopEvent('budgetTicket', intent, d);
      });
      return intent;
    }
    _append(
      'budgetTicket',
      intent,
      a.reviewText,
      project: d['project'] as String,
      validate: () {
        _approve(a);
        _attest(d['quoteId'] as String);
        final month = d['month'] as String;
        _require(
          _preview(a, _book(month), _checkedNow()).canReserve,
          'Budget denied',
        );
        _checkTime(month, d['expires'] as int);
      },
    );
    return intent;
  });
  void _checkTicket(
    String project,
    String intent,
    String binding,
    String? quoteId,
  ) {
    final month = _month(_checkedNow());
    final book = _book(month);
    final t = book.tickets[intent];
    _require(
      t != null &&
          t['project'] == project &&
          t['quoteId'] == quoteId &&
          t['binding'] == binding &&
          !book.position(t)._unsent &&
          _authority.authorizesBudget(_digest(t), t['owner'] as String) &&
          _preview(
            BudgetApproval._(t),
            book,
            _checkedNow(),
            preparing: true,
          ).canReserve,
      'Invalid budget ticket',
    );
    _checkTime(month, t!['expires'] as int);
  }

  String unsentDigest(String intent, String evidence) =>
      _exclusive(() => _unsentDigest(intent, evidence));
  String _unsentDigest(String intent, String evidence) {
    _names([intent, evidence]);
    final t = _records('budgetTicket')[intent];
    _require(t != null, 'Unknown intent');
    return _digest([_billingIdentity, 'confirmedUnsent', t, evidence]);
  }

  void confirmUnsent(String intent, String evidence) => _exclusive(() {
    _require(!_dispatchEnabled, 'Dispatch requires a fenced project proof');
    final digest = _unsentDigest(intent, evidence);
    final prior = _records('budgetUnsent')[intent];
    if (prior != null) {
      _require(prior['digest'] == digest, 'Conflicting compensation');
      return;
    }
    final book = _book(_month(_observeBudget()));
    final t = book.tickets[intent]!;
    _append(
      'budgetUnsent',
      intent,
      jsonEncode({
        'quote': t['quoteId'],
        'digest': digest,
        'evidence': evidence,
      }),
      project: t['project'] as String,
      validate: () {
        _require(
          !book.bound.contains(intent) &&
              !book.position(t)._hasFacts &&
              _authority.verifiesBudgetEvidence(digest),
          'Not proven unsent',
        );
      },
    );
  });
}

enum StatementStatus { unbilled, incomplete, matched, difference, corrected }

final class StatementCheck {
  StatementCheck._(
    this.domain,
    this.status,
    this.estimate,
    this.amount,
    this.breach,
    this.overlap,
    this.version,
  );
  final String domain;
  final StatementStatus status;
  final BigInt? estimate, amount;
  final bool breach, overlap;
  final int version;
}

final class ProviderStatement {
  ProviderStatement._(this._data);
  final _Json _data;
  String get reviewText => jsonEncode(_data);
  String get digest => _digest(_data);
  String get key => _digest([_data['domain'], _data['record']]);
}

extension LedgerStatements on OfflineLedger {
  ProviderStatement statement({
    required PricingBasis basis,
    required String record,
    required int version,
    required String source,
    required String workspace,
    required DateTime from,
    required DateTime until,
    required BigInt amount,
    required Set<String> dimensions,
    required bool exclusive,
    required bool complete,
    String? replaces,
  }) {
    _names([record, source, workspace, ...dimensions]);
    _require(
      from.isUtc &&
          until.isUtc &&
          from.isBefore(until) &&
          !amount.isNegative &&
          version > 0 &&
          basis._data['currency'] == _authority.budgetCurrency,
      'Invalid statement',
    );
    return ProviderStatement._({
      'identity': _billingIdentity,
      'domain': basis.domain,
      'account': basis._data['account'],
      'currency': basis._data['currency'],
      'workspace': workspace,
      'record': record,
      'source': source,
      'version': version,
      'from': from.microsecondsSinceEpoch,
      'until': until.microsecondsSinceEpoch,
      'amount': amount.toString(),
      'dimensions': dimensions.toList()..sort(),
      'exclusive': exclusive,
      'complete': complete,
      'replaces': replaces,
    });
  }

  void postStatement(ProviderStatement statement) => _exclusive(() {
    final data = statement._data;
    final version = data['version'] as int;
    final id = jsonEncode([statement.key, version]);
    final prior = _records('statement')[id];
    if (prior != null) {
      _require(_digest(prior) == statement.digest, 'Statement version fork');
      return;
    }
    _observeBudget(posting: true);
    _append(
      'statement',
      id,
      statement.reviewText,
      validate: () {
        final old = _latestStatements()[statement.key];
        _require(
          data['identity'] == _billingIdentity &&
              _authority.verifiesBudgetEvidence(statement.digest) &&
              (old == null
                  ? version == 1 && data['replaces'] == null
                  : version == (old['version'] as int) + 1 &&
                        data['workspace'] == old['workspace'] &&
                        data['replaces'] == _digest(old)),
          'Unverified or disconnected statement',
        );
      },
    );
  });
  Map<String, _Json> _latestStatements() {
    final result = <String, _Json>{};
    for (final row in _db.select(
      "SELECT body FROM entry WHERE kind='statement' ORDER BY seq",
    )) {
      final s = ProviderStatement._(jsonDecode(row['body'] as String) as _Json);
      result[s.key] = s._data;
    }
    return result;
  }

  StatementCheck checkStatement(ProviderStatement statement) => _exclusive(
    () =>
        _book(_month(_observeBudget())).statements[statement.key] ??
        StatementCheck._(
          statement._data['domain'] as String,
          StatementStatus.unbilled,
          null,
          null,
          false,
          false,
          0,
        ),
  );
  Map<String, StatementCheck> _checkStatements(
    PricingSnapshot pricing,
    Map<String, _Json> tickets,
    Set<String> bound,
  ) {
    final all = _latestStatements();
    if (all.isEmpty) return {};
    final usage = <String, _Json>{};
    for (final f in _records('pricingFact').values) {
      final id = f['quote'] as String;
      if (f['kind'] == 'usage' &&
          (f['version'] as int) > (usage[id]?['version'] as int? ?? 0)) {
        usage[id] = f;
      }
    }
    final now = _authority.trustedUtc?.microsecondsSinceEpoch;
    return all.map((key, s) {
      final start = s['from'] as int, end = s['until'] as int;
      final domain = s['domain'] as String;
      final overlap = all.values.any(
        (o) =>
            o != s &&
            o['domain'] == domain &&
            o['workspace'] == s['workspace'] &&
            (o['from'] as int) < end &&
            (o['until'] as int) > start,
      );
      var comparable =
          s['exclusive'] == true &&
          s['complete'] == true &&
          !overlap &&
          now != null &&
          end <= now &&
          (s['dimensions'] as List).length == 4 &&
          (s['dimensions'] as List).toSet().containsAll([
            'account',
            'workspace',
            'period',
            'currency',
          ]);
      var estimate = BigInt.zero, upper = BigInt.zero;
      var matchedScope = false;
      for (final t in tickets.values) {
        final p = pricing._positions[t['quoteId']]!;
        final q = p.quote._data;
        if (p._unsent ||
            q['basis']['domain'] != domain ||
            t['workspace'] != s['workspace']) {
          continue;
        }
        final at = usage[p.quote.quoteId]?['at'] as int?;
        if (at == null) {
          if ((p._hasFacts || bound.contains(t['intent'])) &&
              (q['until'] as int) > start &&
              (q['from'] as int) < end) {
            comparable = false;
          }
          continue;
        }
        if (at < start || at >= end) continue;
        if (!p.terminal || p.estimate == null || p.unbounded) {
          comparable = false;
          continue;
        }
        matchedScope = true;
        estimate += p.estimate!;
        upper += p.u1 ?? p.quote.u0;
      }
      comparable = comparable && matchedScope;
      final amount = _money(s['amount']);
      final version = s['version'] as int;
      final status = !comparable
          ? StatementStatus.incomplete
          : amount != estimate
          ? StatementStatus.difference
          : version > 1
          ? StatementStatus.corrected
          : StatementStatus.matched;
      return MapEntry(
        key,
        StatementCheck._(
          domain,
          status,
          comparable ? estimate : null,
          amount,
          comparable && amount > upper,
          overlap,
          version,
        ),
      );
    });
  }
}
