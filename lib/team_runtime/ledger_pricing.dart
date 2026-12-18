part of 'ledger_identity.dart';

/// A separate, offline trust boundary. The source must attest the entire lock
/// (including envelope limits and all reachable tiers), or the exact per-call
/// fact. A digest supplied by a caller alone is never evidence.
abstract interface class OfflinePricingAuthority {
  bool verifiesPricing(String digest);
}

const _formula = 'text.per-component-ceiling.micros.v1';
typedef TokenCounts = ({int input, int output, int cache});
typedef TextRates = ({String input, String output, String cache});

enum FailureFee { alternative, additive }

enum ChargeKind { unknown, estimate, actual }

enum PricingLoss { proof, convergenceRule, initialRule, domain, desktop }

void _names(Iterable<String> values) => _require(
  values.every((s) => s.isNotEmpty && s.trim() == s && s != '*'),
  'Incomplete pricing identity',
);

// Per-million rates times token counts are already in millionths of currency.
// Fixed fees are decimal currency amounts. Round only after multiplying all
// factors of a component, never after an intermediate division.
BigInt _ceilCost(int units, String rate, [String multiplier = '1']) {
  _require(units >= 0, 'Negative usage');
  var numerator = BigInt.from(units);
  var denominator = BigInt.one;
  for (final value in [rate, multiplier]) {
    _require(
      RegExp(r'^(0|[1-9][0-9]*)(\.[0-9]+)?$').hasMatch(value),
      'Invalid decimal',
    );
    final parts = value.split('.');
    numerator *= BigInt.parse(parts.join(), radix: 10);
    if (parts.length == 2) {
      denominator *= BigInt.from(10).pow(parts.last.length);
    }
  }
  return (numerator + denominator - BigInt.one) ~/ denominator;
}

List<int> _counts(TokenCounts n) => [n.input, n.output, n.cache];

/// Reviewed fixed-rate text only. Each tier lists the nominal multiplier first,
/// followed by every other possible multiplier for that classification. Fees
/// outside this model must be explicitly excluded by the reviewing source.
final class PricingBasis {
  PricingBasis({
    required String provider,
    required String account,
    required String contract,
    required String source,
    required String verifier,
    required String model,
    required String currency,
    required DateTime from,
    required DateTime until,
    required TextRates rates,
    required Map<String, List<String>> tiers,
    required String fixed,
    required String minimum,
    required String failure,
    required FailureFee failureFee,
    required Set<String> initialRules,
    required Set<String> convergenceRules,
  }) {
    _names([
      provider,
      account,
      contract,
      source,
      verifier,
      model,
      ...tiers.keys,
      ...initialRules,
      ...convergenceRules,
    ]);
    _require(
      RegExp(r'^[A-Z]{3}$').hasMatch(currency) &&
          from.isBefore(until) &&
          initialRules.isNotEmpty &&
          tiers.isNotEmpty &&
          tiers.values.every((m) => m.isNotEmpty),
      'Unsupported pricing basis',
    );
    _data = {
      'algorithm': _formula,
      'domain': _digest([provider, account, contract]),
      'provider': provider,
      'account': account,
      'contract': contract,
      'source': source,
      'verifier': verifier,
      'model': model,
      'currency': currency,
      'from': from.microsecondsSinceEpoch,
      'until': until.microsecondsSinceEpoch,
      'rates': [rates.input, rates.output, rates.cache],
      'tiers': {
        for (final key in tiers.keys.toList()..sort())
          key: List<String>.of(tiers[key]!),
      },
      'fixed': fixed,
      'minimum': minimum,
      'failure': failure,
      'failureFee': failureFee.name,
      'initial': initialRules.toList()..sort(),
      'convergence': convergenceRules.toList()..sort(),
    };
  }
  late final _Json _data;
  String get pricingBasisId => _digest(_data);
  String get domain => _data['domain'] as String;
}

