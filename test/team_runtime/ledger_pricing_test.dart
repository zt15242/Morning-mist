import 'dart:io';

import 'package:baocode/team_runtime/ledger_identity.dart';
import 'package:flutter_test/flutter_test.dart';

final class _Authority
    implements OfflineLedgerRegistry, OfflinePricingAuthority {
  String? registration;
  final checked = <String>{};
  @override
  String? read() => registration;
  @override
  void replace(String? expected, String next) {
    if (expected != registration) throw StateError('Changed registration');
    registration = next;
  }

  @override
  String fileIdentity(File file) => file.path;
  @override
  bool permitsMigration(String sourceRegistration, String destination) => false;
  @override
  bool confirmsSync(String preparation, String proof) => proof == 'confirmed';
  @override
  ReviewAuthority? approvalFor(String digest) => null;
  @override
  bool verifiesPricing(String digest) => checked.contains(digest);
}

void main() {
  late Directory root;
  late OfflineLedger host;
  late _Authority authority;
  final now = DateTime.now().toUtc();
  final start = now.subtract(const Duration(hours: 1));
  final end = now.add(const Duration(hours: 1));
  setUp(() {
    root = Directory.systemTemp.createTempSync('team-pricing-');
    authority = _Authority();
    host = OfflineLedger.create(root, authority, {'a', 'b', 'c'});
  });
  tearDown(() {
    host.close();
    root.deleteSync(recursive: true);
  });
  void reopen() {
    host.close();
    host = OfflineLedger.open(root, authority);
  }

  PricingBasis terms({
    String contract = 'main',
    String currency = 'USD',
    String initial = 'cap@1',
    String rule = 'proof@1',
    bool vector = false,
    bool additive = false,
    String? rate,
    Map<String, List<String>>? tiers,
  }) => PricingBasis(
    provider: 'fixture',
    account: 'offline',
    contract: contract,
    source: 'contract@1',
    verifier: 'reviewer',
    model: 'exact-1',
    currency: currency,
    from: start,
    until: end,
    rates: vector
        ? (input: '1.5', output: '3.25', cache: '0.25')
        : (input: rate ?? '2', output: '0', cache: '0'),
    tiers:
        tiers ??
        (vector
            ? {
                'normal': ['1'],
                'plus': ['2'],
              }
            : {
                'normal': ['1'],
              }),
    fixed: vector ? '0.000002' : '0',
    minimum: vector ? '0.000005' : '0',
    failure: vector ? '0.000007' : '0',
    failureFee: additive ? FailureFee.additive : FailureFee.alternative,
    initialRules: {initial},
    convergenceRules: rule.isEmpty ? {} : {rule},
  );
  TeamQuote preview(
    String id,
    PricingBasis basis, {
    String project = 'a',
    List<int>? wire,
    DateTime? first,
    DateTime? last,
    int context = 16,
  }) => host.previewQuote(
    basis: basis,
    project: project,
    attempt: id,
    route: 'fixture.direct',
    executionRevision: 1,
    wire: wire ?? id.codeUnits,
    limits: (input: 10, output: 4, cache: 2),
    contextLimit: context,
    from: first ?? start,
    until: last ?? end,
  );
  TeamQuote lock(String id, PricingBasis basis, {String project = 'a'}) {
    final q = preview(id, basis, project: project);
    authority.checked.add(q.quoteId);
    host.lockQuote(q);
    return q;
  }

  PricingFact usage(
    TeamQuote q, {
    int version = 1,
    int input = 1,
    int output = 1,
    int cache = 1,
    String tier = 'normal',
    bool complete = true,
    bool terminal = true,
    String? call,
  }) => host.usageFact(
    q,
    call: call ?? 'call-${q.attempt}',
    version: version,
    evidence: 'usage@$version',
    model: 'exact-1',
    tier: tier,
    chargedAt: now,
    counts: complete ? (input: input, output: output, cache: cache) : null,
    terminal: terminal,
  );
  PricingFact debit(TeamQuote q, int n, {int version = 1, String? receipt}) =>
      host.debitFact(
        q,
        call: 'call-${q.attempt}',
        version: version,
        receipt: receipt ?? 'receipt-${q.attempt}',
        currency: 'USD',
        micros: BigInt.from(n),
      );
  void post(PricingFact f) {
    authority.checked.add(f.digest);
    host.postPricing(f);
  }

  void lose(PricingLoss loss, String ref, {String event = 'event-1'}) {
    authority.checked.add(host.pricingLossDigest(event, loss, ref));
    host.invalidatePricing(event, loss, ref);
  }

  ChargePosition getPosition(TeamQuote q) => host.pricing.positions[q.quoteId]!;

  test(
    'per-component ceiling: 330 vectors and alternative vs additive failure',
    () {
      final basis = terms(vector: true);
      final q = lock('a', basis);
      expect(q.u0, BigInt.from(59));
      expect(
        preview('stack', terms(vector: true, additive: true)).u0,
        BigInt.from(66),
      );
      var count = 0;
      for (var i = 0; i <= 10; i++) {
        for (var o = 0; o <= 4; o++) {
          for (var c = 0; c <= 2; c++) {
            for (final t in [1, 2]) {
              final raw =
                  2 +
                  (6 * i * t + 3) ~/ 4 +
                  (13 * o * t + 3) ~/ 4 +
                  (c * t + 3) ~/ 4;
              final expected = raw < 5 ? 5 : raw;
              final fact = usage(
                q,
                input: i,
                output: o,
                cache: c,
                tier: t == 1 ? 'normal' : 'plus',
              );
              expect(fact.reviewText, contains('"upper":"$expected"'));
              expect(BigInt.from(expected) <= q.u0, isTrue);
              count++;
            }
          }
        }
      }
      expect(count, 330);
      post(usage(q, input: 3));
      expect(getPosition(q).held, BigInt.from(12));
      post(usage(q, input: 3, tier: 'plus', version: 2));
      expect(getPosition(q).held, BigInt.from(19));
      expect(getPosition(q).kind, ChargeKind.estimate);
    },
  );

  test(
    'decimal raw text, context, time windows, currency and unsigned quotes',
    () {
      for (final price in ['-1', '00.1', '1e2', 'NaN', '1.', '0']) {
        expect(() => preview('bad', terms(rate: price)), throwsStateError);
      }
      expect(() => preview('context', terms(), context: 15), throwsStateError);
      expect(
        () => preview(
          'bad',
          terms(),
          first: start.subtract(const Duration(microseconds: 1)),
        ),
        throwsStateError,
      );
      final expired = preview('old', terms(), last: now);
      authority.checked.add(expired.quoteId);
      expect(() => host.lockQuote(expired), throwsStateError);
      final q = preview('a', terms());
      expect(() => host.lockQuote(q), throwsStateError);
      final locked = lock('a', terms());
      expect(locked.quoteId, q.quoteId);
      host.lockQuote(q);
      expect(() => lock('b', terms(currency: 'CNY')), throwsStateError);
      expect(() => host.postPricing(usage(q)), throwsStateError);
      expect(getPosition(q).held, BigInt.from(20));
    },
  );

  test('basis shared; immutable exact bytes and per-attempt identity; no repricing', () {
    final basis = terms();
    final wire = [97];
    final q = preview('a', basis, wire: wire);
    wire[0] = 98;
    final changed = preview('a', basis, wire: wire);
    final other = preview('b', basis, wire: [97]);
    expect(q.pricingBasisId, other.pricingBasisId);
    expect(q.wireDigest, other.wireDigest);
    expect(q.quoteId, isNot(other.quoteId));
    expect(q.quoteId, isNot(changed.quoteId));
    authority.checked.addAll([q.quoteId, changed.quoteId]);
    host.lockQuote(q);
    expect(() => host.lockQuote(changed), throwsStateError);
    lock('b', terms(rate: '3'));
    reopen();
    post(usage(q));
    expect(getPosition(q).held, BigInt.from(2));
    expect(host.pricing.held, BigInt.from(32));
  });

  test(
    'unknown, estimate without U1, and different nominal and upper prices',
    () {
      final a = lock('a', terms(rule: ''));
      post(usage(a, complete: false));
      expect(getPosition(a).kind, ChargeKind.unknown);
      post(usage(a, version: 2, terminal: false));
      expect(getPosition(a).held, a.u0);
      post(usage(a, version: 3));
      expect(getPosition(a).estimate, BigInt.two);
      expect(getPosition(a).convergenceProofId, isNull);
      expect(getPosition(a).held, a.u0);
      final b = lock(
        'b',
        terms(
          tiers: {
            'normal': ['1', '1.25'],
          },
        ),
      );
      post(usage(b));
      expect(getPosition(b).estimate, BigInt.two);
      expect(getPosition(b).u1, BigInt.from(3));
      expect(getPosition(b).held, BigInt.from(3));
    },
  );

  test(
    'B1: 20 to 8 to 7, corrections and zero final charge are idempotent',
    () {
      final q = lock('a', terms());
      final first = usage(q, input: 4);
      post(first);
      expect(host.pricing.held, BigInt.from(8));
      final paid = debit(q, 7);
      post(paid);
      expect(host.pricing.held, BigInt.from(7));
      post(debit(q, 0, version: 2));
      reopen();
      post(paid);
      post(first);
      expect(getPosition(q).kind, ChargeKind.actual);
      expect(host.pricing.held, BigInt.zero);
    },
  );

  test(
    'D2: independent wires and projects, shared rule breach 6 to 49 persists',
    () {
      final a = lock('a', terms());
      final b = lock('b', terms(), project: 'b');
      final c = lock('c', terms(contract: 'different'), project: 'c');
      for (final q in [a, b, c]) {
        post(usage(q));
      }
      expect(host.pricing.held, BigInt.from(6));
      final paid = debit(a, 9);
      post(paid);
      reopen();
      post(paid);
      expect(host.pricing.held, BigInt.from(49));
      expect(getPosition(a).actual, BigInt.from(9));
      expect(getPosition(b).u1, isNull);
      expect(getPosition(c).held, c.u0);
      expect(() => lock('repeat', terms()), throwsStateError);
      lock('different', terms(rule: 'other'));
      post(debit(a, 1, version: 2));
      expect(getPosition(b).held, b.u0);
    },
  );

  test(
    'D2: isolated proof, shared convergence and U0 loss have different scopes',
    () {
      final a = lock('a', terms());
      final b = lock('b', terms());
      final c = lock('c', terms(rule: 'other', initial: 'independent'));
      for (final q in [a, b, c]) {
        post(usage(q));
      }
      final proof = getPosition(a).convergenceProofId!;
      lose(PricingLoss.proof, proof);
      lose(PricingLoss.proof, proof);
      expect(host.pricing.held, BigInt.from(24));
      lose(PricingLoss.convergenceRule, 'proof@1', event: 'loss2');
      expect(host.pricing.held, BigInt.from(42));
      expect(getPosition(c).frozen, isFalse);
      expect(
        () => lose(PricingLoss.domain, terms().domain, event: 'loss2'),
        throwsStateError,
      );
      post(debit(b, 2));
      lose(PricingLoss.initialRule, 'cap@1', event: 'loss3');
      reopen();
      expect(host.pricing.paused, isTrue);
      expect(getPosition(b).held, BigInt.two);
      expect(
        () => lock('d', terms(rule: 'other', initial: 'independent')),
        throwsStateError,
      );
      post(debit(a, 2));
      expect(host.pricing.paused, isFalse);
      expect(host.pricing.held, BigInt.from(6));
    },
  );

  test('P1: 20 + 30 unknown risk blocks unrelated 40 even on restart', () {
    final a = lock('a', terms());
    final b = lock(
      'b',
      terms(rate: '3', initial: 'b'),
      project: 'b',
    );
    lose(PricingLoss.initialRule, 'cap@1');
    reopen();
    expect(host.pricing.held, BigInt.from(50));
    expect(
      () => lock(
        'c',
        terms(rate: '4', initial: 'c'),
        project: 'c',
      ),
      throwsStateError,
    );
    expect(() => host.markPreparing('a', 'i', 'unrelated'), throwsStateError);
    String prepareB() =>
        host.markPreparing('b', 'i', 'binding', quoteId: b.quoteId);
    expect(prepareB, throwsStateError);
    expect(host.possiblySent, isNull);
    post(debit(a, 0));
    expect(prepareB, throwsStateError);
    post(usage(a, complete: false));
    expect(host.pricing.held, BigInt.from(30));
    lock(
      'c',
      terms(rate: '4', initial: 'c'),
      project: 'c',
    );
    expect(prepareB(), contains(b.quoteId));
  });

  test(
    'preparation rejects swapped, revoked, frozen and already used quotes',
    () {
      final a = lock('a', terms());
      final b = lock('b', terms(rule: 'other'), project: 'b');
      final c = lock('c', terms(rule: 'other'), project: 'c');
      String prepare(String project, TeamQuote q) =>
          host.markPreparing(project, 'intent', 'binding', quoteId: q.quoteId);
      expect(() => prepare('b', a), throwsStateError);
      expect(
        () => host.markPreparing('a', 'intent', 'binding'),
        throwsStateError,
      );
      authority.checked.remove(a.quoteId);
      expect(() => prepare('a', a), throwsStateError);
      authority.checked.add(a.quoteId);
      lose(PricingLoss.convergenceRule, 'proof@1');
      expect(() => prepare('a', a), throwsStateError);
      post(usage(b, terminal: false));
      expect(() => prepare('b', b), throwsStateError);
      final marker = prepare('c', c);
      expect(() => lock('pending', terms(rule: 'other')), throwsStateError);
      reopen();
      expect(host.possiblySent, marker);
      host.confirmSync(marker, 'confirmed');
      expect(
        () => host.markPreparing('c', 'another', 'new', quoteId: c.quoteId),
        throwsStateError,
      );
    },
  );

  test('B1: five proofs hold 10 then 30; five estimates alone hold 100', () {
    for (var i = 0; i < 5; i++) {
      post(usage(lock('proved-$i', terms())));
    }
    expect(host.pricing.held, BigInt.from(10));
    lock('sixth', terms());
    expect(host.pricing.held, BigInt.from(30));
    for (var i = 0; i < 5; i++) {
      post(usage(lock('only-$i', terms(rule: ''), project: 'b')));
    }
    final estimates = host.pricing.positions.values.where(
      (p) => p.quote.project == 'b',
    );
    expect(
      estimates.fold(BigInt.zero, (total, p) => total + p.held),
      BigInt.from(100),
    );
  });

  test('a final debit alone is not terminal, including explicit zero', () {
    final a = lock('early', terms());
    final zero = debit(a, 0);
    post(zero);
    reopen();
    expect(getPosition(a).actual, BigInt.zero);
    expect(getPosition(a).terminal, isFalse);
    expect(getPosition(a).held, a.u0);
    post(usage(a, terminal: false));
    expect(getPosition(a).held, a.u0);
    post(usage(a, version: 2, complete: false));
    post(zero);
    expect(getPosition(a).terminal, isTrue);
    expect(getPosition(a).held, BigInt.zero);
  });

  test('domain loss and unknown evidence differ; no silent empty lookup', () {
    final a = lock('a', terms());
    final b = lock('b', terms(contract: 'other'));
    post(usage(a));
    post(usage(b));
    lose(PricingLoss.domain, terms().domain);
    expect(getPosition(b).held, BigInt.two);
    expect(host.pricing.paused, isTrue);
    post(debit(a, 1));
    expect(host.pricing.paused, isFalse);
    expect(host.pricing.allows(terms()), isFalse);
    expect(host.pricing.allows(terms(contract: 'other')), isTrue);
    lose(PricingLoss.proof, 'missing', event: 'missing');
    reopen();
    expect(getPosition(a).held, BigInt.one);
    expect(getPosition(b).held, b.u0);
    expect(host.pricing.paused, isTrue);
    post(debit(b, 1));
    expect(host.pricing.paused, isTrue);
  });

  test(
    'wide final debit survives restart and locks shared U0 after correction',
    () {
      final a = lock('a', terms());
      final b = lock('b', terms(rule: 'other'), project: 'b');
      post(usage(a));
      post(usage(b));
      final huge = BigInt.parse('27670116110564327528');
      final charge = host.debitFact(
        a,
        call: 'call-a',
        version: 1,
        receipt: 'receipt-a',
        currency: 'USD',
        micros: huge,
      );
      post(charge);
      reopen();
      post(charge);
      expect(getPosition(a).actual, huge);
      expect(host.pricing.held, huge + b.u0);
      expect(host.pricing.paused, isTrue);
      post(debit(a, 1, version: 2));
      expect(getPosition(b).unbounded, isTrue);
      post(debit(b, 1));
      expect(host.pricing.held, BigInt.two);
      expect(host.pricing.paused, isFalse);
      expect(() => lock('bad', terms(rule: 'other')), throwsStateError);
      lock('ok', terms(rule: 'other', initial: 'other'));
    },
  );

  test('contradictory call ownership preserves a late higher charge', () {
    final a = lock('a', terms());
    post(usage(a, call: 'conflicting-call'));
    post(debit(a, 31));
    reopen();
    expect(host.pricing.held, BigInt.from(31));
    expect(host.pricing.paused, isTrue);
    expect(getPosition(a).kind, ChargeKind.unknown);
  });

  test('out-of-envelope usage carries 62 and freezes initial cap', () {
    final q = lock('a', terms(vector: true));
    post(usage(q, input: 11, output: 4, cache: 2, tier: 'plus'));
    expect(host.pricing.held, BigInt.from(62));
    expect(host.pricing.paused, isTrue);
    expect(getPosition(q).kind, ChargeKind.unknown);
  });

  test('D7 gaps retain the newest of both streams and reject old forks', () {
    final q = lock('both', terms());
    post(usage(q, input: 6));
    post(debit(q, 8));
    post(usage(q, version: 4, input: 5));
    post(debit(q, 7, version: 3));
    post(usage(q, version: 3, input: 2));
    post(debit(q, 9, version: 2));
    reopen();
    expect(getPosition(q).frozen, isTrue);
    expect(host.pricing.paused, isTrue);
    post(usage(q, version: 2, input: 1));
    reopen();
    final p = getPosition(q);
    expect(p.frozen, isFalse);
    expect(p.u1, BigInt.from(10));
    expect(p.actual, BigInt.from(7));
    post(debit(q, 5, version: 2));
    reopen();
    expect(getPosition(q).frozen, isTrue);
    expect(getPosition(q).actual, isNull);
    expect(host.pricing.paused, isTrue);
  });

  test('late wide actual is not truncated; missing versions and forks cannot release', () {
    final q = lock('a', terms());
    post(debit(q, 1, version: 2));
    expect(host.pricing.paused, isTrue);
    expect(host.pricing.held, q.u0);
    post(debit(q, 3));
    expect(host.pricing.paused, isFalse);
    expect(host.pricing.held, q.u0);
    post(usage(q, complete: false));
    expect(host.pricing.held, BigInt.one);
    final huge = BigInt.parse('27670116110564327528');
    post(
      host.debitFact(
        q,
        call: 'call-a',
        version: 2,
        receipt: 'receipt-a',
        currency: 'USD',
        micros: huge,
      ),
    );
    reopen();
    expect(host.pricing.held, huge);
    expect(host.pricing.paused, isTrue);
  });

  test('withdrawn proof cannot turn a later charge into a shared breach', () {
    final a = lock('a', terms());
    final b = lock('b', terms(), project: 'b');
    post(usage(a));
    post(usage(b));
    lose(PricingLoss.proof, getPosition(a).convergenceProofId!);
    post(debit(a, 9));
    reopen();
    expect(getPosition(a).actual, BigInt.from(9));
    expect(getPosition(b).held, BigInt.two);
    expect(host.pricing.allows(terms()), isTrue);
  });

  test('superseding a proof before billing differs from retracting it after breach', () {
    final a = lock('a', terms());
    final b = lock('b', terms(), project: 'b');
    post(usage(a));
    post(usage(b));
    post(usage(a, version: 2, input: 5));
    final proof = getPosition(a).convergenceProofId!;
    post(debit(a, 9));
    expect(getPosition(b).held, BigInt.two);
    post(debit(a, 11, version: 2));
    lose(PricingLoss.proof, proof);
    post(debit(a, 1, version: 3));
    reopen();
    expect(getPosition(b).held, b.u0);
    expect(host.pricing.allows(terms()), isFalse);
  });

  test('same final receipt cannot release two calls', () {
    final a = lock('a', terms());
    final b = lock('b', terms());
    post(debit(a, 1, receipt: 'same'));
    post(debit(b, 1, receipt: 'same'));
    expect(host.pricing.paused, isTrue);
    expect(host.pricing.held, BigInt.from(40));
  });
  bool receive(TeamQuote q, String raw, {int version = 1}) {
    final call = 'call-${q.attempt}', source = 'receipt-${q.attempt}';
    authority.checked.add(host.receiptDigest(q, call, source, version, raw));
    return host.receiveDebit(
      q,
      call: call,
      source: source,
      version: version,
      raw: raw,
    );
  }

  for (final bad in [
    '8.0',
    'true',
    '1.0',
    'false',
    '"8"',
    '8,"micros":8',
    '8,"currency":"USD"',
  ]) {
    for (final reverse in [true, false]) {
      test('C3 mixed type or repeated field $bad invalid first=$reverse', () {
        final q = lock('a', terms());
        post(usage(q, input: 4));
        final invalid = '{"micros":$bad,"currency":"USD"}';
        const good = '{"micros":8,"currency":"USD"}';
        if (reverse) expect(receive(q, invalid), isFalse);
        expect(receive(q, good), isTrue);
        expect(receive(q, invalid), isFalse);
        reopen();
        expect(host.quarantinedReceipts, 1);
        expect(host.pricing.paused, isTrue);
        expect(getPosition(q).actual, BigInt.from(8));
        expect(() => lock('b', terms()), throwsStateError);
      });
    }
  }
  for (final versions in [
    [1, 2, 3],
    [3, 2, 1],
    [1, 3, 2],
  ]) {
    test('C3 contiguous versions and restart $versions converge to 38', () {
      final q = lock('a', terms());
      lock('b', terms(rate: '3.1'));
      post(usage(q, input: 5));
      for (final v in versions) {
        final f = debit(q, [0, 9, 8, 7][v], version: v);
        post(f);
        post(f);
        reopen();
      }
      expect(host.pricing.held, BigInt.from(38));
      expect(host.pricing.paused, isFalse);
      expect(
        receive(
          q,
          '{"micros":27670116110564327528,"currency":"USD"}',
          version: 4,
        ),
        isTrue,
      );
      expect(getPosition(q).actual, BigInt.parse('27670116110564327528'));
      post(debit(q, 6, version: 5));
      reopen();
      expect(getPosition(q).held, BigInt.from(6));
      expect(host.pricing.allows(terms()), isFalse);
    });
  }
}
