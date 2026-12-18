import 'dart:convert';
import 'dart:io';

import 'package:baocode/team_runtime/ledger_identity.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

final class _PowerLoss implements Exception {}

final class _Host
    implements
        OfflineLedgerRegistry,
        OfflineDispatchAuthority,
        OfflineReviewEvidence,
        OfflineReviewProbe,
        OfflineDispatchProbe {
  final reviews = <String, ReviewAuthority>{};
  final originals = <String>{};
  int? interruptAck;
  @override
  void reviewBoundary(ReviewStep step) {
    if (step == ReviewStep.acknowledging && interruptAck != null) {
      interruptAck = interruptAck! - 1;
      if (interruptAck == 0) throw _PowerLoss();
    }
  }

  @override
  bool verifiesOriginals(String digest) => originals.contains(digest);
  String? raw;
  final approvals = <String, String>{};
  final attestations = <String>{};
  final grants = <String>{};
  final evidence = <String>{};
  void Function(DispatchStep, bool)? hook;
  bool inStack = false;
  bool leaseValid = true;
  bool failRetirement = false;
  @override
  DateTime trustedUtc = DateTime.utc(2026, 1, 15);
  @override
  String get budgetCurrency => 'USD';
  @override
  String get budgetAuthorityId => 'synthetic';
  @override
  DispatchRiskPolicy? riskPolicy;
  @override
  String? read() {
    expect(inStack, isFalse);
    return raw;
  }

  @override
  void replace(String? expected, String next) {
    expect(inStack, isFalse);
    expect(raw, expected);
    if (failRetirement && jsonDecode(next)['pending'] == null) {
      throw _PowerLoss();
    }
    raw = next;
  }

  @override
  String fileIdentity(File file) {
    expect(inStack, isFalse);
    return file.path;
  }

  @override
  bool permitsMigration(String sourceRegistration, String destination) => false;
  @override
  bool confirmsSync(String preparation, String proof) => true;
  @override
  ReviewAuthority? approvalFor(String digest) => reviews[digest];
  @override
  bool authorizesBudget(String digest, String owner) =>
      approvals[digest] == owner;
  @override
  bool verifiesPricing(String digest) => attestations.contains(digest);
  @override
  bool verifiesBudgetEvidence(String digest) => evidence.contains(digest);
  @override
  bool currentGrant(String ticketDigest, String? lease) =>
      grants.contains(ticketDigest) &&
      (lease == null || (leaseValid && lease == 'synthetic-lease'));
  @override
  void boundary(DispatchStep step, bool committed) {
    if (step == DispatchStep.starting) inStack = true;
    if ((step == DispatchStep.running || step == DispatchStep.notStarted) &&
        committed) {
      inStack = false;
    }
    hook?.call(step, committed);
  }

  void sign(BudgetApproval approval) {
    approvals[approval.digest] = approval.owner;
  }
}

