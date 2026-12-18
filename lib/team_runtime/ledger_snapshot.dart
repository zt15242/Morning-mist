part of 'ledger_identity.dart';

/// Protected historical records. Only the authority can supply these; there is
/// no import of a permit, current grant or client-supplied balance. Each record
/// creates a permanent, non-executable liability, charged once to all levels.
abstract interface class OfflineHistoryAuthority
    implements OfflineBudgetAuthority {
  Iterable<HistoricalCharge> history(String identity, String batch);
}

typedef HistoricalCharge = ({
  PricingBasis basis,
  String project,
  String attempt,
  String batch,
  String call,
  String receipt,
  String workspace,
  String tier,
  DateTime at,
  List<int> wire,
  TokenCounts limits,
  TokenCounts usage,
  List<BigInt> debits,
});

extension LedgerSnapshots on OfflineLedger {
  /// Restore archived liabilities in one desktop transaction. A registry stage
  /// fences incomplete mirrors until every pre-existing prefix is checked.
  void postHistory(String batch) => _exclusive(() {
    _names([batch]);
    final authority = _registry;
    _require(
      authority is OfflineHistoryAuthority &&
          !_dispatchEnabled &&
          _state['pending'] == null &&
          _tickets.isEmpty &&
          _records('budgetClose').isEmpty,
      'History requires an unused offline budget',
    );
    final now = _observeBudget(posting: true);
    final first = _next(_db, 'entry');
    _db.execute('BEGIN IMMEDIATE');
    final insert = _db.prepare(
      'INSERT INTO entry(kind,id,body,project) VALUES(?,?,?,?)',
    );
    try {
      _verify();
      for (final h in (authority as OfflineHistoryAuthority).history(
        _billingIdentity,
        batch,
      )) {
        _names([h.batch, h.workspace]);
        final terms = h.basis._data;
        _require(
          h.at.isUtc &&
              !h.at.isAfter(now) &&
              _month(h.at) == _month(now) &&
              terms['currency'] == _authority.budgetCurrency &&
              h.debits.isNotEmpty,
          'Invalid archive',
        );
        final q = _makeQuote(
          h.basis,
          h.project,
          h.attempt,
          'archive',
          1,
          h.wire,
          h.limits,
          0x7fffffffffffffff,
          _utc(terms['from'] as int),
          _utc(terms['until'] as int),
        );
        _attest(q.quoteId);
        final ticket = {
          ..._header('archive:${h.attempt}', 'archive', _month(h.at)),
          'kind': 'ticket',
          'archived': true,
          'intent': h.attempt,
          'project': h.project,
          'batch': h.batch,
          'step': h.attempt,
          'workspace': h.workspace,
          'permit': 'closed:${h.attempt}',
          'binding': q.wireDigest,
          'expires': h.at.microsecondsSinceEpoch,
          'cap': q.u0.toString(),
          'quoteId': q.quoteId,
          'quote': q._data,
          'grants': [],
        };
        _require(
          _authority.verifiesBudgetEvidence(
            _digest([batch, ticket, h.call, h.receipt]),
          ),
          'Unknown archive provenance',
        );
        insert.execute([
          'budgetTicket',
          h.attempt,
          jsonEncode(ticket),
          h.project,
        ]);
        void post(PricingFact f) {
          final digest = f.digest;
          _attest(digest);
          insert.execute(['pricingFact', digest, f.reviewText, h.project]);
        }

        post(
          usageFact(
            q,
            call: h.call,
            version: 1,
            evidence: h.receipt,
            model: terms['model'] as String,
            tier: h.tier,
            chargedAt: h.at,
            counts: h.usage,
            terminal: true,
          ),
        );
        for (final e in h.debits.indexed) {
          post(
            debitFact(
              q,
              call: h.call,
              version: e.$1 + 1,
              receipt: h.receipt,
              currency: _authority.budgetCurrency,
              micros: e.$2,
            ),
          );
        }
      }
      _require(_next(_db, 'entry') > first, 'Empty archive');
      _changed('budgetTicket');
      _installProjection();
      _checkVersions();
      _publish({'staged': _checkpoint(), 'archiving': first});
      _db.execute('COMMIT');
    } finally {
      insert.close();
      if (!_db.autocommit) {
        _db.execute('ROLLBACK');
        _resetVerification();
      }
    }
    _finishCheckpoint();
  });

  void _finishArchive() {
    final first = _state['archiving'] as int;
    for (final project in projects.keys) {
      final db = _projectDb(project);
      if (db.select('SELECT 1 FROM entry WHERE seq>=? LIMIT 1', [
        first,
      ]).isEmpty) {
        _verifyMirror(project, before: first);
        final query = _db.prepare(
          'SELECT * FROM entry WHERE project=? AND seq>=? ORDER BY seq',
        );
        final insert = db.prepare('INSERT INTO entry VALUES(?,?,?,?,?)');
        try {
          db.execute('BEGIN IMMEDIATE');
          final rows = query.selectCursor([project, first]);
          while (rows.moveNext()) {
            insert.execute(rows.current.values.toList());
          }
          db.execute('COMMIT');
        } finally {
          if (!db.autocommit) db.execute('ROLLBACK');
          query.close();
          insert.close();
        }
      }
      _verifyMirror(project);
    }
  }