// Persist the components for each reachable combination in the lock/proof.
_Json _calculate(_Json terms, List<int> quantities, {String? tier}) {
  _require(terms['algorithm'] == _formula, 'Unsupported pricing algorithm');
  final tiers = terms['tiers'] as Map;
  final fixed = _ceilCost(1000000, terms['fixed'] as String);
  final minimum = _ceilCost(1000000, terms['minimum'] as String);
  final failure = _ceilCost(1000000, terms['failure'] as String);
  var maximum = BigInt.zero;
  BigInt? nominal;
  final lines = <List<Object>>[];
  for (final level in tiers.keys) {
    if (tier != null && tier != level) continue;
    for (final factor in tiers[level] as List) {
      final parts = [
        for (var i = 0; i < 3; i++)
          _ceilCost(
            quantities[i],
            terms['rates'][i] as String,
            factor as String,
          ),
      ];
      final subtotal = parts.fold<BigInt>(fixed, (a, b) => a + b);
      final success = subtotal > minimum ? subtotal : minimum;
      nominal ??= success;
      var cost = success;
      if (terms['failureFee'] == FailureFee.additive.name) {
        cost += failure;
      } else if (tier == null && failure > cost) {
        cost = failure;
      }
      if (cost > maximum) maximum = cost;
      lines.add([
        level as String,
        factor as String,
        ...parts.map((v) => v.toString()),
        success.toString(),
        cost.toString(),
      ]);
    }
  }
  _require(nominal != null, 'No applicable rate');
  return {
    'lines': lines,
    'nominal': nominal.toString(),
    'upper': maximum.toString(),
  };
}

/// An unsigned preview. Locking verifies this exact digest against the host.
final class TeamQuote {
  TeamQuote._(this._data);
  final _Json _data;
  String get pricingBasisId => _data['basisId'] as String;
  late final String quoteId = _digest(_data);
  late final BigInt u0 = BigInt.parse(_data['calculation']['upper'] as String);
  bool _currentAt(int now) {
    return now >= (_data['from'] as int) && now < (_data['until'] as int);
  }

  String get wireDigest => _data['wire'] as String;
  String get attempt => _data['attempt'] as String;
  String get project => _data['project'] as String;
  String get reviewText => jsonEncode(_data);
}

/// Null counts mean incomplete classification, never zero. A trusted final
/// debit is separate from terminal usage and can arrive before the latter.
final class PricingFact {
  PricingFact._(this._data);
  final _Json _data;
  String get digest => _digest(_data);
  String get reviewText => jsonEncode(_data);
}

final class ChargePosition {
  ChargePosition._(this.quote);
  final TeamQuote quote;
  BigInt? _estimate, _u1, _actual;
  String? _proof, _call;
  bool _unsent = false,
      _terminal = false,
      _invalidInitial = false,
      _invalidProof = false,
      _conflict = false;
  BigInt _higher = BigInt.zero;
  BigInt? _reviewHold;
  int _events = 0;
  String? _lastEvent;
  int _usageVersion = 0, _debitVersion = 0;
  String? _receipt;
  bool _mixedReceipts = false;
  bool get _hasFacts => _call != null;
  bool get terminal => _terminal;
  BigInt? get estimate => _estimate;
  BigInt? get u1 => _u1;
  BigInt? get actual => _actual;
  String? get convergenceProofId => _proof;
  ChargeKind get kind => actual != null
      ? ChargeKind.actual
      : estimate != null
      ? ChargeKind.estimate
      : ChargeKind.unknown;
  bool get unbounded =>
      !_unsent &&
      (_conflict || (_invalidInitial && !(terminal && actual != null)));
  bool get frozen =>
      _invalidInitial || _invalidProof || _conflict || _reviewHold != null;
  BigInt get held {
    final base = _baseHeld;
    return _reviewHold != null && _reviewHold! > base ? _reviewHold! : base;
  }

  BigInt get _baseHeld {
    if (_unsent) return BigInt.zero;
    if (terminal && actual != null && !_conflict) return actual!;
    final bounded = _invalidInitial || _invalidProof || _conflict
        ? quote.u0
        : u1 ?? quote.u0;
    return _higher > bounded ? _higher : bounded;
  }
}

final class _FactVersions {
  // The common case is one contiguous prefix. Retain only out-of-order
  // numbers, and only keep the newest fact while a gap prevents applying it.
  int _through = 0, _highest = 0;
  Set<int>? _ahead;
  _Json? pending;
  bool get hasGap => _highest != _through;

  bool add(_Json fact) {
    final version = fact['version'] as int;
    if (version <= _through) return false;
    if (version == _through + 1) {
      _through = version;
      while (_ahead?.remove(_through + 1) == true) {
        _through++;
      }
      if (_through == _highest) _ahead = null;
    } else if (!(_ahead ??= <int>{}).add(version)) {
      return false;
    }
    if (version > _highest) {
      pending = fact;
      _highest = version;
    }
    return true;
  }
}