void main() {
  late Directory root;
  late OfflineLedger host;
  late _Host authority;
  late OfflineReceiver receiver;
  late TeamQuote q;
  late BudgetPreview first;
  final start = DateTime.utc(2026);
  final end = DateTime.utc(2027);
  BigInt n(int i) => BigInt.from(i);
  final basis = PricingBasis(
    provider: 'synthetic',
    account: 'alias',
    contract: 'fixture',
    source: 'offline',
    verifier: 'test',
    model: 'test',
    currency: 'USD',
    from: start,
    until: end,
    rates: (input: '1', output: '0', cache: '0'),
    tiers: {
      'one': ['1'],
    },
    fixed: '0',
    minimum: '0',
    failure: '0',
    failureFee: FailureFee.alternative,
    initialRules: {'initial'},
    convergenceRules: {'shared'},
  );
  TeamQuote quote(String id, {String project = 'a'}) {
    final result = host.previewQuote(
      basis: basis,
      project: project,
      attempt: id,
      route: 'offline',
      executionRevision: 1,
      wire: id.codeUnits,
      limits: (input: 20, output: 1, cache: 0),
      contextLimit: 21,
      from: start,
      until: end,
    );
    authority.attestations.add(result.quoteId);
    return result;
  }

  BudgetPreview preview(
    TeamQuote quote, {
    String? trial,
    String? permit,
    bool independent = true,
    String? command,
  }) {
    final id = quote.attempt;
    final result = host.previewBudget(
      quote,
      command: command ?? 'reserve-$id',
      intent: id,
      batch: 'base',
      step: id,
      workspace: 'test',
      permit: permit ?? 'permit-$id',
      bindingDigest: 'context-$id',
      owner: 'test',
      cap: n(20),
      expires: authority.trustedUtc.add(const Duration(minutes: 5)),
      dispatch: DispatchGrant(
        member: 'member',
        ownerEpoch: 1,
        action: 1,
        version: 1,
        dependencies: 'deps',
        trial: trial,
        independent: independent,
      ),
    );
    authority.sign(result.approval);
    authority.grants.add(result.approval.digest);
    return result;
  }

  void limit(
    int value, {
    String? project,
    String? batch,
    String prefix = 'limit',
  }) {
    final a = host.proposeLimit(
      command: '$prefix-$project-$batch',
      owner: 'test',
      reason: 'fixture',
      limit: n(value),
      project: project,
      batch: batch,
      steps: batch == null ? {} : {'one', 'two', 'three', 'four'},
      attempts: batch == null ? null : 4,
      expires: batch == null ? null : end,
    );
    authority.sign(a);
    host.applyLimit(a);
  }

  setUp(() {
    root = Directory.systemTemp.createTempSync('dispatch-offline-');
    authority = _Host();
    receiver = OfflineReceiver();
    host = OfflineLedger.create(root, authority, {'a', 'b', 'c'});
    limit(60);
    for (final p in host.projects.keys) {
      limit(20, project: p);
      limit(20, project: p, batch: 'base');
    }
    q = quote('one');
    first = preview(q, trial: 'trial');
  });
  tearDown(() {
    host.close();
    root.deleteSync(recursive: true);
  });
  void reopen() {
    host.close();
    authority.hook = null;
    authority.inStack = false;
    host = OfflineLedger.open(root, authority);
  }

  String commit(DispatchPreparation p) =>
      host.commitDispatch(p, lease: 'synthetic-lease', receiver: receiver);
  String send(BudgetPreview v, String id) {
    host.reserveBudget(v);
    return commit(host.prepareDispatch(id, id.codeUnits));
  }

  PricingFact usage(
    TeamQuote quote,
    String call, {
    bool known = true,
    int version = 1,
  }) {
    final f = host.usageFact(
      quote,
      call: call,
      version: version,
      evidence: 'reply-$call-$version',
      model: 'test',
      tier: 'one',
      chargedAt: authority.trustedUtc,
      counts: known ? (input: 2, output: 1, cache: 0) : null,
      terminal: true,
    );
    authority.attestations.add(f.digest);
    return f;
  }

  int rows(String name, String table, String kind) {
    final db = sqlite3.open('${root.path}/$name', mode: OpenMode.readOnly);
    try {
      return db
              .select('SELECT count(*) FROM $table WHERE kind=?', [kind])
              .single
              .values
              .first
          as int;
    } finally {
      db.close();
    }
  }

  String projectFile(String project) => 'project-${host.projects[project]}.db';
  void interrupt(
    DispatchStep step,
    bool after, {
    int occurrence = 1,
    bool deny = false,
  }) {
    authority.hook = (s, a) {
      if (deny && s == DispatchStep.consumed && a) authority.leaseValid = false;
      if (s == step && a == after && --occurrence == 0) throw _PowerLoss();
    };
  }

  final loss = throwsA(isA<_PowerLoss>());
  for (final beforeUsage in [true, false]) {
    test(
      'D5/C5 dispatch fork before usage=$beforeUsage waits for every review mirror',
      () {
        final call = send(first, 'one');
        PricingFact debit(int amount) {
          final fact = host.debitFact(
            q,
            call: call,
            version: 1,
            receipt: 'receipt',
            currency: 'USD',
            micros: n(amount),
          );
          authority.attestations.add(fact.digest);
          host.postDispatchEvidence('one', fact);
          return fact;
        }

        if (!beforeUsage) host.postDispatchEvidence('one', usage(q, call));
        final replacement = debit(2);
        final bad = debit(15);
        if (beforeUsage) host.postDispatchEvidence('one', usage(q, call));
        expect(host.possiblySent != null, beforeUsage);
        final dispute = LedgerDispute(
          id: 'case',
          project: 'a',
          domain: basis.domain,
          basis: q.pricingBasisId,
          quote: q.quoteId,
          proof: replacement.digest,
          intent: 'one',
          call: call,
          freezeReason: 'fork',
          target: (version: 1, digest: bad.digest),
          replacement: (version: 1, digest: replacement.digest),
          submitter: 'owner',
          originalAuthor: 'test',
          held: n(20),
          afterExclusion: n(2),
          disputed: n(15),
        );
        host.recordDispute(dispute);
        final decision = host.propose(
          id: 'decision',
          target: 'case',
          reviewer: (
            subject: 'reviewer',
            role: ReviewRole.technical,
            domain: basis.domain,
            version: 1,
          ),
          reason: 'supplier correction',
          expires: end,
        );
        authority.reviews[decision.digest] = decision.reviewer;
        expect(() => host.consume(decision), throwsStateError);
        expect(host.dispatchPosition('one').held, n(20));
        authority.originals.add(host.originalsDigest(dispute));
        authority.interruptAck = 2;
        expect(() => host.consume(decision), loss);
        expect(rows(projectFile('a'), 'entry', 'reviewAck'), 1);
        expect(rows(projectFile('b'), 'entry', 'reviewAck'), 0);
        expect(host.budgetPosition('one').desktop.available, n(0));
        expect(
          () => host.reserveBudget(preview(quote('two', project: 'b'))),
          throwsStateError,
        );
        authority.reviews.clear();
        authority.originals.clear();
        if (beforeUsage) {
          host.consume(decision);
          expect(host.possiblySent, isNull);
        }
        reopen();
        reopen();
        expect(host.possiblySent, isNull);
        for (final p in host.projects.keys) {
          expect(rows(projectFile(p), 'entry', 'reviewAck'), 1);
        }
        final position = host.dispatchPosition('one');
        expect(position.held, n(2));
        expect(position.seated, isFalse);
        expect(position.consumed, isTrue);
        expect(host.reviewPosition.consumed, 1);
        expect(host.budgetPosition('one').single.held, n(2));
        expect(preview(quote('two', project: 'b')).canReserve, isTrue);
        expect(receiver.calls.keys, [call]);
      },
    );
  }
  for (final step in DispatchStep.values) {
    for (final after in [false, true]) {
      test(
        'D3: ${step.name} ${after ? 'after' : 'before'} commit, two recoveries',
        () {
          interrupt(step, after, deny: step == DispatchStep.notStarted);
          expect(() {
            final call = send(first, 'one');
            host.postDispatchEvidence('one', usage(q, call));
          }, loss);
          final exists = step != DispatchStep.reserved || after;
          final armed =
              step.index > DispatchStep.prepared.index ||
              (step == DispatchStep.prepared && after);
          final consumed =
              step.index > DispatchStep.starting.index ||
              (step == DispatchStep.starting && after);
          final received =
              step.index >= DispatchStep.running.index &&
              step != DispatchStep.notStarted;
          final terminal =
              step.index > DispatchStep.evidence.index ||
              (step == DispatchStep.evidence && after);
          final unsent = !armed || (step == DispatchStep.notStarted && after);
          for (var i = 0; i < 2; i++) {
            reopen();
            expect(receiver.calls.length, received ? 1 : 0);
            expect(rows('ledger.db', 'entry', 'consumed'), consumed ? 1 : 0);
            expect(
              rows(projectFile('a'), 'request_event', 'starting'),
              consumed ? 1 : 0,
            );
            if (!exists) {
              expect(host.pricing.positions, isEmpty);
              continue;
            }
            final p = host.dispatchPosition('one');
            expect(p.consumed, consumed);
            expect(p.unsent, unsent);
            expect(p.terminal, terminal);
            expect(p.seated, !terminal && !unsent);
            expect(p.reserved, !consumed && !unsent);
            expect(
              p.held,
              n(
                unsent
                    ? 0
                    : terminal
                    ? 2
                    : 20,
              ),
            );
            expect(p.postings, terminal || unsent ? 1 : 0);
            expect(
              host.budgetPosition('one').attempts,
              consumed || !unsent ? 1 : 0,
            );
            expect(host.possiblySent != null, !terminal && !unsent);
            expect(host.reserveBudget(first), 'one');
            expect(
              () => host.prepareDispatch('one', 'one'.codeUnits),
              throwsStateError,
            );
            expect(
              preview(
                quote('two', project: 'b'),
                permit: 'permit-one',
              ).canReserve,
              isFalse,
            );
            expect(
              preview(quote('two', project: 'b'), trial: 'trial').canReserve,
              isFalse,
            );
            if (terminal || unsent) {
              for (final peer in host.projects.keys) {
                expect(rows(projectFile(peer), 'request_event', 'ack'), 1);
              }
              expect(rows('ledger.db', 'entry', 'synced'), 1);
            }
          }
        },
      );
    }
  }
  test(
    'bound marker needs independent proof; missing pending is never proof',
    () {
      host.reserveBudget(first);
      final p = host.prepareDispatch('one', 'one'.codeUnits);
      reopen();
      expect(() => commit(p), throwsStateError);
      expect(() => host.reconcilePreStart('one', 'witness'), throwsStateError);
      final raw = authority.raw;
      host.close();
      authority.raw = jsonEncode({...jsonDecode(raw!) as Map, 'pending': null});
      expect(() => OfflineLedger.open(root, authority), throwsStateError);
      authority.raw = raw;
      reopen();
      authority.evidence.add(host.preStartProofDigest('one', 'witness'));
      host.reconcilePreStart('one', 'witness');
      reopen();
      expect(host.budgetPosition('one').attempts, 0);
      expect(host.dispatchPosition('one').seated, isFalse);
      expect(receiver.calls, isEmpty);
    },
  );
  test(
    'desktop consumed without project A freezes twice, no mirror repair',
    () {
      interrupt(DispatchStep.consumed, true);
      expect(() => send(first, 'one'), loss);
      authority.inStack = false;
      final file = projectFile('a');
      host.close();
      final db = sqlite3.open('${root.path}/$file');
      db.execute("DELETE FROM request_event WHERE kind='starting'");
      db.close();
      for (var i = 0; i < 2; i++) {
        expect(() => OfflineLedger.open(root, authority), throwsStateError);
        expect(() => OfflineLedger.rebuild(root, authority), throwsStateError);
        expect(rows(file, 'request_event', 'starting'), 0);
        expect(rows('ledger.db', 'entry', 'consumed'), 1);
        expect(receiver.calls, isEmpty);
      }
    },
  );
  test('bound snapshot restored inside window cannot release or send', () {
    interrupt(DispatchStep.running, true);
    expect(() => send(first, 'one'), loss);
    authority.inStack = false;
    final file = projectFile('a');
    host.close();
    final db = sqlite3.open('${root.path}/$file');
    db.execute("DELETE FROM request_event WHERE kind!='bound'");
    db.close();
    final desktop = sqlite3.open('${root.path}/ledger.db');
    desktop.execute("DELETE FROM entry WHERE kind='consumed'");
    desktop.close();
    for (var i = 0; i < 2; i++) {
      reopen();
      expect(host.possiblySent, isNotNull);
      expect(host.dispatchPosition('one').held, n(20));
      expect(
        () => host.prepareDispatch('one', 'one'.codeUnits),
        throwsStateError,
      );
      expect(receiver.calls.length, 1);
    }
  });
  test('legacy entry points cannot bypass a dispatch or release early', () {
    host.reserveBudget(first);
    expect(
      () => host.markPreparing('a', 'one', 'context-one', quoteId: q.quoteId),
      throwsStateError,
    );
    expect(() => host.confirmUnsent('one', 'proof'), throwsStateError);
    expect(() => host.prepareDispatch('one', [0]), throwsStateError);
    final bytes = 'one'.codeUnits.toList();
    final p = host.prepareDispatch('one', bytes);
    bytes.clear();
    expect(
      () => host.confirmSync(host.possiblySent!, 'anything'),
      throwsStateError,
    );
    final call = commit(p);
    expect(receiver.calls[call], q.wireDigest);
    expect(() => commit(p), throwsStateError);
    final fact = usage(q, call);
    expect(() => host.postPricing(fact), throwsStateError);
    expect(
      () => host.postDispatchEvidence('one', usage(q, 'other')),
      throwsStateError,
    );
    host.postDispatchEvidence('one', fact);
    host.postDispatchEvidence('one', fact);
    expect(host.dispatchPosition('one').postings, 1);
    expect(receiver.calls.length, 1);
    expect(
      () => host.reserveBudget(
        preview(quote('two', project: 'b'), command: 'reserve-one'),
      ),
      throwsStateError,
    );
  });
  for (final condition in [
    'grant',
    'lease',
    'quote',
    'deadline',
    'budget',
    'risk',
  ]) {
    test('final B rechecks $condition; no attempt refunded', () {
      authority.hook = (step, after) {
        if (step != DispatchStep.consumed || !after) return;
        switch (condition) {
          case 'grant':
            authority.grants.clear();
          case 'lease':
            authority.leaseValid = false;
          case 'quote':
            authority.attestations.clear();
          case 'deadline':
            authority.trustedUtc = authority.trustedUtc.add(
              const Duration(minutes: 5),
            );
          case 'budget':
            authority.approvals.removeWhere(
              (k, v) => k != first.approval.digest,
            );
          case 'risk':
            authority.riskPolicy = DispatchRiskPolicy(
              amount: n(0),
              count: 0,
              concurrent: 0,
              owner: 'owner',
              reason: 'test',
              expires: end,
              version: 1,
            );
        }
      };
      expect(() => send(first, 'one'), throwsStateError);
      expect(receiver.calls, isEmpty);
      reopen();
      reopen();
      expect(host.dispatchPosition('one').unsent, isTrue);
      expect(host.budgetPosition('one').attempts, 1);
      expect(host.dispatchPosition('one').held, n(0));
      expect(host.possiblySent, isNull);
    });
  }
  test(
    'revoked grant cannot reserve and unapproved stale boot cannot retry',
    () {
      authority.grants.clear();
      expect(() => host.reserveBudget(first), throwsStateError);
      expect(host.pricing.positions, isEmpty);
      authority.grants.add(first.approval.digest);
      reopen();
      expect(() => host.reserveBudget(first), throwsStateError);
      expect(host.pricing.positions, isEmpty);
    },
  );
  test('missing both marker fields does not manufacture unarmed evidence', () {
    host.reserveBudget(first);
    host.prepareDispatch('one', 'one'.codeUnits);
    host.close();
    final state = jsonDecode(authority.raw!) as Map;
    state.remove('pending');
    state.remove('armed');
    authority.raw = jsonEncode(state);
    for (var i = 0; i < 2; i++) {
      expect(() => OfflineLedger.open(root, authority), throwsStateError);
      expect(rows('ledger.db', 'entry', 'budgetUnsent'), 0);
    }
  });
  test('A rechecks four levels and lease, stale approval cannot revive', () {
    host.reserveBudget(first);
    final p = host.prepareDispatch('one', 'one'.codeUnits);
    limit(19, project: 'a', prefix: 'decrease');
    expect(() => commit(p), throwsStateError);
    reopen();
    expect(host.dispatchPosition('one').consumed, isFalse);
    expect(receiver.calls, isEmpty);
  });
  test('pending clear lost after sync does not post or acknowledge twice', () {
    final call = send(first, 'one');
    authority.failRetirement = true;
    expect(() => host.postDispatchEvidence('one', usage(q, call)), loss);
    authority.failRetirement = false;
    reopen();
    reopen();
    expect(host.possiblySent, isNull);
    expect(host.dispatchPosition('one').postings, 1);
    expect(rows('ledger.db', 'entry', 'synced'), 1);
  });
  test('a late reduction is unavailable until all peers acknowledge', () {
    final call = send(first, 'one');
    host.postDispatchEvidence('one', usage(q, call));
    final debit = host.debitFact(
      q,
      call: call,
      version: 1,
      receipt: 'zero',
      currency: 'USD',
      micros: n(0),
    );
    authority.attestations.add(debit.digest);
    interrupt(DispatchStep.acknowledged, false, occurrence: 2);
    expect(() => host.postDispatchEvidence('one', debit), loss);
    expect(preview(quote('two')).canReserve, isFalse);
    expect(host.budgetPosition('one').project.available, n(0));
    reopen();
    reopen();
    expect(preview(quote('two')).canReserve, isTrue);
    expect(host.budgetPosition('one').project.available, n(20));
  });
  test('shared proof correction waits for every peer and replays once', () {
    final call = send(first, 'one');
    host.postDispatchEvidence('one', usage(q, call));
    final b = quote('two', project: 'b');
    final second = send(preview(b), 'two');
    host.postDispatchEvidence('two', usage(b, second));
    final debit = host.debitFact(
      q,
      call: call,
      version: 1,
      receipt: 'r',
      currency: 'USD',
      micros: n(9),
    );
    authority.attestations.add(debit.digest);
    interrupt(DispatchStep.acknowledged, false, occurrence: 2);
    expect(() => host.postDispatchEvidence('one', debit), loss);
    expect(rows(projectFile('a'), 'request_event', 'ack'), 3);
    expect(rows(projectFile('b'), 'request_event', 'ack'), 2);
    expect(rows('ledger.db', 'entry', 'synced'), 2);
    expect(
      () => host.reserveBudget(preview(quote('three', project: 'c'))),
      throwsStateError,
    );
    reopen();
    reopen();
    host.postDispatchEvidence('one', debit);
    expect(host.pricing.held, n(29));
    for (final peer in host.projects.keys) {
      expect(rows(projectFile(peer), 'request_event', 'ack'), 3);
    }
    expect(rows('ledger.db', 'entry', 'synced'), 3);
  });
  void policy(int r, int k, int c) {
    final policy = DispatchRiskPolicy(
      amount: n(r),
      count: k,
      concurrent: c,
      owner: 'owner',
      reason: 'test',
      expires: end,
      version: 1,
    );
    authority.riskPolicy = policy;
    authority.approvals[policy.digestFor(host)] = 'owner';
  }

  BudgetApproval isolate(String id) => host.proposeIsolation(
    id,
    owner: 'test',
    reason: 'fixture',
    stopEvidence: 'test-stop',
  );
  void approveIsolation(String id) {
    final d = isolate(id);
    authority.sign(d);
    authority.evidence.add(d.digest);
    host.isolateDispatch(d);
  }

  test('R/K/C preserve unknown holds, admit unrelated work only, late terminal closes one risk', () {
    final call = send(first, 'one');
    expect(() => isolate('one'), throwsStateError);
    policy(19, 2, 3);
    expect(() => isolate('one'), throwsStateError);
    policy(40, 2, 3);
    final a = isolate('one');
    authority.sign(a);
    expect(() => host.isolateDispatch(a), throwsStateError);
    approveIsolation('one');
    reopen();
    expect(host.dispatchPosition('one').isolated, isTrue);
    expect(
      preview(quote('two', project: 'b'), independent: false).canReserve,
      isFalse,
    );
    final b = quote('two', project: 'b');
    send(preview(b), 'two');
    approveIsolation('two');
    policy(40, 2, 2);
    expect(preview(quote('three', project: 'c')).canReserve, isFalse);
    policy(40, 2, 3);
    final c = quote('three', project: 'c');
    send(preview(c), 'three');
    expect(host.pricing.held, n(60));
    expect(() => isolate('three'), throwsStateError);
    host.postDispatchEvidence('one', usage(q, call, known: false));
    expect(host.dispatchPosition('one').isolated, isFalse);
    expect(host.dispatchPosition('two').isolated, isTrue);
    expect(host.dispatchPosition('three').seated, isTrue);
    expect(host.pricing.held, n(60));
    reopen();
    reopen();
    expect(receiver.calls.length, 3);
  });

  test(
    'C4 priced dispute blocks next dispatch at reservation, preparation and A',
    () {
      final call = send(first, 'one');
      host.postDispatchEvidence('one', usage(q, call));
      final second = quote('two', project: 'b');
      final v = preview(second);
      host.reserveBudget(v);
      final prep = host.prepareDispatch('two', 'two'.codeUnits);
      host.recordDispute(
        LedgerDispute(
          id: 'case',
          project: 'a',
          domain: basis.domain,
          basis: q.pricingBasisId,
          quote: q.quoteId,
          proof: 'original',
          intent: 'one',
          call: call,
          freezeReason: 'ownership',
          target: (version: 1, digest: 'unknown'),
          replacement: (version: 2, digest: 'pending'),
          submitter: 'owner',
          originalAuthor: 'author',
          held: n(20),
          afterExclusion: n(2),
          disputed: n(300),
        ),
      );
      expect(() => commit(prep), throwsStateError);
      expect(receiver.calls.length, 1);
      expect(host.dispatchPosition('two').consumed, isFalse);
      expect(host.budgetPosition('one').desktop.held, n(40));
      reopen();
      expect(host.reviewPosition.disputed, n(300));
      expect(
        () => host.prepareDispatch('two', 'two'.codeUnits),
        throwsStateError,
      );
      expect(
        () => host.reserveBudget(preview(quote('three', project: 'c'))),
        throwsStateError,
      );
    },
  );
}
