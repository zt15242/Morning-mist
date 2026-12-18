// Run with the workspace's prebuilt SQLite native assets. No argument runs D7;
// --smoke exercises the identical paths with a smaller temporary ledger.
import 'dart:convert';
import 'dart:io';

import 'package:baocode/team_runtime/ledger_identity.dart';
import 'package:sqlite3/sqlite3.dart';

void check(bool ok, String label) {
  if (!ok) throw StateError(label);
}

final class _Synthetic
    implements OfflineHistoryAuthority, OfflineLedgerRegistry {
  _Synthetic(this.calls, this.projectCount);
  final int calls, projectCount;
  String? state;
  @override
  String? read() => state;
  @override
  void replace(String? expected, String next) {
    check(state == expected, 'CAS');
    state = next;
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
  String get budgetAuthorityId => 'D7-synthetic';
  @override
  String get budgetCurrency => 'USD';
  @override
  DateTime get trustedUtc => DateTime.utc(2026, 1, 15);
  @override
  bool authorizesBudget(String digest, String owner) => owner == 'synthetic';
  @override
  bool verifiesPricing(String digest) => digest.length == 64;
  @override
  bool verifiesBudgetEvidence(String digest) => digest.length == 64;
  final basis = PricingBasis(
    provider: 'offline',
    account: 'synthetic',
    contract: 'fixture',
    source: 'fixture',
    verifier: 'test',
    model: 'text',
    currency: 'USD',
    from: DateTime.utc(2026),
    until: DateTime.utc(2027),
    rates: (input: '1', output: '0', cache: '0'),
    tiers: {
      'base': ['1'],
    },
    fixed: '0',
    minimum: '0',
    failure: '0',
    failureFee: FailureFee.alternative,
    initialRules: {'cap'},
    convergenceRules: {'rule'},
  );
  @override
  Iterable<HistoricalCharge> history(String identity, String batch) sync* {
    for (var i = 0; i < calls; i++) {
      yield (
        basis: basis,
        project: 'p${i * projectCount ~/ calls}',
        attempt: 'a$i',
        batch: 'work',
        call: 'c$i',
        receipt: 'r$i',
        workspace: 'fixture',
        tier: 'base',
        at: trustedUtc,
        wire: 'payload-$i'.codeUnits,
        limits: (input: 20, output: 1, cache: 0),
        usage: (input: 8, output: 1, cache: 0),
        debits: [for (var j = 0; j < 8; j++) BigInt.from(8 - j % 2)],
      );
    }
  }
}

void main(List<String> args) {
  final small = args.contains('--smoke');
  final count = small ? 200 : 100000,
      projects = small ? 4 : 100,
      corrections = small ? 10 : 1000;
  final repeats = small ? 2 : 30, decisions = small ? 20 : 1000;
  final dir = Directory.systemTemp.createTempSync('ledger-d7-');
  final registry = _Synthetic(count, projects);
  late OfflineLedger host;
  final timer = Stopwatch()..start();
  void report(String what) => stdout.writeln(
    '$what ms=${timer.elapsedMilliseconds} peakMiB=${ProcessInfo.maxRss ~/ 1048576}',
  );
  final dbPath = '${dir.path}/ledger.db';
  void external(void Function(Database db) action) {
    final db = sqlite3.open(dbPath, mode: OpenMode.readWrite);
    try {
      action(db);
    } finally {
      db.close();
    }
  }

  void denied(void Function() action) {
    try {
      action();
    } on StateError {
      return;
    }
    throw StateError('Unexpected admission');
  }

  try {
    host = OfflineLedger.create(dir, registry, {
      for (var i = 0; i < projects; i++) 'p$i',
    });
    stdout.writeln(
      'Dart ${Platform.version}, ${Platform.operatingSystemVersion}, ${Platform.numberOfProcessors} logical cores, SQLite ${sqlite3.version}, WAL FULL, $projects projects $count calls',
    );
    final cap = BigInt.from(10 * count + 100);
    void grant(String? p, String? batch) => host.applyLimit(
      host.proposeLimit(
        command: 'limit-$p-$batch',
        owner: 'synthetic',
        reason: 'fixture',
        limit: cap,
        project: p,
        batch: batch,
        attempts: batch == null ? null : count + decisions + 1,
        steps: batch == null
            ? {}
            : {'next', for (var i = 0; i < decisions; i++) 'new$i'},
        expires: batch == null ? null : DateTime.utc(2027),
      ),
    );
    grant(null, null);
    grant('p0', null);
    grant('p0', 'work');
    timer.reset();
    host.postHistory('fixture');
    report(
      'postHistory: $count tickets, ${count * 9} facts including usage and revisions',
    );
    final expected = BigInt.from(count * 7 - corrections);
    check(host.pricing.held == BigInt.from(7 * count), 'bad baseline');
    timer.reset();
    check(host.saveSnapshot(), 'no snapshot');
    report('verified snapshot');
    timer.reset();
    host.postCorrections(
      host.pricing.positions.values.take(corrections).map((p) {
        final n = p.quote.attempt.substring(1);
        return host.debitFact(
          p.quote,
          call: 'c$n',
          version: 9,
          receipt: 'r$n',
          currency: 'USD',
          micros: BigInt.from(6),
        );
      }),
    );
    report('postCorrections $corrections');
    check(host.pricing.held == expected, 'bad tail');
    host.close();
    final times = <int>[];
    for (var i = 0; i < repeats; i++) {
      timer.reset();
      host = OfflineLedger.open(dir, registry);
      final elapsed = timer.elapsedMicroseconds;
      times.add(elapsed);
      check(
        host.replayedTail == corrections && host.pricing.held == expected,
        'bad incremental result',
      );
      if (i == 0 || (i + 1) % 5 == 0) report('open ${i + 1} lockUs=$elapsed');
      if (i < repeats - 1) host.close();
    }
    int p95(List<int> samples) =>
        (samples.toList()..sort())[(samples.length * 0.95).ceil() - 1];
    stdout.writeln('reopens us=$times p95Us=${p95(times)}');
    final q = host.previewQuote(
      basis: registry.basis,
      project: 'p0',
      attempt: 'next',
      route: 'offline',
      executionRevision: 1,
      wire: [1],
      limits: (input: 20, output: 1, cache: 0),
      contextLimit: 21,
      from: DateTime.utc(2026),
      until: DateTime.utc(2027),
    );
    BudgetPreview decide(int i) => host.previewBudget(
      q,
      command: 'candidate$i',
      intent: 'next',
      batch: 'work',
      step: 'next',
      workspace: 'fixture',
      permit: 'new',
      bindingDigest: 'fixture',
      owner: 'synthetic',
      cap: BigInt.from(i.isEven ? 20 : 19),
      expires: DateTime.utc(2026, 1, 16),
    );
    final steady = <int>[];
    for (var i = 0; i < decisions; i++) {
      timer.reset();
      final decision = decide(i);
      steady.add(timer.elapsedMicroseconds);
      check(
        decision.desktop.held == expected && decision.canReserve == i.isEven,
        'incorrect budget admission',
      );
    }
    stdout.writeln(
      'previewBudget $decisions lock p95Us=${p95(steady)} firstUs=${steady.first}',
    );
    final rejects = <int>[];
    for (var i = 0; i < decisions; i++) {
      final invalid = decide(i * 2 + 1);
      timer.reset();
      denied(() => host.reserveBudget(invalid));
      rejects.add(timer.elapsedMicroseconds);
    }
    stdout.writeln(
      'reserveBudget denied at single cap $decisions p95Us=${p95(rejects)}',
    );
    final incremental = {
      for (final e in host.pricing.positions.entries)
        e.key: (e.value.held, e.value.actual, e.value.u1, e.value.frozen),
    };
    host.close();
    timer.reset();
    host = OfflineLedger.rebuild(dir, registry);
    report('complete rebuild');
    check(
      host.replayedTail < 0 &&
          host.pricing.positions.length == count &&
          host.pricing.positions.entries.every(
            (e) =>
                incremental[e.key] ==
                (e.value.held, e.value.actual, e.value.u1, e.value.frozen),
          ) &&
          decide(0).desktop.held == expected,
      'full replay differs',
    );
    external(
      (db) => db.execute(
        "UPDATE ledger_view SET body='[]' WHERE kind='balance' AND id=(SELECT min(id) FROM ledger_view WHERE kind='balance')",
      ),
    );
    denied(() => decide(0));
    host.close();
    denied(() => OfflineLedger.open(dir, registry).close());
    timer.reset();
    denied(
      () => OfflineLedger.rebuild(
        dir,
        registry,
        stopRequested: () => small || timer.elapsedMilliseconds >= 40,
      ).close(),
    );
    report('stop requested at 40ms');
    host = OfflineLedger.rebuild(dir, registry);
    host.close();
    external((db) => db.execute("UPDATE ledger_snapshot SET body='broken'"));
    timer.reset();
    host = OfflineLedger.open(dir, registry);
    check(
      host.replayedTail < 0 && host.pricing.held == expected,
      'bad fallback',
    );
    report('corrupt snapshot full fallback including pricing');
    final commits = <int>[];
    for (var i = 0; i < decisions; i++) {
      final id = 'new$i';
      final quote = host.previewQuote(
        basis: registry.basis,
        project: 'p0',
        attempt: id,
        route: 'offline',
        executionRevision: 1,
        wire: id.codeUnits,
        limits: (input: 20, output: 1, cache: 0),
        contextLimit: 21,
        from: DateTime.utc(2026),
        until: DateTime.utc(2027),
      );
      final approved = host.previewBudget(
        quote,
        command: 'approve-$id',
        intent: id,
        batch: 'work',
        step: id,
        workspace: 'fixture',
        permit: 'permit-$id',
        bindingDigest: 'fixture-$id',
        owner: 'synthetic',
        cap: BigInt.from(20),
        expires: DateTime.utc(2026, 1, 16),
      );
      timer.reset();
      host.reserveBudget(approved);
      commits.add(timer.elapsedMicroseconds);
    }
    stdout.writeln(
      'reserveBudget committed $decisions including projection and mirror p95Us=${p95(commits)}',
    );
    host.close();
    host = OfflineLedger.rebuild(dir, registry);
    check(
      host.budgetPosition('new0').desktop.held ==
          expected + BigInt.from(20 * decisions),
      'incremental commit mismatch',
    );
    host.close();
    external((db) => db.execute('DELETE FROM entry WHERE seq=30'));
    denied(() => OfflineLedger.open(dir, registry).close());
    denied(() => OfflineLedger.rebuild(dir, registry).close());
    stdout.writeln(
      jsonEncode({
        'coldUs': times.first,
        'openP95Us': p95(times),
        'decisionP95Us': p95(steady),
        'rejectP95Us': p95(rejects),
        'commitP95Us': p95(commits),
        'peakRss': ProcessInfo.maxRss,
        'integrity': 'passed',
      }),
    );
  } finally {
    try {
      host.close();
    } finally {
      dir.deleteSync(recursive: true);
    }
  }
}