final class PricingSnapshot {
  PricingSnapshot._();
  final _positions = <String, ChargePosition>{};
  final _initial = <String>{},
      _convergence = <String>{},
      _domains = <String>{},
      _proofs = <String>{};
  bool _desktop = false, _reviewPaused = false;
  Map<String, ChargePosition> get positions => Map.unmodifiable(_positions);
  BigInt get held => _positions.values.fold(BigInt.zero, (a, b) => a + b.held);
  late final bool paused =
      _reviewPaused || _desktop || _positions.values.any((p) => p.unbounded);
  late final Set<Object?> _currencies = {
    for (final p in _positions.values) p.quote._data['basis']['currency'],
  };
  bool _affected(_Json terms, Set<String> rules, String key) =>
      rules.contains(terms['algorithm']) ||
      (terms[key] as List).any(rules.contains);
  bool _initialLost(_Json terms) =>
      _desktop ||
      _domains.contains(terms['domain']) ||
      _affected(terms, _initial, 'initial');
  bool _convergenceLost(_Json terms) =>
      _affected(terms, _convergence, 'convergence');
  bool allows(PricingBasis basis) => _allows(basis._data);
  bool _allows(_Json terms) =>
      !paused &&
      !_initialLost(terms) &&
      !_convergenceLost(terms) &&
      _currencies.every((currency) => currency == terms['currency']);

  // Resolve against immutable history, including superseded proofs. Never
  // silently treat an unrecognised reference as an empty impact set.
  bool _known(PricingLoss loss, String ref, Iterable<_Json> facts) {
    if (loss == PricingLoss.proof) return facts.any((f) => f['proof'] == ref);
    return _positions.values.any((p) {
      final terms = p.quote._data['basis'] as _Json;
      return switch (loss) {
        PricingLoss.initialRule =>
          (terms['initial'] as List).contains(ref) || terms['algorithm'] == ref,
        PricingLoss.convergenceRule =>
          (terms['convergence'] as List).contains(ref) ||
              terms['algorithm'] == ref,
        PricingLoss.domain => terms['domain'] == ref,
        _ => false,
      };
    });
  }

  void _invalidate(PricingLoss loss, String ref) {
    switch (loss) {
      case PricingLoss.proof:
        _proofs.add(ref);
      case PricingLoss.convergenceRule:
        _convergence.add(ref);
      case PricingLoss.initialRule:
        _initial.add(ref);
      case PricingLoss.domain:
        _domains.add(ref);
      case PricingLoss.desktop:
        _desktop = true;
    }
  }

