// Child owns the HTTP listener and both ledgers. Exit without closing either
// after a real received POST; the parent only receives synthetic checkpoints.
import 'dart:convert';
import 'dart:io';

import 'package:baocode/team_runtime/ledger_identity.dart';

base class MessageFixture
    implements
        OfflineLedgerRegistry,
        OfflineMessagesAuthority,
        OfflineDispatchProbe,
        OfflineMessageProbe {
  MessageFixture(this.receiver);
  @override
  final OfflineLoopback receiver;
  String? raw;
  final approved = <String>{},
      prices = <String>{},
      grants = <String>{},
      proof = <String>{},
      plans = <String>{};
  void Function(DispatchStep, bool)? hook;
  void Function(MessageStep, bool)? messageHook;
  Future<void> Function()? ready;
  bool valid = true, dependencies = true;
  int leases = 0, checks = 0;
  @override
  DateTime trustedUtc = DateTime.utc(2026, 1, 15);
  @override
  DispatchRiskPolicy? riskPolicy;
  @override
  String get budgetCurrency => 'USD';
  @override
  String get budgetAuthorityId => 'offline-fixture';
  @override
  String? read() => raw;
  @override
  void replace(String? expected, String next) {
    if (raw != expected) throw StateError('CAS');
    raw = next;
  }

  @override
  String fileIdentity(File file) => file.path;
  @override
  bool permitsMigration(String sourceRegistration, String destination) => false;
  @override
  bool confirmsSync(String preparation, String proof) => false;
  @override
  ReviewAuthority? approvalFor(String digest) => null;
  @override
  bool verifiesBudgetEvidence(String digest) => proof.contains(digest);
  @override
  bool verifiesPricing(String digest) => prices.contains(digest);
  @override
  bool authorizesBudget(String digest, String owner) =>
      owner == 'owner' && approved.contains(digest);
  @override
  bool currentGrant(String ticketDigest, String? lease) =>
      grants.contains(ticketDigest) &&
      (lease == null || (valid && lease == 'lease-$leases'));
  @override
  bool currentDependencies(String ticket) => dependencies;
  @override
  bool approvedPlan(String evidence) => plans.contains(evidence);
  @override
  Future<OfflineLease?> issue(String ticket) async => (
    id: 'lease-${++leases}',
    expires: trustedUtc.add(const Duration(seconds: 30)),
  );
  @override
  Future<bool> recheck(String ticket, OfflineLease lease) async {
    checks++;
    await ready?.call();
    return valid;
  }

  @override
  void boundary(DispatchStep step, bool committed) =>
      hook?.call(step, committed);
  @override
  void messageBoundary(MessageStep step, bool committed) =>
      messageHook?.call(step, committed);
}

final class MessageBudget {
  MessageBudget(this.auth, this.ledger);
  final MessageFixture auth;
  final OfflineLedger Function() ledger;
  OfflineLedger get db => ledger();
  var serial = 0;
  final start = DateTime.utc(2026), end = DateTime.utc(2027);
  BigInt n(int i) => BigInt.from(i);
  late final basis = PricingBasis(
    provider: 'synthetic',
    account: 'alias',
    contract: 'fixture',
    source: 'offline',
    verifier: 'test',
    model: LiveProposalCodec.model,
    currency: 'USD',
    from: start,
    until: end,
    rates: (input: '1', output: '0', cache: '0'),
    tiers: {
      'standard': ['1'],
    },
    fixed: '0',
    minimum: '0',
    failure: '0',
    failureFee: FailureFee.alternative,
    initialRules: {'initial'},
    convergenceRules: {'proof'},
  );
  void limit(int amount, {String? project, String? batch, String? parent}) {
    final a = db.proposeLimit(
      command: 'l${++serial}',
      owner: 'owner',
      reason: 'fixture',
      limit: n(amount),
      project: project,
      batch: batch,
      steps: batch == null ? {} : {batch == 'trial' ? 'plan' : 'requirements'},
      attempts: batch == null ? null : 1,
      expires: batch == null ? null : end,
      regenerationOf: parent,
    );
    auth.approved.add(a.digest);
    db.applyLimit(a);
  }

  BudgetPreview preview(
    OfflineMessage msg,
    String id, {
    String p = 'a',
    String batch = 'trial',
    String? trial,
    int amount = 20,
    bool independent = true,
  }) {
    final q = db.previewQuote(
      basis: basis,
      project: p,
      attempt: 'attempt-$id',
      route: msg.route,
      executionRevision: 1,
      wire: msg.bytes,
      limits: (input: amount, output: LiveProposalCodec.maxTokens, cache: 0),
      contextLimit: 1000,
      from: start,
      until: end,
    );
    auth.prices.add(q.quoteId);
    final v = db.previewBudget(
      q,
      command: 'send-$id',
      intent: id,
      batch: batch,
      step: msg.task.name,
      workspace: 'demo',
      permit: 'permit-$id',
      bindingDigest: 'source-S1',
      owner: 'owner',
      cap: n(amount),
      expires: auth.trustedUtc.add(const Duration(minutes: 1)),
      dispatch: DispatchGrant(
        member: msg.task.role,
        ownerEpoch: 1,
        action: ++serial,
        version: 1,
        dependencies: 'source-S1',
        trial: msg.task == MessageTask.plan ? trial ?? 'trial-$p' : null,
        independent: independent,
      ),
    );
    auth.approved.add(v.approval.digest);
    auth.grants.add(v.approval.digest);
    return v;
  }
}

Future<void> main(List<String> args) async {
  final dir = Directory(args.single);
  final auth = MessageFixture(await OfflineLoopback.bind());
  final server = HttpServer.listenOn(auth.receiver.listener);
  final db = OfflineLedger.create(dir, auth, {'a', 'b', 'c'});
  final budget = MessageBudget(auth, () => db);
  final limit = budget.limit, preview = budget.preview;
  limit(100);
  for (final p in db.projects.keys) {
    limit(80, project: p);
    limit(80, project: p, batch: 'trial');
  }
  final pm = db.previewMessage(MessageTask.plan);
  var count = 0;
  server.listen((req) async {
    final body = await req.fold<List<int>>(
      [],
      (buf, bytes) => buf..addAll(bytes),
    );
    stdout.writeln(
      jsonEncode({
        'requests': ++count,
        'method': req.method,
        'bytes': body,
        'registry': auth.raw,
        'approved': auth.approved.toList(),
        'prices': auth.prices.toList(),
      }),
    );
    await stdout.flush();
    await stdin.first;
    exit(71);
  });
  await db.sendMessage(preview(pm, 'crash'), pm);
  exit(72);
}
