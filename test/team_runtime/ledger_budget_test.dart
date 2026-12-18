import 'dart:convert';
import 'dart:io';

import 'package:baocode/team_runtime/ledger_identity.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

class _Registry implements OfflineLedgerRegistry, OfflinePricingAuthority {
  String? registration;
  final checked = <String>{};
  int? fail;
  int writes = 0;
  @override
  String? read() => registration;
  @override
  void replace(String? expected, String next) {
    if (expected != registration || ++writes == fail) {
      throw StateError('CAS failed');
    }
    registration = next;
  }

  @override
  String fileIdentity(File file) => file.path;
  @override
  bool permitsMigration(String sourceRegistration, String destination) => false;
  @override
  bool confirmsSync(String preparation, String proof) => proof == 'sync';
  @override
  ReviewAuthority? approvalFor(String digest) => null;
  @override
  bool verifiesPricing(String digest) => checked.contains(digest);
}

final class _Authority extends _Registry
    implements
        OfflineBudgetAuthority,
        OfflineReviewEvidence,
        OfflineReviewProbe {
  final reviews = <String, ReviewAuthority>{};
  final originals = <String>{};
  ReviewStep? stop;
  @override
  ReviewAuthority? approvalFor(String digest) => reviews[digest];
  @override
  bool verifiesOriginals(String digest) => originals.contains(digest);
  @override
  void reviewBoundary(ReviewStep step) {
    if (stop == step) throw StateError('interruption');
  }

  @override
  String budgetAuthorityId = 'fixture';
  @override
  String budgetCurrency = 'USD';
  @override
  DateTime? trustedUtc = DateTime.utc(2026, 1, 15, 12);
  final approvals = <String, String>{};
  final evidence = <String>{};
  @override
  bool authorizesBudget(String digest, String owner) =>
      approvals[digest] == owner;
  @override
  bool verifiesBudgetEvidence(String digest) => evidence.contains(digest);
  void sign(BudgetApproval a) => approvals[a.digest] = a.owner;
}