  // Compare the versions that were current together. A superseded or withdrawn
  // proof cannot indict a later debit; an observed breach survives correction.
  void _replay(Iterable<Row> events, Set<String> excluded) {
    final streams = <(String, String), _FactVersions>{};
    final receipts = <(String, String), String>{};
    final calls = <String, String>{};
    for (final event in events) {
      final fact = jsonDecode(event['body'] as String) as _Json;
      if (event['kind'] == 'pricingLoss') {
        final loss = fact['unresolved'] == true
            ? PricingLoss.desktop
            : PricingLoss.values.byName(fact['loss'] as String);
        _invalidate(loss, fact['ref'] as String);
        continue;
      }
      final id = fact['quote'] as String;
      final pos = _positions[id]!;
      pos._events++;
      pos._lastEvent = event['id'] as String;
      final terms = pos.quote._data['basis'] as _Json;
      if (excluded.contains(event['id'])) {
        // An ownership review cannot retract a historical contract breach.
        if (_money(fact['amount']) > pos.quote.u0) {
          _initial.addAll((terms['initial'] as List).cast<String>());
        }
        continue;
      }
      final kind = fact['kind'] as String;
      final call = fact['call'] as String;
      pos._call ??= call;
      if (pos._call != call) pos._conflict = true;
      final owner = calls.putIfAbsent(call, () => id);
      if (owner != id) {
        pos._conflict = true;
        _positions[owner]!._conflict = true;
      }
      if (kind == 'debit') {
        final ref = (terms['domain'] as String, fact['receipt'] as String);
        final claimant = receipts.putIfAbsent(ref, () => id);
        if (claimant != id) {
          pos._conflict = true;
          _positions[claimant]!._conflict = true;
        }
      }
      // Even a disputed or out-of-order receipt can raise the known risk.
      final risk = fact['amount'] ?? fact['risk'];
      if (risk != null) {
        final amount = BigInt.parse(risk as String);
        if (amount > pos._higher) pos._higher = amount;
        if (fact['outside'] == true || amount > pos.quote.u0) {
          _initial.addAll((terms['initial'] as List).cast<String>());
        }
      }
      if (kind == 'debit') {
        pos._receipt ??= fact['receipt'] as String;
        if (pos._receipt != fact['receipt']) pos._mixedReceipts = true;
        pos._debitVersion = max(pos._debitVersion, fact['version'] as int);
      } else {
        pos._usageVersion = max(pos._usageVersion, fact['version'] as int);
      }
      final versions = streams.putIfAbsent((id, kind), _FactVersions.new);
      if (!versions.add(fact)) {
        pos._conflict = true;
        continue;
      }
      final usage = streams[(id, 'usage')];
      final debit = streams[(id, 'debit')];
      if (usage?.hasGap == true || debit?.hasGap == true) continue;
      final latest = usage?.pending;
      if (latest != null) {
        usage!.pending = null;
        final calc = latest['calculation'] as _Json?;
        pos._terminal = latest['terminal'] as bool;
        pos._estimate = calc == null
            ? null
            : BigInt.parse(calc['nominal'] as String);
        pos._proof = latest['proof'] as String?;
        pos._u1 = pos._proof == null
            ? null
            : BigInt.parse(calc!['upper'] as String);
      }
      final payment = debit?.pending;
      if (payment != null) {
        debit!.pending = null;
        pos._actual = _money(payment['amount']);
      }
      if (!pos._conflict &&
          pos.actual != null &&
          pos.u1 != null &&
          !_proofs.contains(pos._proof) &&
          pos.actual! > pos.u1!) {
        _convergence.addAll((terms['convergence'] as List).cast<String>());
      }
    }
    for (final stream in streams.entries) {
      if (stream.value.hasGap) {
        _positions[stream.key.$1]!._conflict = true;
      }
    }
    for (final p in _positions.values) {
      final terms = p.quote._data['basis'] as _Json;
      p._invalidInitial = _initialLost(terms);
      p._invalidProof =
          _convergenceLost(terms) || _proofs.contains(p.convergenceProofId);
      if (p.frozen) {
        p._u1 = null;
        p._proof = null;
      }
      if (p._conflict) {
        p._actual = null;
        p._estimate = null;
        p._terminal = false;
      }
    }
  }
}

extension LedgerPricing on OfflineLedger {
  PricingSnapshot get pricing => _exclusive(() {
    final p = _pricing();
    final result = PricingSnapshot._()
      .._positions.addAll(p._positions)
      .._initial.addAll(p._initial)
      .._convergence.addAll(p._convergence)
      .._domains.addAll(p._domains)
      .._proofs.addAll(p._proofs)
      .._desktop = p._desktop
      .._reviewPaused = p._reviewPaused;
    return result;
  });

  void _checkPricingForPreparation(String project, String? quoteId) {
    final book = _pricing();
    _require(!book.paused, 'Pricing unavailable');
    if (quoteId == null &&
        book._positions.isEmpty &&
        _registry is! OfflinePricingAuthority) {
      return;
    }
    final position = book._positions[quoteId];
    _require(
      position != null &&
          position.quote.project == project &&
          position.quote._data['identity'] == _billingIdentity &&
          !position.frozen &&
          !position._hasFacts,
      'Missing or unusable locked quote',
    );
    _attest(position!.quote.quoteId);
    _require(position.quote._currentAt(_pricingTime), 'Expired quote');
  }

  PricingSnapshot _pricing() => _verifiedPricing ??= _replayPricing();