  /// Batch of corrections of existing receipts. Never accepts estimates or new
  /// calls. The protected batch stage uses the same mirror recovery as history.
  void postCorrections(Iterable<PricingFact> corrections) => _exclusive(() {
    _require(
      _budgeted && !_dispatchEnabled && _state['pending'] == null,
      'Wrong accounting profile',
    );
    _observeBudget(posting: true);
    final first = _next(_db, 'entry');
    final prices = _pricing();
    _db.execute('BEGIN IMMEDIATE');
    try {
      _verify();
      for (final f in corrections) {
        final d = f._data;
        final p = prices._positions[d['quote']];
        _require(
          d['kind'] == 'debit' &&
              p != null &&
              p._call == d['call'] &&
              p._receipt == d['receipt'] &&
              p._debitVersion > 0,
          'Unmatched correction',
        );
        _attest(f.digest);
        _db.execute(
          "INSERT INTO entry(kind,id,body,project) VALUES('pricingFact',?,?,?) ON CONFLICT(kind,id) DO NOTHING",
          [f.digest, f.reviewText, p!.quote.project],
        );
      }
      if (first == _next(_db, 'entry')) return;
      _changed('pricingFact');
      _installProjection();
      _checkVersions();
      _publish({'staged': _checkpoint(), 'archiving': first});
      _db.execute('COMMIT');
    } finally {
      if (!_db.autocommit) {
        _db.execute('ROLLBACK');
        _resetVerification();
      }
    }
    _finishCheckpoint();
  });

  /// Only an uncomplicated contiguous debit stream is resumable. For any
  /// gap, conflict, new ownership, rule change or other event we fall back to
  /// the complete replay. A snapshot is never a source of authority.
  bool saveSnapshot() => _exclusive(() {
    _resetVerification();
    final tables = _verifyHistory(repair: false, useSnapshot: false);
    final prices = _pricing();
    if (_dispatchEnabled ||
        _state['pending'] != null ||
        prices.paused ||
        _records('dispute').isNotEmpty ||
        _records('pricingLoss').isNotEmpty ||
        prices._positions.values.any(
          (p) => p.frozen || p._mixedReceipts || p._unsent,
        )) {
      return false;
    }
    final data = jsonEncode({
      'identity': _billingIdentity,
      'rule': _rules,
      'seq': _next(_db, 'entry') - 1,
      'source': _source(),
      'checkpoint': _state['checkpoint'],
      'tables': tables,
      'pending': _state['pending'],
      'balances': _budgeted
          ? {
              for (final e in _book(_projectionMonth).totals.entries)
                e.key: e.value.toString(),
            }
          : null,
      'positions': {
        for (final e in prices._positions.entries)
          e.key: [
            ..._chargeState(e.value),
            e.value._events,
            e.value._lastEvent,
            e.value._debitVersion,
            e.value._receipt,
          ],
      },
    });
    _checkVersions();
    _db.execute('INSERT OR REPLACE INTO ledger_snapshot VALUES(1,?)', [data]);
    _checkVersions();
    _publish({'snapshot': _blockHash(utf8.encode(data))});
    return true;
  });

  void _loadSnapshot() {
    _snapshotTail = -1;
    if (_state['snapshot'] == null) return;
    _checkStop();
    final rows = _db.select(
      'SELECT CAST(body AS BLOB) AS bytes FROM ledger_snapshot',
    );
    if (rows.length != 1) return;
    final raw = rows.single['bytes'] as Uint8List;
    if (_blockHash(raw) != _state['snapshot']) return;
    _checkStop();
    final data = utf8.decoder.fuse(json.decoder).convert(raw) as _Json;
    if (data['identity'] != _billingIdentity ||
        data['rule'] != _rules ||
        _state['pending'] != null) {
      return;
    }
    final seq = data['seq'] as int;
    final n = _next(_db, 'entry') - 1 - seq;
    if (n < 0 || n > 10000) return;
    final tail = _db.select(
      'SELECT kind,id,body FROM entry WHERE seq>? ORDER BY seq',
      [seq],
    );
    if (tail.any((r) => r['kind'] != 'pricingFact')) return;
    final result = PricingSnapshot._();
    final states = data['positions'] as _Json;
    // Many positions share the same exact decimal amounts. Keep a bounded
    // per-restore pool; wide or uncommon amounts still use full BigInt parsing.
    final amounts = <String, BigInt>{};
    BigInt? value(dynamic s) {
      if (s == null) return null;
      final text = s as String;
      if (text.length > 20 || amounts.length >= 256) return _money(text);
      return amounts[text] ??= _money(text);
    }

    void restore(String id, TeamQuote q) {
      if (result._positions.length % 512 == 0) _checkStop();
      final s = states[id] as List;
      result._positions[id] = ChargePosition._(q)
        .._call = s[1] as String?
        .._terminal = s[2] as bool
        .._estimate = value(s[3])
        .._u1 = value(s[4])
        .._actual = value(s[5])
        .._proof = s[6] as String?
        .._higher = value(s[7])!
        .._events = s[13] as int
        .._lastEvent = s[14] as String?
        .._debitVersion = s[15] as int
        .._receipt = s[16] as String?;
    }

    for (final row in _tickets.values) {
      restore(row['quoteId'] as String, TeamQuote._(row['quote'] as _Json));
    }
    for (final row in _records('quote').values) {
      final q = TeamQuote._(row);
      restore(q.quoteId, q);
    }
    if (result._positions.length != states.length) return;
    for (final r in tail) {
      final d = jsonDecode(r['body'] as String) as _Json;
      final p = result._positions[d['quote']];
      if (p == null ||
          d['kind'] != 'debit' ||
          p._call != d['call'] ||
          p._receipt != d['receipt'] ||
          p._debitVersion + 1 != d['version']) {
        return;
      }
      final amount = _money(d['amount']);
      if (amount > p.quote.u0 || (p.u1 != null && amount > p.u1!)) return;
      p._actual = amount;
      p._debitVersion++;
      if (amount > p._higher) p._higher = amount;
      p._events++;
      p._lastEvent = r['id'] as String;
    }
    _verifiedBook = null;
    _verifiedPricing = result;
    _snapshotTail = n;
  }
}