void main() {
  late Directory root;
  late _Authority authority;
  late OfflineLedger host;
  late int serial;
  final january = DateTime.utc(2026);
  final february = DateTime.utc(2026, 2);
  final march = DateTime.utc(2026, 3);
  final end = DateTime.utc(2027);
  final instant = DateTime.utc(2026, 1, 15, 12);
  BigInt n(int value) => BigInt.from(value);
  setUp(() {
    root = Directory.systemTemp.createTempSync('r7a3-');
    authority = _Authority();
    serial = 0;
    host = OfflineLedger.create(root, authority, {'a', 'b'});
  });
  tearDown(() {
    host.close();
    root.deleteSync(recursive: true);
  });
  void reopen() {
    host.close();
    host = OfflineLedger.open(root, authority);
  }

  PricingBasis basis({
    String domain = 'one',
    bool proof = false,
    String currency = 'USD',
  }) => PricingBasis(
    provider: 'fixture',
    account: 'alias',
    contract: domain,
    source: 'offline',
    verifier: 'review',
    model: 'synthetic',
    currency: currency,
    from: january,
    until: end,
    rates: (input: '1', output: '0', cache: '0'),
    tiers: {
      'base': ['1'],
    },
    fixed: '0',
    minimum: '0',
    failure: '0',
    failureFee: FailureFee.alternative,
    initialRules: {'upper-$domain'},
    convergenceRules: proof ? {'proof-$domain'} : {},
  );
  TeamQuote quote(
    String id, {
    String project = 'a',
    int amount = 20,
    PricingBasis? terms,
  }) {
    final q = host.previewQuote(
      basis: terms ?? basis(),
      project: project,
      attempt: id,
      route: 'fixture',
      executionRevision: 1,
      wire: id.codeUnits,
      limits: (input: amount, output: 1, cache: 0),
      contextLimit: amount + 1,
      from: january,
      until: end,
    );
    authority.checked.add(q.quoteId);
    return q;
  }

  BudgetApproval change(
    int amount, {
    String? project,
    String? batch,
    DateTime? month,
    Set<String>? steps,
    int count = 10,
    DateTime? expires,
  }) => host.proposeLimit(
    command: 'limit-${++serial}',
    owner: 'owner',
    reason: 'fixture',
    limit: n(amount),
    project: project,
    batch: batch,
    period: month,
    steps: batch == null ? {} : steps ?? {for (var i = 1; i <= 10; i++) '$i'},
    attempts: batch == null ? null : count,
    expires: batch == null ? null : expires ?? end,
  );
  void apply(BudgetApproval a) {
    authority.sign(a);
    host.applyLimit(a);
  }

  void configure({
    int desktop = 100,
    int project = 100,
    int batch = 100,
    int count = 10,
    DateTime? expires,
  }) {
    apply(change(desktop));
    for (final p in ['a', 'b']) {
      apply(change(project, project: p));
      apply(
        change(
          batch,
          project: p,
          batch: 'base',
          count: count,
          expires: expires,
        ),
      );
    }
  }

  BudgetPreview preview(
    TeamQuote q, {
    String? step,
    int cap = 20,
    String? command,
    String? permit,
    String batch = 'base',
    DateTime? expires,
    String workspace = 'w',
  }) {
    final d = host.previewBudget(
      q,
      command: command ?? 'reserve-${q.attempt}',
      intent: 'i-${q.attempt}',
      batch: batch,
      step: step ?? q.attempt,
      workspace: workspace,
      permit: permit ?? 'p-${q.attempt}',
      bindingDigest: 'bind-${q.attempt}',
      owner: 'owner',
      cap: n(cap),
      expires: expires ?? authority.trustedUtc!.add(const Duration(minutes: 5)),
    );
    authority.sign(d.approval);
    return d;
  }

  void reserve(TeamQuote q, {String? step, int cap = 20}) =>
      host.reserveBudget(preview(q, step: step, cap: cap));
  String prepare(TeamQuote q) => host.markPreparing(
    q.project,
    'i-${q.attempt}',
    'bind-${q.attempt}',
    quoteId: q.quoteId,
  );
  void bound(TeamQuote q) => host.confirmSync(prepare(q), 'sync');
  void post(PricingFact f) {
    authority.checked.add(f.digest);
    host.postPricing(f);
  }

  void usage(
    TeamQuote q, {
    int amount = 6,
    int version = 1,
    bool complete = true,
  }) => post(
    host.usageFact(
      q,
      call: 'c-${q.attempt}',
      version: version,
      evidence: 'proof-$version',
      model: 'synthetic',
      tier: 'base',
      chargedAt: instant,
      counts: complete ? (input: amount, output: 1, cache: 0) : null,
      terminal: true,
    ),
  );
  void pay(TeamQuote q, int amount, {int version = 1}) => post(
    host.debitFact(
      q,
      call: 'c-${q.attempt}',
      version: version,
      receipt: 'receipt-${q.attempt}',
      currency: 'USD',
      micros: n(amount),
    ),
  );
  BudgetPreview position(TeamQuote q) => host.budgetPosition('i-${q.attempt}');
  ProviderStatement report(
    int amount, {
    String id = 'daily',
    int version = 1,
    ProviderStatement? old,
    bool exclusive = true,
    bool complete = true,
    DateTime? until,
    String workspace = 'w',
    Set<String>? dimensions,
  }) => host.statement(
    basis: basis(),
    record: id,
    version: version,
    source: 'fixture-$version',
    workspace: workspace,
    from: DateTime.utc(2026, 1, 15),
    until: until ?? DateTime.utc(2026, 1, 16),
    amount: n(amount),
    dimensions: dimensions ?? {'account', 'workspace', 'period', 'currency'},
    exclusive: exclusive,
    complete: complete,
    replaces: old?.digest,
  );
  void statement(ProviderStatement s) {
    authority.evidence.add(s.digest);
    host.postStatement(s);
  }

  test(
    'only exact signed approvals, immutable profile and single currency',
    () {
      final limit = change(100);
      expect(() => host.applyLimit(limit), throwsStateError);
      authority.approvals[limit.digest] = 'other';
      expect(() => host.applyLimit(limit), throwsStateError);
      apply(limit);
      host.applyLimit(limit);
      final stale = change(200);
      apply(change(80, project: 'a'));
      expect(() => apply(stale), throwsStateError);
      final q = quote('1');
      expect(() => host.lockQuote(q), throwsStateError);
      expect(
        () => preview(quote('2', terms: basis(currency: 'CNY'))),
        throwsStateError,
      );
      expect(() => host.markPreparing('a', 'i', 'bind'), throwsStateError);
      host.close();
      final other = _Registry()..registration = authority.registration;
      expect(() => OfflineLedger.open(root, other), throwsStateError);
      authority.budgetAuthorityId = 'replacement';
      expect(() => OfflineLedger.open(root, authority), throwsStateError);
      authority.budgetAuthorityId = 'fixture';
      authority.budgetCurrency = 'CNY';
      expect(() => OfflineLedger.open(root, authority), throwsStateError);
    },
  );
  test('B4: 80 + 21 rejected across domains, 80 + 20 prepared once', () {
    configure(project: 80);
    final a = quote('1', amount: 80);
    reserve(a, cap: 80);
    final b = quote(
      '2',
      project: 'b',
      terms: basis(domain: 'two'),
    );
    final over = preview(quote('3', project: 'b', amount: 21), cap: 21);
    expect(over.desktop.worst, n(101));
    expect(over.project.held, n(0));
    expect(over.desktop.available, n(20));
    expect(() => host.reserveBudget(over), throwsStateError);
    final exact = preview(b);
    expect(exact.canReserve, isTrue);
    host.reserveBudget(exact);
    expect(
      () => host.markPreparing('b', 'i-2', 'wrong', quoteId: b.quoteId),
      throwsStateError,
    );
    expect(
      () => host.markPreparing('b', 'i-1', 'bind-1', quoteId: b.quoteId),
      throwsStateError,
    );
    bound(b);
    expect(position(b).desktop.held, n(100));
    expect(position(b).single.held, n(20));
    expect(() => prepare(b), throwsStateError);
    reopen();
    reopen();
    expect(host.reserveBudget(exact), 'i-2');
    expect(host.pricing.held, n(100));
    expect(() => host.reserveBudget(preview(b, cap: 21)), throwsStateError);
  });
  test('B4: competing previews, stale approvals and permit reuse fail', () {
    configure(desktop: 30);
    final a = preview(quote('1'));
    final b = preview(quote('2'));
    expect(() => OfflineLedger.open(root, authority), throwsStateError);
    authority.approvals.remove(a.approval.digest);
    expect(() => host.reserveBudget(a), throwsStateError);
    authority.sign(a.approval);
    host.reserveBudget(a);
    expect(() => host.reserveBudget(b), throwsStateError);
    pay(quote('1'), 1);
    usage(quote('1'));
    expect(
      () => host.reserveBudget(preview(quote('2'), permit: 'p-1')),
      throwsStateError,
    );
    expect(() => reserve(quote('2'), step: '1'), throwsStateError);
    expect(host.pricing.held, n(1));
  });
  test('B4: project, batch and single limits are independently enforced', () {
    configure(project: 30, batch: 25);
    expect(() => reserve(quote('1'), cap: 19), throwsStateError);
    reserve(quote('1'));
    final q = quote('2', amount: 10);
    final p = preview(q);
    expect(p.batch.available, n(5));
    expect(p.project.available, n(10));
    expect(() => host.reserveBudget(p), throwsStateError);
    apply(change(50, project: 'a', batch: 'other'));
    expect(
      () => host.reserveBudget(preview(quote('3', amount: 11), batch: 'other')),
      throwsStateError,
    );
    host.reserveBudget(preview(q, batch: 'other'));
    expect(position(q).project.held, n(30));
  });
  test('B4: revoked or expired ticket needs independent proof of non-send', () {
    configure();
    final q = quote('1');
    final a = preview(q);
    host.reserveBudget(a);
    authority.approvals.remove(a.approval.digest);
    expect(() => prepare(q), throwsStateError);
    authority.sign(a.approval);
    expect(() => prepare(q), throwsStateError);
    expect(() => host.confirmUnsent('i-1', 'manual'), throwsStateError);
    authority.trustedUtc = instant.add(const Duration(minutes: 5));
    authority.sign(a.approval);
    expect(() => prepare(q), throwsStateError);
    expect(host.pricing.held, n(20));
    authority.evidence.add(host.unsentDigest('i-1', 'checked'));
    host.confirmUnsent('i-1', 'checked');
    reopen();
    host.confirmUnsent('i-1', 'checked');
    expect(host.pricing.held, n(0));
    expect(() => prepare(q), throwsStateError);
    final next = quote('2');
    reserve(next, step: '1');
    bound(next);
    authority.evidence.add(host.unsentDigest('i-2', 'checked'));
    expect(() => host.confirmUnsent('i-2', 'checked'), throwsStateError);
  });
  test(
    'B4: renewal retains charges and attempts, cannot rerun executed steps',
    () {
      configure(count: 2, expires: instant.add(const Duration(hours: 1)));
      final a = quote('1');
      reserve(a);
      bound(a);
      authority.trustedUtc = instant.add(const Duration(hours: 2));
      expect(() => reserve(quote('2')), throwsStateError);
      expect(
        () => change(100, project: 'a', batch: 'base', steps: {'1'}, count: 2),
        throwsStateError,
      );
      apply(
        change(100, project: 'a', batch: 'base', steps: {'2', '3'}, count: 2),
      );
      reserve(quote('2'));
      expect(() => reserve(quote('3')), throwsStateError);
      expect(position(a).attempts, 2);
      expect(position(a).batch.held, n(40));
    },
  );
  test('B4: staged reservation recovers once after lost acknowledgement', () {
    configure();
    final p = preview(quote('1'));
    authority.fail = authority.writes + 2;
    expect(() => host.reserveBudget(p), throwsStateError);
    reopen();
    reopen();
    expect(host.reserveBudget(p), 'i-1');
    expect(host.pricing.held, n(20));
  });
  for (final actual in [7, 23]) {
    test('B4: month close 20, late settlement $actual, no duplicate carry', () {
      configure();
      final q = quote('1');
      reserve(q);
      bound(q);
      usage(q);
      authority.trustedUtc = february;
      final first = position(q);
      expect(first.carry, n(20));
      expect(first.desktop.limit, n(0));
      expect(first.desktop.excess, n(20));
      expect(first.project.held, n(20));
      final close = host.closedBudget('2026-01')!;
      expect(close.covered('i-1'), n(20));
      apply(change(100));
      pay(q, actual);
      pay(q, actual);
      reopen();
      reopen();
      final after = position(q);
      expect(after.carry, n(0));
      expect(after.supplement, n(actual == 7 ? 0 : 3));
      expect(after.desktop.held, after.supplement);
      expect(after.batch.held, n(actual));
      expect(host.closedBudget('2026-01')!.snapshot, close.snapshot);
    });
  }
  test('B4: skipped periods carry once; only uncovered corrections reach later months', () {
    configure();
    apply(change(60, month: march));
    final q = quote('1');
    reserve(q);
    bound(q);
    usage(q);
    authority.trustedUtc = march;
    expect(position(q).carry, n(20));
    expect(position(q).desktop.limit, n(60));
    expect(host.closedBudget('2026-02')!.carry, n(20));
    pay(q, 23);
    authority.trustedUtc = DateTime.utc(2026, 4);
    expect(position(q).desktop.held, n(0));
    pay(q, 27, version: 2);
    expect(position(q).supplement, n(4));
    pay(q, 4, version: 3);
    expect(position(q).supplement, n(0));
    authority.trustedUtc = DateTime.utc(2026, 5);
    pay(q, 26, version: 4);
    expect(position(q).supplement, n(3));
    expect(position(q).project.held, n(26));
  });
  test(
    'B4: month fence, rollback across reopen, missing clock and late facts',
    () {
      configure();
      authority.trustedUtc = february.subtract(const Duration(minutes: 1));
      final q = quote('1');
      reserve(q);
      authority.trustedUtc = february;
      expect(() => prepare(q), throwsStateError);
      reopen();
      authority.trustedUtc = instant;
      expect(() => prepare(q), throwsStateError);
      expect(() => preview(quote('2')), throwsStateError);
      authority.trustedUtc = null;
      pay(q, 23);
      expect(host.pricing.held, n(23));
      authority.trustedUtc = march;
      expect(() => preview(quote('2')), throwsStateError);
    },
  );
  for (final proof in [false, true]) {
    test('B1: five calls with proof=$proof; estimates never release U0', () {
      configure();
      for (var i = 1; i <= 5; i++) {
        final q = quote('$i', terms: basis(proof: proof));
        reserve(q);
        usage(q, amount: 2);
      }
      final next = preview(quote('6'));
      expect(next.desktop.held, n(proof ? 10 : 100));
      if (proof) {
        host.reserveBudget(next);
        expect(host.pricing.held, n(30));
      } else {
        expect(() => host.reserveBudget(next), throwsStateError);
      }
    });
  }
  test('B1: U1 carries until final debit; 9 above 8 freezes shared proof', () {
    configure();
    final a = quote('1', terms: basis(proof: true));
    final b = quote('2', terms: basis(proof: true));
    reserve(a);
    reserve(b);
    usage(a, amount: 8);
    usage(b, amount: 2);
    expect(host.pricing.held, n(10));
    authority.trustedUtc = february;
    expect(position(a).carry, n(10));
    pay(a, 7);
    expect(position(a).carry, n(2));
    pay(a, 9, version: 2);
    reopen();
    expect(position(a).supplement, n(1));
    expect(position(b).carry, n(20));
    expect(host.pricing.held, n(29));
    expect(host.pricing.allows(basis(proof: true)), isFalse);
  });
  test(
    'D4: 103 fully posted; top-up and correction cannot revive old ticket',
    () {
      configure();
      final a = quote('1');
      final b = quote(
        '2',
        project: 'b',
        amount: 80,
        terms: basis(domain: 'two'),
      );
      reserve(a);
      reserve(b, cap: 80);
      usage(a);
      pay(a, 23);
      pay(a, 23);
      final p = position(a);
      expect(p.desktop.held, n(103));
      expect(p.desktop.excess, n(3));
      expect(p.desktop.available, n(0));
      expect(p.single.excess, n(3));
      expect(() => prepare(b), throwsStateError);
      apply(change(120));
      expect(host.pricing.allows(basis()), isFalse);
      pay(a, 7, version: 2);
      reopen();
      expect(() => prepare(b), throwsStateError);
      expect(host.pricing.held, n(87));
    },
  );
  test(
    'D4: a transient excess revoked before a second correction is replay-safe',
    () {
      configure();
      final q = quote('1');
      final b = quote(
        '2',
        project: 'b',
        amount: 80,
        terms: basis(domain: 'two'),
      );
      reserve(q);
      reserve(b, cap: 80);
      usage(q);
      pay(q, 23);
      reopen();
      pay(q, 7, version: 2);
      reopen();
      expect(() => prepare(b), throwsStateError);
      expect(position(b).desktop.available, n(13));
    },
  );
  test('D4: unbounded unresolved risk pauses even an unrelated route', () {
    configure();
    final q = quote('1');
    reserve(q);
    bound(q);
    authority.checked.add(
      host.pricingLossDigest('loss', PricingLoss.initialRule, 'upper-one'),
    );
    host.invalidatePricing('loss', PricingLoss.initialRule, 'upper-one');
    reopen();
    final other = preview(quote('2', terms: basis(domain: 'two')));
    expect(other.desktop.paused, isTrue);
    expect(other.desktop.available, n(0));
    expect(() => host.reserveBudget(other), throwsStateError);
    pay(q, 0);
    expect(host.pricing.paused, isTrue);
    usage(q, complete: false);
    expect(host.pricing.paused, isFalse);
  });
  test(
    'A1: estimate 6, statement 7, late actual 7; revision chain and retry',
    () {
      configure();
      final q = quote('1');
      reserve(q);
      usage(q);
      final first = report(7);
      expect(host.checkStatement(first).status, StatementStatus.unbilled);
      expect(() => host.postStatement(first), throwsStateError);
      statement(first);
      statement(first);
      expect(host.checkStatement(first).status, StatementStatus.incomplete);
      authority.trustedUtc = DateTime.utc(2026, 1, 17);
      final check = host.checkStatement(first);
      expect(check.status, StatementStatus.difference);
      expect(check.estimate, n(6));
      expect(check.breach, isFalse);
      expect(position(q).desktop.available, n(80));
      expect(host.pricing.positions[q.quoteId]!.actual, isNull);
      expect(() => statement(report(8)), throwsStateError);
      expect(() => statement(report(6, version: 2)), throwsStateError);
      final corrected = report(6, version: 2, old: first);
      statement(corrected);
      reopen();
      statement(first);
      expect(host.checkStatement(first).status, StatementStatus.corrected);
      expect(position(q).desktop.available, n(80));
      pay(q, 7);
      expect(position(q).desktop.available, n(93));
      expect(host.checkStatement(first).estimate, n(6));
    },
  );
  test('A1: mixed, missing dimensions, missing usage and overlaps are reference only', () {
    configure();
    final q = quote('1');
    reserve(q);
    usage(q, complete: false);
    authority.trustedUtc = DateTime.utc(2026, 1, 17);
    final s = report(30);
    statement(s);
    expect(host.checkStatement(s).estimate, isNull);
    final overlap = report(40, id: 'other');
    statement(overlap);
    usage(q, version: 2);
    expect(host.checkStatement(s).overlap, isTrue);
    expect(host.checkStatement(overlap).estimate, isNull);
    for (final other in [
      report(60, id: 'mixed', workspace: 'mixed', exclusive: false),
      report(80, id: 'partial', workspace: 'partial', dimensions: {'account'}),
    ]) {
      statement(other);
      expect(host.checkStatement(other).status, StatementStatus.incomplete);
    }
    expect(position(q).desktop.held, n(20));
    expect(preview(quote('2')).canReserve, isTrue);
  });
  test('A1: trusted aggregate breach blocks related reservations and preparation only', () {
    configure();
    final q = quote('1');
    reserve(q);
    usage(q);
    authority.trustedUtc = DateTime.utc(2026, 1, 17);
    final waiting = quote('2');
    reserve(waiting);
    final s = report(21);
    statement(s);
    reopen();
    expect(host.checkStatement(s).breach, isTrue);
    expect(() => prepare(waiting), throwsStateError);
    expect(() => reserve(quote('3')), throwsStateError);
    reserve(quote('4', terms: basis(domain: 'two')));
    expect(host.pricing.held, n(60));
    expect(host.pricing.positions[q.quoteId]!.actual, isNull);
  });

  test('A1: a later overlap cannot hide an already trusted breach', () {
    configure();
    final q = quote('1');
    reserve(q);
    usage(q);
    authority.trustedUtc = DateTime.utc(2026, 1, 17);
    statement(report(21));
    statement(report(6, id: 'overlap'));
    reopen();
    expect(() => reserve(quote('2')), throwsStateError);
    expect(host.pricing.held, n(20));
  });
  test(
    'A1: unmatched workspace and unsupported dimensions never freeze a route',
    () {
      configure();
      final q = quote('1');
      reserve(q);
      usage(q);
      authority.trustedUtc = DateTime.utc(2026, 1, 17);
      final other = report(21, workspace: 'other');
      statement(other);
      final narrow = report(
        21,
        id: 'narrow',
        dimensions: {'account', 'period', 'workspace', 'currency', 'model'},
      );
      statement(narrow);
      for (final s in [other, narrow]) {
        expect(host.checkStatement(s).status, StatementStatus.incomplete);
      }
      reserve(quote('2'));
    },
  );
  test(
    'B4: changing just a batch limit preserves its spend and other limits',
    () {
      configure();
      final q = quote('1');
      reserve(q);
      bound(q);
      apply(change(19, project: 'a', batch: 'base'));
      expect(position(q).batch.excess, n(1));
      expect(position(q).project.available, n(80));
      apply(change(40, project: 'a', batch: 'base'));
      reserve(quote('2'));
      expect(position(q).batch.available, n(0));
      expect(position(q).project.available, n(60));
    },
  );
  test('B4: a committed close survives a lost clock publication', () {
    configure();
    final q = quote('1');
    reserve(q);
    bound(q);
    authority.trustedUtc = february;
    authority.fail = authority.writes + 3;
    expect(() => position(q), throwsStateError);
    reopen();
    authority.trustedUtc = instant;
    expect(() => preview(quote('2')), throwsStateError);
    authority.trustedUtc = february;
    expect(host.closedBudget('2026-01')!.covered('i-1'), n(20));
    expect(position(q).carry, n(20));
  });

  late TeamQuote disputed;
  late LedgerDispute claim;
  late PricingFact replacement;
  ReviewDecision propose({
    String id = 'review',
    String subject = 'finance',
    String target = 'case',
  }) => host.propose(
    id: id,
    target: target,
    reviewer: (
      domain: basis().domain,
      role: ReviewRole.finance,
      subject: subject,
      version: 1,
    ),
    reason: 'confirmed exclusion',
    expires: instant.add(const Duration(hours: 1)),
  );
  ReviewDecision signed({String id = 'review', String target = 'case'}) {
    final d = propose(id: id, target: target);
    authority.reviews[d.digest] = d.reviewer;
    return d;
  }

  LedgerDispute dispute({
    String id = 'case',
    int before = 86,
    String? fork,
    String? invalid,
    int targetVersion = 1,
    int after = 39,
  }) => LedgerDispute(
    id: id,
    project: 'a',
    domain: basis().domain,
    basis: disputed.pricingBasisId,
    quote: disputed.quoteId,
    proof: replacement.digest,
    intent: 'i-1',
    call: 'c-1',
    freezeReason: invalid != null
        ? 'invalid'
        : fork == null
        ? 'ownership'
        : 'fork',
    target: (version: targetVersion, digest: invalid ?? fork ?? 'claim-$id'),
    replacement: (version: 1, digest: replacement.digest),
    submitter: 'owner',
    originalAuthor: 'author',
    held: n(before),
    afterExclusion: n(after),
    disputed: n(fork == null ? 300 : before),
  );
  void setupClaim({bool record = true}) {
    configure(desktop: 300, project: 300, batch: 300);
    disputed = quote('1', amount: 86);
    reserve(disputed, cap: 86);
    bound(disputed);
    usage(disputed, amount: 39);
    replacement = host.debitFact(
      disputed,
      call: 'c-1',
      version: 1,
      receipt: 'receipt-1',
      currency: 'USD',
      micros: n(39),
    );
    post(replacement);
    claim = dispute();
    if (record) host.recordDispute(claim);
    authority.originals.add(host.originalsDigest(claim));
  }

  void verifyClaim(int held, bool frozen, {int consumed = 0}) {
    final pos = position(disputed);
    for (final balance in [pos.desktop, pos.project, pos.batch, pos.single]) {
      expect(balance.held, n(held));
      expect(balance.paused, frozen);
    }
    expect(host.pricing.held, n(held));
    expect(host.reviewPosition.consumed, consumed);
    expect(host.reviewPosition.held, n(held));
    expect(host.reviewPosition.frozen, frozen);
  }

  void tamper(String sql) {
    final db = sqlite3.open('${root.path}/ledger.db', mode: OpenMode.readWrite);
    try {
      db.execute(sql);
      expect(db.select('PRAGMA integrity_check').single.values.single, 'ok');
    } finally {
      db.close();
    }
  }

  test('C1/D1 independent priced ledgers: foreign text cannot release or acknowledge', () {
    setupClaim();
    final foreign = signed();
    host.close();
    final original = root;
    addTearDown(() => original.deleteSync(recursive: true));
    root = Directory.systemTemp.createTempSync('review-second-');
    authority = _Authority();
    serial = 0;
    host = OfflineLedger.create(root, authority, {'a', 'b'});
    setupClaim();
    authority.reviews[foreign.digest] = foreign.reviewer;
    expect(() => host.consume(foreign), throwsStateError);
    verifyClaim(86, true);
    expect(host.reviewPosition.disputed, n(300));
    expect(() => reserve(quote('2')), throwsStateError);
    final d = signed();
    final second = signed(id: 'other');
    final seq = host.consume(d);
    expect(() => host.consume(second), throwsStateError);
    reopen();
    authority.reviews.clear();
    authority.originals.clear();
    expect(host.consume(d), seq);
    verifyClaim(39, false, consumed: 1);
    expect(preview(quote('2')).canReserve, isTrue);
  });
  test('D5 original, permission and independent identity required; redacted archive retains H', () {
    setupClaim();
    for (final who in ['owner', 'author', ' owner', '*']) {
      expect(() => propose(subject: who), throwsStateError);
    }
    final d = propose();
    expect(() => host.consume(d), throwsStateError);
    authority.reviews[d.digest] = d.reviewer;
    authority.originals
      ..clear()
      ..add('screenshot');
    expect(() => host.consume(d), throwsStateError);
    authority.originals.add(host.originalsDigest(claim));
    authority.reviews.clear();
    expect(() => host.consume(d), throwsStateError);
    host.archiveReview('case', 'private note');
    reopen();
    reopen();
    final export = host.exportReview();
    expect(export, isNot(contains('private note')));
    expect(export, isNot(contains('claim-case')));
    expect(jsonDecode(export)[0]['archived'], true);
    verifyClaim(86, true);
    pay(disputed, 40, version: 2);
    authority.reviews[d.digest] = d.reviewer;
    expect(() => host.consume(d), throwsStateError);
    expect(() => host.consume(signed(id: 'stale-original')), throwsStateError);
  });
  test(
    'D6 unrelated final correction survives scope, latest desktop cap wins',
    () {
      setupClaim(record: false);
      final other = quote(
        '2',
        project: 'b',
        amount: 261,
        terms: basis(domain: 'unrelated'),
      );
      reserve(other, cap: 261);
      bound(other);
      usage(other, amount: 200);
      pay(other, 200);
      host.recordDispute(claim);
      final d = signed();
      pay(other, 261, version: 2);
      host.consume(d);
      expect(position(disputed).desktop.held, n(300));
      expect(preview(quote('3')).canReserve, isFalse);
    },
  );
  test('D6 related correction on another project invalidates scope', () {
    setupClaim(record: false);
    final q = quote('2', project: 'b');
    reserve(q);
    bound(q);
    usage(q);
    pay(q, 5);
    host.recordDispute(claim);
    final d = signed();
    pay(q, 6, version: 2);
    expect(() => host.consume(d), throwsStateError);
    host.consume(signed(id: 'updated'));
    expect(host.pricing.held, n(45));
  });
  test('C4 two reasons on one intent do not add H, stale simultaneous review refused', () {
    setupClaim();
    final other = dispute(id: 'second', before: 70);
    host.recordDispute(other);
    authority.originals.add(host.originalsDigest(other));
    final old = signed(id: 'stale', target: 'second');
    host.consume(signed());
    verifyClaim(70, true, consumed: 1);
    expect(() => host.consume(old), throwsStateError);
    host.consume(signed(id: 'current', target: 'second'));
    verifyClaim(39, false, consumed: 2);
  });
  test('C4 same-version fork: remove only an attested branch; later evidence refreezes', () {
    setupClaim(record: false);
    final bad = host.debitFact(
      disputed,
      call: 'c-1',
      version: 1,
      receipt: 'receipt-1',
      currency: 'USD',
      micros: n(86),
    );
    post(bad);
    final d = dispute(fork: bad.digest);
    host.recordDispute(d);
    authority.originals.add(host.originalsDigest(d));
    final decision = signed();
    final seq = host.consume(decision);
    verifyClaim(39, false, consumed: 1);
    pay(disputed, 52);
    reopen();
    expect(host.consume(decision), seq);
    verifyClaim(86, true, consumed: 1);
  });
  for (final version in [1, 2]) {
    test(
      'D5 invalid v$version requires matching source and a current replacement',
      () {
        setupClaim(record: false);
        const raw = '{"currency":"USD","micros":39.0}';
        final id = host.receiptDigest(
          disputed,
          'c-1',
          'receipt-1',
          version,
          raw,
        );
        authority.checked.add(id);
        expect(
          host.receiveDebit(
            disputed,
            call: 'c-1',
            source: 'receipt-1',
            version: version,
            raw: raw,
          ),
          isFalse,
        );
        claim = dispute(invalid: id, targetVersion: version);
        host.recordDispute(claim);
        host.recordDispute(claim);
        expect(
          () => host.recordDispute(
            dispute(id: 'alias', invalid: id, targetVersion: version),
          ),
          throwsStateError,
        );
        authority.originals.add(host.originalsDigest(claim));
        final decision = signed();
        if (version == 1) {
          host.consume(decision);
        } else {
          expect(() => host.consume(decision), throwsStateError);
        }
        reopen();
        expect(host.quarantinedReceipts, 1);
        verifyClaim(
          version == 1 ? 39 : 86,
          version != 1,
          consumed: version == 1 ? 1 : 0,
        );
      },
    );
  }
  test('C4 excluding an earlier fork cannot undo a historical U1 breach', () {
    configure();
    final terms = basis(proof: true);
    disputed = quote('1', amount: 86, terms: terms);
    reserve(disputed, cap: 86);
    bound(disputed);
    usage(disputed, amount: 39);
    PricingFact debit(int amount) => host.debitFact(
      disputed,
      call: 'c-1',
      version: 1,
      receipt: 'receipt-1',
      currency: 'USD',
      micros: n(amount),
    );
    final bad = debit(86);
    post(bad);
    expect(host.pricing.allows(terms), isFalse);
    replacement = debit(39);
    post(replacement);
    claim = dispute(fork: bad.digest);
    host.recordDispute(claim);
    authority.originals.add(host.originalsDigest(claim));
    final decision = signed();
    final seq = host.consume(decision);
    host.close();
    host = OfflineLedger.rebuild(root, authority);
    reopen();
    expect(host.consume(decision), seq);
    expect(host.pricing.held, n(39));
    expect(host.pricing.paused, isFalse);
    expect(host.pricing.allows(terms), isFalse);
    expect(host.reviewPosition.frozen, isTrue);
    expect(preview(quote('2', terms: terms)).canReserve, isFalse);
    expect(
      preview(quote('3', terms: basis(domain: 'independent'))).canReserve,
      isTrue,
    );
  });
  test('D6 new evidence on an open peer invalidates the signed scope even at equal H', () {
    setupClaim(record: false);
    final other = quote('2', project: 'b');
    reserve(other);
    bound(other);
    host.recordDispute(claim);
    final old = signed();
    usage(other);
    expect(host.pricing.held, n(106));
    expect(() => host.consume(old), throwsStateError);
    final updated = signed(id: 'updated');
    authority.reviews[updated.digest] = (
      subject: updated.reviewer.subject,
      domain: updated.reviewer.domain,
      role: updated.reviewer.role,
      version: 2,
    );
    expect(() => host.consume(updated), throwsStateError);
    authority.reviews[updated.digest] = updated.reviewer;
    host.consume(updated);
    expect(host.pricing.held, n(59));
  });
  for (final step in ReviewStep.values) {
    test(
      'C5 review interruption at $step only resumes missing acknowledgements',
      () {
        setupClaim();
        final d = signed();
        authority.stop = step;
        expect(() => host.consume(d), throwsStateError);
        if (step == ReviewStep.acknowledging) {
          expect(position(disputed).desktop.available, n(0));
          expect(preview(quote('2')).canReserve, isFalse);
        }
        authority.stop = null;
        reopen();
        reopen();
        final committed =
            step == ReviewStep.committed || step == ReviewStep.acknowledging;
        verifyClaim(
          committed ? 39 : 86,
          !committed,
          consumed: committed ? 1 : 0,
        );
        final seq = host.consume(d);
        expect(host.consume(d), seq);
        verifyClaim(39, false, consumed: 1);
      },
    );
  }
  for (final sql in [
    "DELETE FROM ledger_view WHERE kind='balance'",
    "DELETE FROM ledger_view WHERE kind='freeze'",
    "DELETE FROM ledger_view WHERE kind='event'",
    "DELETE FROM ledger_view WHERE kind='dispute'",
    "UPDATE ledger_view SET body='0' WHERE kind='budget'",
  ]) {
    test('C2 explicit repair from anchored source: $sql', () {
      setupClaim();
      tamper(sql);
      expect(() => position(disputed), throwsStateError);
      host.close();
      expect(() => OfflineLedger.open(root, authority), throwsStateError);
      host = OfflineLedger.rebuild(root, authority);
      reopen();
      verifyClaim(86, true);
    });
  }
  for (final sql in [
    'DELETE FROM ledger_checkpoint',
    'DELETE FROM entry WHERE seq=(SELECT max(seq) FROM entry)',
    "DELETE FROM entry WHERE kind='pricingFact'",
  ]) {
    test('C2 missing source is not reconstructed: $sql', () {
      setupClaim();
      tamper(sql);
      expect(() => host.consume(signed()), throwsStateError);
      host.close();
      expect(() => OfflineLedger.open(root, authority), throwsStateError);
      expect(() => OfflineLedger.rebuild(root, authority), throwsStateError);
    });
  }
  test('C2 291 held on 300: corrupted balance never admits 59', () {
    configure(desktop: 300, project: 300, batch: 300);
    final q = quote('1', amount: 291);
    reserve(q, cap: 291);
    final next = preview(quote('2', amount: 59), cap: 59);
    expect(next.canReserve, isFalse);
    tamper("DELETE FROM ledger_view WHERE kind='balance'");
    expect(() => host.reserveBudget(next), throwsStateError);
    host.close();
    host = OfflineLedger.rebuild(root, authority);
    expect(() => host.reserveBudget(next), throwsStateError);
    expect(position(q).desktop.held, n(291));
  });
  test(
    'D7 replay and snapshot agree on four levels; a fork forces full replay',
    () {
      configure();
      final q = quote('1', terms: basis(proof: true));
      reserve(q);
      bound(q);
      usage(q, amount: 8);
      pay(q, 7);
      expect(host.saveSnapshot(), isTrue);
      pay(q, 6, version: 2);
      pay(q, 5, version: 3);
      Object state() {
        final p = host.pricing.positions[q.quoteId]!;
        final b = position(q);
        return (
          p.actual,
          p.estimate,
          p.u1,
          p.convergenceProofId,
          p.terminal,
          p.frozen,
          b.desktop.held,
          b.project.held,
          b.batch.held,
          b.single.held,
          b.desktop.available,
          b.carry,
          b.supplement,
          host.pricing.paused,
        );
      }

      final expected = state();
      reopen();
      expect(host.replayedTail, 2);
      expect(state(), expected);
      host.close();
      host = OfflineLedger.rebuild(root, authority);
      expect(state(), expected);
      pay(q, 4, version: 3);
      reopen();
      expect(host.replayedTail, -1);
      expect(position(q).desktop.available, n(0));
      expect(host.pricing.held, n(20));
    },
  );
  for (final sql in [
    "UPDATE entry SET body=body||' ' WHERE kind='budgetTicket'",
    "UPDATE entry SET project='b' WHERE kind='budgetTicket'",
    "INSERT INTO entry VALUES(1,'extra','gap','{}','a')",
    "INSERT INTO entry VALUES(999,'extra','tail','{}','a')",
    "INSERT INTO entry VALUES(0,'extra','zero','{}','a')",
  ]) {
    test('D7 mixed-project mirror corruption blocks open and repair: $sql', () {
      configure();
      final a = quote('1'), b = quote('2', project: 'b');
      reserve(a);
      reserve(b);
      usage(a);
      usage(b);
      expect(host.saveSnapshot(), isTrue);
      reopen();
      expect(host.replayedTail, 0);
      expect(position(a).desktop.held, n(40));
      final path = '${root.path}/project-${host.projects['a']}.db';
      host.close();
      final db = sqlite3.open(path, mode: OpenMode.readWrite);
      try {
        db.execute(sql);
        expect(db.updatedRows, 1);
      } finally {
        db.close();
      }
      expect(() => OfflineLedger.open(root, authority), throwsStateError);
      expect(() => OfflineLedger.rebuild(root, authority), throwsStateError);
    });
  }

  test('D7 a concurrent project deletion during verification cannot be repaired from desktop', () {
    setupClaim();
    host.consume(signed());
    final path = '${root.path}/project-${host.projects['b']}.db';
    host.close();
    var changed = false;
    bool intervene() {
      if (!changed) {
        final db = sqlite3.open(path, mode: OpenMode.readWrite);
        try {
          db.execute("DELETE FROM entry WHERE kind='reviewAck'");
          expect(db.updatedRows, 1);
          changed = true;
        } finally {
          db.close();
        }
      }
      return false;
    }

    expect(
      () => OfflineLedger.open(root, authority, stopRequested: intervene),
      throwsStateError,
    );
    expect(changed, isTrue);
    expect(() => OfflineLedger.rebuild(root, authority), throwsStateError);
  });
  test(
    'D7 verified tail, corrupt snapshot, cancellation and history deletion',
    () {
      configure();
      final q = quote('1');
      reserve(q);
      bound(q);
      usage(q);
      pay(q, 8);
      expect(host.saveSnapshot(), isTrue);
      pay(q, 7, version: 2);
      reopen();
      expect(host.replayedTail, 1);
      expect(position(q).desktop.held, n(7));
      tamper("UPDATE ledger_snapshot SET body='invalid'");
      reopen();
      expect(host.replayedTail, -1);
      expect(position(q).desktop.held, n(7));
      host.close();
      expect(
        () => OfflineLedger.rebuild(root, authority, stopRequested: () => true),
        throwsStateError,
      );
      reopen();
      expect(host.saveSnapshot(), isTrue);
      tamper('DELETE FROM entry WHERE seq=2');
      host.close();
      expect(() => OfflineLedger.open(root, authority), throwsStateError);
    },
  );
}