  PricingSnapshot _replayPricing({String? alsoExclude}) {
    final result = PricingSnapshot._();
    for (final data in _records('quote').values) {
      final quote = TeamQuote._(data);
      result._positions[quote.quoteId] = ChargePosition._(quote);
    }
    for (final ticket in _tickets.values) {
      final quote = TeamQuote._(ticket['quote'] as _Json);
      result._positions[ticket['quoteId'] as String] = ChargePosition._(quote);
    }
    final cases = _records('dispute');
    final decisions = _records('review');
    final resolved = {for (final r in decisions.values) r['target'] as String};
    final excluded = <String>{
      for (final id in resolved)
        if (cases[id]?['freeze'] == 'fork') cases[id]!['target'] as String,
      ?alsoExclude,
    };
    for (final decision in decisions.values) {
      final retained = decision['retainedConvergence'] as List?;
      if (retained != null) result._convergence.addAll(retained.cast<String>());
    }
    if (alsoExclude != null) {
      result._convergence.addAll(_pricing()._convergence);
    }
    result._replay(_pricingEvents(), excluded);
    if (_registry is OfflinePricingAuthority) {
      for (final e in cases.entries) {
        if (resolved.contains(e.key)) continue;
        final p = result._positions[e.value['quote']]!;
        final held = _money(e.value['held']);
        if (held > (p._reviewHold ?? BigInt.zero) || p._reviewHold == null) {
          p._reviewHold = held;
        }
        result._reviewPaused = true;
      }
      final synced = _records('reviewSync');
      final processed = _records('receiptProcessed');
      final cleared = {
        for (final id in resolved)
          if (cases[id]?['freeze'] == 'invalid') cases[id]!['target'],
      };
      if (decisions.keys.any((id) => !synced.containsKey(id)) ||
          _records('receiptPending').keys
              .any((id) => !processed.containsKey(id)) ||
          _records('quarantine').keys.any((id) => !cleared.contains(id))) {
        result._reviewPaused = true;
      }
    }
    if (_budgeted) {
      for (final proof in _records('budgetUnsent').values) {
        final p = result._positions[proof['quote']]!;
        if (p._hasFacts) {
          p._conflict = true;
        } else {
          p._unsent = true;
        }
      }
    }
    return result;
  }

  Iterable<Row> _pricingEvents() sync* {
    final statement = _db.prepare(
      "SELECT kind,id,body FROM entry NOT INDEXED WHERE kind IN ('pricingFact','pricingLoss') ORDER BY seq",
    );
    try {
      final cursor = statement.selectCursor();
      var n = 0;
      while (cursor.moveNext()) {
        if (++n % 512 == 0) _checkStop();
        yield cursor.current;
      }
    } finally {
      statement.close();
    }
  }

  void _attest(String digest) {
    final source = _registry;
    _require(
      source is OfflinePricingAuthority &&
          (source as OfflinePricingAuthority).verifiesPricing(digest),
      'Unverified offline pricing evidence',
    );
  }

  TeamQuote previewQuote({
    required PricingBasis basis,
    required String project,
    required String attempt,
    required String route,
    required int executionRevision,
    required List<int> wire,
    required TokenCounts limits,
    required int contextLimit,
    required DateTime from,
    required DateTime until,
  }) => _exclusive(
    () => _makeQuote(
      basis,
      project,
      attempt,
      route,
      executionRevision,
      wire,
      limits,
      contextLimit,
      from,
      until,
    ),
  );

  TeamQuote _makeQuote(
    PricingBasis basis,
    String project,
    String attempt,
    String route,
    int executionRevision,
    List<int> wire,
    TokenCounts limits,
    int contextLimit,
    DateTime from,
    DateTime until,
  ) {
    _names([attempt, route]);
    final terms = basis._data;
    final quantities = _counts(limits);
    _require(
      projects.containsKey(project) &&
          executionRevision > 0 &&
          wire.isNotEmpty &&
          wire.every((b) => b >= 0 && b <= 255) &&
          limits.input > 0 &&
          limits.output > 0 &&
          limits.cache >= 0 &&
          quantities.fold(BigInt.zero, (n, v) => n + BigInt.from(v)) <=
              BigInt.from(contextLimit),
      'Invalid request envelope',
    );
    _require(
      from.isBefore(until) &&
          from.microsecondsSinceEpoch >= (terms['from'] as int) &&
          until.microsecondsSinceEpoch <= (terms['until'] as int),
      'Quote crosses contract window',
    );
    final quote = TeamQuote._({
      'identity': _billingIdentity,
      'project': project,
      'attempt': attempt,
      'route': route,
      'revision': executionRevision,
      'wire': sha256.convert(wire).toString(),
      'limits': quantities,
      'context': contextLimit,
      'from': from.microsecondsSinceEpoch,
      'until': until.microsecondsSinceEpoch,
      'basisId': basis.pricingBasisId,
      'basis': terms,
      'calculation': _calculate(terms, quantities),
    });
    _require(quote.u0 > BigInt.zero, 'No positive upper bound');
    return quote;
  }

  void lockQuote(TeamQuote quote) => _exclusive(() {
    _require(!_budgeted, 'Use reserveBudget for this ledger');
    final data = quote._data;
    _require(data['identity'] == _billingIdentity, 'Foreign quote');
    final prior = _records('quote')[quote.attempt];
    if (prior != null) {
      _require(_digest(prior) == quote.quoteId, 'Attempt already priced');
      return;
    }
    _append(
      'quote',
      quote.attempt,
      quote.reviewText,
      project: quote.project,
      validate: () {
        _attest(quote.quoteId);
        final book = _pricing();
        final terms = data['basis'] as _Json;
        _require(
          _state['pending'] == null &&
              book._allows(terms) &&
              quote._currentAt(_pricingTime),
          'Pricing unavailable',
        );
      },
    );
  });

  PricingFact usageFact(
    TeamQuote quote, {
    required String call,
    required int version,
    required String evidence,
    required String model,
    required String tier,
    required DateTime chargedAt,
    required TokenCounts? counts,
    required bool terminal,
  }) {
    _names([call, evidence, model, tier]);
    _require(version > 0, 'Invalid usage version');
    final q = quote._data;
    final terms = q['basis'] as _Json;
    final when = chargedAt.microsecondsSinceEpoch;
    final data = <String, dynamic>{
      'kind': 'usage',
      'quote': quote.quoteId,
      'call': call,
      'version': version,
      'evidence': evidence,
      'model': model,
      'tier': tier,
      'at': when,
      'terminal': terminal,
      'counts': counts == null ? null : _counts(counts),
    };
    final applicable =
        model == terms['model'] &&
        (terms['tiers'] as Map).containsKey(tier) &&
        when >= (q['from'] as int) &&
        when < (q['until'] as int);
    final cap = (q['limits'] as List).cast<int>();
    final usage = counts == null ? cap : _counts(counts);
    _require(usage.every((n) => n >= 0), 'Negative usage');
    if (!applicable || usage.indexed.any((e) => e.$2 > cap[e.$1])) {
      data['outside'] = true;
      data['risk'] = _calculate(terms, [
        for (var i = 0; i < 3; i++) max(usage[i], cap[i]),
      ])['upper'];
    } else if (terminal && counts != null) {
      final calc = _calculate(terms, usage, tier: tier);
      data['calculation'] = calc;
      final upper = BigInt.parse(calc['upper'] as String);
      _require(
        BigInt.parse(calc['nominal'] as String) <= upper && upper <= quote.u0,
        'Inconsistent pricing proof',
      );
      if ((terms['convergence'] as List).isNotEmpty && upper < quote.u0) {
        data['proof'] = _digest([_formula, terms['convergence'], data]);
      }
    }
    return PricingFact._(data);
  }

  PricingFact debitFact(
    TeamQuote quote, {
    required String call,
    required int version,
    required String receipt,
    required String currency,
    required BigInt micros,
  }) {
    _names([call, receipt]);
    _require(
      version > 0 &&
          currency == quote._data['basis']['currency'] &&
          micros >= BigInt.zero,
      'Invalid final debit',
    );
    return PricingFact._({
      'kind': 'debit',
      'quote': quote.quoteId,
      'call': call,
      'version': version,
      'receipt': receipt,
      'currency': currency,
      'amount': micros.toString(),
    });
  }

  void postPricing(PricingFact fact) => _exclusive(() {
    _require(!_dispatchEnabled, 'Use postDispatchEvidence');
    final data = fact._data;
    final pos = _pricing()._positions[data['quote']];
    _require(pos != null, 'Unknown locked quote');
    if (_db.select("SELECT 1 FROM entry WHERE kind='pricingFact' AND id=?", [
      fact.digest,
    ]).isNotEmpty) {
      return;
    }
    if (_budgeted) _observeBudget(posting: true);
    // Preserve conflicting attested facts for replay, including their full cost.
    _append(
      'pricingFact',
      fact.digest,
      fact.reviewText,
      project: pos!.quote.project,
      validate: () => _attest(fact.digest),
    );
  });

  String pricingLossDigest(String event, PricingLoss loss, String ref) =>
      _digest([_billingIdentity, event, loss.name, ref]);

  void invalidatePricing(String event, PricingLoss loss, String ref) =>
      _exclusive(() {
        _names([event, ref]);
        final prior = _records('pricingLoss')[event];
        if (prior != null) {
          _require(
            prior['loss'] == loss.name && prior['ref'] == ref,
            'Conflicting invalidation',
          );
          return;
        }
        if (_budgeted) _observeBudget(posting: true);
        final unresolved =
            loss != PricingLoss.desktop &&
            !_pricing()._known(loss, ref, _records('pricingFact').values);
        final body = jsonEncode({
          'loss': loss.name,
          'ref': ref,
          'unresolved': unresolved,
        });
        _append(
          'pricingLoss',
          event,
          body,
          validate: () => _attest(pricingLossDigest(event, loss, ref)),
        );
      });
}

/// The trusted envelope identifies a single source and target before the raw
/// record is parsed. SQLite's json_each preserves duplicate keys and types;
/// extracting a numeric value as a Dart double would lose wide integers.
extension LedgerReceipts on OfflineLedger {
  String receiptDigest(
    TeamQuote quote,
    String call,
    String source,
    int version,
    String raw,
  ) => _digest([
    'receipt.v1',
    _billingIdentity,
    quote.quoteId,
    call,
    source,
    version,
    raw,
  ]);

  int get quarantinedReceipts =>
      _exclusive(() => _records('quarantine').length);

  bool receiveDebit(
    TeamQuote quote, {
    required String call,
    required String source,
    required int version,
    required String raw,
  }) => _exclusive(() {
    _names([call, source]);
    _require(
      !_dispatchEnabled &&
          _registry is OfflinePricingAuthority &&
          _pricing()._positions.containsKey(quote.quoteId) &&
          version > 0 &&
          raw.length <= 16384,
      'Invalid receipt envelope',
    );
    final id = receiptDigest(quote, call, source, version, raw);
    final prior = _records('receiptProcessed')[id];
    if (prior != null) return prior['valid'] == true;
    if (!_records('receiptPending').containsKey(id)) {
      _append(
        'receiptPending',
        id,
        jsonEncode({
          'quote': quote.quoteId,
          'call': call,
          'source': source,
          'version': version,
          'raw': raw,
        }),
        project: quote.project,
      );
    }
    _attest(id);
    final amount = _receiptAmount(
      raw,
      quote._data['basis']['currency'] as String,
    );
    if (amount == null) {
      if (!_records('quarantine').containsKey(id)) {
        _append(
          'quarantine',
          id,
          jsonEncode({
            'quote': quote.quoteId,
            'call': call,
            'source': source,
            'version': version,
          }),
          project: quote.project,
        );
      }
    } else {
      final fact = debitFact(
        quote,
        call: call,
        version: version,
        receipt: source,
        currency: quote._data['basis']['currency'] as String,
        micros: amount,
      );
      if (_db.select("SELECT 1 FROM entry WHERE kind='pricingFact' AND id=?", [
        fact.digest,
      ]).isEmpty) {
        if (_budgeted) _observeBudget(posting: true);
        _append(
          'pricingFact',
          fact.digest,
          fact.reviewText,
          project: quote.project,
          validate: () => _attest(id),
        );
      }
    }
    _append(
      'receiptProcessed',
      id,
      jsonEncode({'valid': amount != null, 'quote': quote.quoteId}),
      project: quote.project,
    );
    return amount != null;
  });

  BigInt? _receiptAmount(String raw, String currency) {
    if (raw.contains('\x00') ||
        _db.select('SELECT json_valid(?)', [raw]).single.values.first != 1) {
      return null;
    }
    final rows = _db.select('SELECT key,type,value FROM json_each(?)', [raw]);
    if (rows.length != 2 ||
        !rows.any(
          (r) =>
              r['key'] == 'currency' &&
              r['type'] == 'text' &&
              r['value'] == currency,
        ) ||
        !rows.any((r) => r['key'] == 'micros' && r['type'] == 'integer')) {
      return null;
    }
    final value = _db
        .select("SELECT ? -> '\$.micros'", [raw])
        .single
        .values
        .first;
    if (value is! String || !RegExp(r'^(0|[1-9][0-9]*)$').hasMatch(value)) {
      return null;
    }
    return BigInt.parse(value, radix: 10);
  }
}
