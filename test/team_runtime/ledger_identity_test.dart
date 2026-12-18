import 'dart:convert';
import 'dart:io';

import 'package:baocode/team_runtime/ledger_identity.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

// This authority survives host restarts, independently of the workspace. Only
// test code can issue synthetic approvals or inject lost acknowledgements.
final class _Registry implements OfflineLedgerRegistry {
  String? value;
  bool unavailable = false;
  int writes = 0;
  int? failAt;
  bool afterWrite = false;
  (String, String)? migration;
  final approvals = <String, ReviewAuthority>{};
  final synced = <String, String>{};
  final anchors = <String, String>{};

  @override
  String? read() {
    if (unavailable) throw StateError('Registry unavailable');
    return value;
  }

  @override
  void replace(String? expected, String next) {
    if (read() != expected) throw StateError('Stale update');
    final fail = ++writes == failAt;
    if (!fail || afterWrite) value = next;
    if (fail) throw StateError('Interrupted registry write');
  }

  @override
  String fileIdentity(File file) {
    // Real device and inode for initial registration and replacement tests.
    final stat = Process.runSync('stat', [
      if (Platform.isMacOS) ...['-f', '%d:%i'] else ...['-c', '%d:%i'],
      file.path,
    ]);
    if (stat.exitCode != 0) throw StateError('Cannot attest file');
    return stat.stdout.toString().trim();
  }

  @override
  bool permitsMigration(String sourceRegistration, String destination) =>
      migration == (sourceRegistration, destination);
  @override
  bool confirmsSync(String preparation, String proof) =>
      synced[preparation] == proof;
  @override
  ReviewAuthority? approvalFor(String digest) => approvals[digest];
  ReviewDecision sign(ReviewDecision decision) {
    approvals[decision.digest] = decision.reviewer;
    return decision;
  }
}

const _reviewer = (
  subject: 'finance-1',
  role: ReviewRole.finance,
  domain: 'billing',
  version: 1,
);

LedgerDispute _case(
  String id, {
  String project = 'p',
  String? basis,
  String? target,
}) => LedgerDispute(
  id: id,
  project: project,
  domain: 'billing',
  basis: basis ?? 'basis-$id',
  quote: 'quote-$id',
  proof: 'proof-$id',
  intent: 'intent-$id',
  call: 'call-$id',
  freezeReason: 'ownership',
  target: (version: 2, digest: target ?? 'receipt-$id'),
  replacement: (version: 3, digest: 'replacement-$id'),
  submitter: 'owner',
  originalAuthor: 'author',
  held: BigInt.from(86),
  afterExclusion: BigInt.from(39),
  disputed: BigInt.from(300),
);

ReviewDecision _proposal(
  OfflineLedger host, {
  String id = 'd',
  String target = 'a',
  ReviewAuthority reviewer = _reviewer,
  int minutes = 5,
}) => host.propose(
  id: id,
  target: target,
  reviewer: reviewer,
  reason: 'Verified unrelated',
  expires: DateTime.now().add(Duration(minutes: minutes)),
);

ReviewDecision _change(
  ReviewDecision d, {
  String? identity,
  String? scope,
  ReviewAuthority? reviewer,
  String? reason,
}) => ReviewDecision(
  id: d.id,
  identity: identity ?? d.identity,
  target: d.target,
  scope: scope ?? d.scope,
  auditHead: d.auditHead,
  reviewer: reviewer ?? d.reviewer,
  reason: reason ?? d.reason,
  expiresUtcMs: d.expiresUtcMs,
);

void main() {
  late Directory temp, root;
  late _Registry registry;
  late OfflineLedger host;
  Directory directory(String name) =>
      Directory('${temp.path}/$name')..createSync();
  File file(String name) => File('${root.path}/$name');
  void reopen() {
    host.close();
    host = OfflineLedger.open(root, registry);
  }

  void frozen() => expect(host.reviewPosition, (
    held: BigInt.from(86),
    disputed: BigInt.from(300),
    consumed: 0,
    frozen: true,
  ));
  void released() => expect(host.reviewPosition, (
    held: BigInt.from(39),
    disputed: BigInt.zero,
    consumed: 1,
    frozen: false,
  ));
  setUp(() {
    temp = Directory.systemTemp.createTempSync('r7a1-');
    root = directory('source');
    registry = _Registry();
    host = OfflineLedger.create(root, registry, {'p', 'q'});
  });
  tearDown(() {
    host.close();
    temp.deleteSync(recursive: true);
  });

  test(
    'C1: equal business records, independent desktop and project databases',
    () {
      final other = _Registry();
      final a = OfflineLedger.create(directory('A'), other, {'q', 'p'});
      addTearDown(a.close);
      a.recordDispute(_case('a'));
      host.recordDispute(_case('a'));
      expect(a.reviewPosition, host.reviewPosition);
      final foreign = other.sign(_proposal(a));
      registry.sign(foreign); // Even a recognized signer cannot transfer scope.
      expect(() => host.consume(foreign), throwsStateError);
      frozen();
      final local = registry.sign(_proposal(host));
      final seq = host.consume(local);
      released();
      reopen();
      registry.approvals.clear();
      expect(host.consume(local), seq);
      expect(() => host.consume(foreign), throwsStateError);
      expect(
        () => host.consume(_change(local, reason: 'different')),
        throwsStateError,
      );
      released();
      host.recordDispute(_case('new', basis: 'basis-a'));
      expect(host.consume(local), seq);
      expect(host.reviewPosition, (
        held: BigInt.from(125),
        disputed: BigInt.from(300),
        consumed: 1,
        frozen: true,
      ));
    },
  );

  test('C1: individual mode, desktop, ledger, epoch and project substitutions fail', () {
    host.recordDispute(_case('a'));
    final d = _proposal(host);
    for (var i = 0; i < 5; i++) {
      final parts = jsonDecode(d.identity) as List;
      if (i == 4) {
        parts[4]['p'] = 'other';
      } else {
        parts[i] = i == 3 ? 2 : 'live';
      }
      final changed = registry.sign(_change(d, identity: jsonEncode(parts)));
      expect(() => host.consume(changed), throwsStateError);
    }
    final wrongEvidence = registry.sign(
      _change(d, scope: d.scope.replaceAll('receipt-a', 'receipt-b')),
    );
    expect(() => host.consume(wrongEvidence), throwsStateError);
    frozen();
  });

  test(
    'C1: no role strings, self-review, revoked, expired or altered signatures',
    () {
      host.recordDispute(_case('a'));
      for (final who in ['owner', 'author']) {
        expect(
          () => _proposal(
            host,
            reviewer: (
              subject: who,
              role: ReviewRole.technical,
              domain: 'billing',
              version: 1,
            ),
          ),
          throwsStateError,
        );
      }
      expect(
        () => _proposal(
          host,
          reviewer: (
            subject: 'r',
            role: ReviewRole.finance,
            domain: 'else',
            version: 1,
          ),
        ),
        throwsStateError,
      );
      final d = _proposal(host);
      expect(() => host.consume(d), throwsStateError);
      registry.sign(d);
      expect(
        () => host.consume(_change(d, reason: 'changed')),
        throwsStateError,
      );
      expect(
        () => host.consume(
          _change(
            d,
            reviewer: (
              subject: 'QA',
              role: ReviewRole.technical,
              domain: 'billing',
              version: 1,
            ),
          ),
        ),
        throwsStateError,
      );
      registry.approvals[d.digest] = (
        subject: 'finance-1',
        role: ReviewRole.finance,
        domain: 'billing',
        version: 2,
      );
      expect(() => host.consume(d), throwsStateError);
      registry.approvals.clear();
      expect(() => host.consume(d), throwsStateError);
      expect(
        () => host.consume(registry.sign(_proposal(host, minutes: -1))),
        throwsStateError,
      );
      frozen();
    },
  );

  test('D6: unrelated posting survives, concurrent reviews release once', () {
    host.recordDispute(_case('a'));
    final d = registry.sign(_proposal(host));
    final second = registry.sign(_proposal(host, id: 'second'));
    host.recordDispute(_case('b', project: 'q'));
    host.consume(d);
    expect(() => host.consume(second), throwsStateError);
    expect(host.reviewPosition, (
      held: BigInt.from(125),
      disputed: BigInt.from(300),
      consumed: 1,
      frozen: true,
    ));
  });

  test('D6: replacement used as another target invalidates the old scope', () {
    host.recordDispute(_case('a'));
    final d = registry.sign(_proposal(host));
    host.recordDispute(_case('b', project: 'q', target: 'replacement-a'));
    expect(() => host.consume(d), throwsStateError);
    expect(host.reviewPosition.consumed, 0);
  });

  test(
    'D1: staged write acknowledged too late cannot imply a local commit',
    () {
      host.recordDispute(_case('a'));
      final d = registry.sign(_proposal(host));
      registry.failAt = registry.writes + 1;
      registry.afterWrite = true;
      expect(() => host.consume(d), throwsStateError);
      expect(() => host.reviewPosition, throwsStateError);
      host.close();
      expect(() => OfflineLedger.open(root, registry), throwsStateError);
      expect(() => OfflineLedger.open(root, registry), throwsStateError);
    },
  );

  test(
    'D1: lost activation acknowledgement retires the source exactly once',
    () {
      host.recordDispute(_case('a'));
      final target = directory('target');
      registry.migration = (registry.value!, target.resolveSymbolicLinksSync());
      registry.failAt = registry.writes + 1;
      registry.afterWrite = true;
      expect(() => host.migrate(target), throwsStateError);
      expect(() => host.reviewPosition, throwsStateError);
      host.close();
      expect(() => OfflineLedger.open(root, registry), throwsStateError);
      root = target;
      reopen();
      expect(host.recoveryEpoch, 2);
      frozen();
    },
  );

  test('D1: missing project cannot be recreated from desktop history', () {
    final project = file('project-${host.projects['p']}.db');
    host.close();
    project.deleteSync();
    expect(() => OfflineLedger.open(root, registry), throwsStateError);
    expect(project.existsSync(), isFalse);
  });

  test('D6: newly related project invalidates previously signed scope', () {
    host.recordDispute(_case('a'));
    final d = registry.sign(_proposal(host));
    host.recordDispute(_case('b', project: 'q', basis: 'basis-a'));
    expect(() => host.consume(d), throwsStateError);
    expect(host.reviewPosition.consumed, 0);
  });

  test(
    'D1: single owner, stable identity, new boot, no second initialization',
    () {
      final identity = (
        host.desktopId,
        host.ledgerId,
        host.projects['p'],
        host.recoveryEpoch,
      );
      final boot = host.bootId;
      final generation = host.hostGeneration;
      expect(() => OfflineLedger.open(root, registry), throwsStateError);
      expect(
        () => OfflineLedger.create(directory('another'), registry, {'p'}),
        throwsStateError,
      );
      reopen();
      expect((
        host.desktopId,
        host.ledgerId,
        host.projects['p'],
        host.recoveryEpoch,
      ), identity);
      expect(host.bootId, isNot(boot));
      expect(host.hostGeneration, generation + 1);
      registry.unavailable = true;
      expect(() => host.reviewPosition, throwsStateError);
    },
  );

  test('C7/D1: copied directory, missing registration and existing data fail closed', () {
    host.close();
    final clone = directory('clone');
    for (final f in root.listSync().whereType<File>()) {
      f.copySync('${clone.path}/${f.uri.pathSegments.last}');
    }
    expect(() => OfflineLedger.open(clone, registry), throwsStateError);
    expect(() => OfflineLedger.open(clone, _Registry()), throwsStateError);
    expect(
      () => OfflineLedger.create(clone, _Registry(), {'p'}),
      throwsStateError,
    );
    registry.value = null;
    expect(() => OfflineLedger.open(root, registry), throwsStateError);
    expect(() => OfflineLedger.create(root, registry, {'p'}), throwsStateError);
  });

  for (final name in ['owner.db', 'ledger.db', 'project']) {
    test('D1: same-path copy cannot replace $name', () {
      final f = file(
        name == 'project' ? 'project-${host.projects['p']}.db' : name,
      );
      host.close();
      f.copySync('${f.path}.copy').renameSync(f.path);
      expect(() => OfflineLedger.open(root, registry), throwsStateError);
    });
  }

  test(
    'D1: coordinated in-place rollback of both databases fails checkpoint',
    () {
      final project = file('project-${host.projects['p']}.db');
      final desktop = file('ledger.db');
      host.close();
      final old = {
        for (final f in [project, desktop]) f: f.readAsBytesSync(),
      };
      reopen();
      host.recordDispute(_case('a'));
      host.close();
      old.forEach((file, bytes) => file.writeAsBytesSync(bytes, flush: true));
      expect(() => OfflineLedger.open(root, registry), throwsStateError);
    },
  );

  test('D1: retired source, new generation, old authority rejected, history carried', () {
    host.recordDispute(_case('a'));
    host.consume(registry.sign(_proposal(host)));
    host.recordDispute(_case('b'));
    final d = registry.sign(_proposal(host, id: 'unused', target: 'b'));
    final target = directory('target');
    final old = host;
    final position = old.reviewPosition;
    expect(() => host.migrate(target), throwsStateError);
    registry.migration = (registry.value!, target.resolveSymbolicLinksSync());
    host = old.migrate(target);
    expect(() => old.reviewPosition, throwsStateError);
    expect(() => OfflineLedger.open(root, registry), throwsStateError);
    root = target;
    reopen();
    expect(host.recoveryEpoch, old.recoveryEpoch + 1);
    expect(host.ledgerId, isNot(old.ledgerId));
    expect(host.projects['p'], isNot(old.projects['p']));
    expect(() => host.consume(d), throwsStateError);
    expect(host.reviewPosition, position);
  });

  test('D1: interrupted migration cannot activate a second host', () {
    final target = directory('target');
    registry.migration = (registry.value!, target.resolveSymbolicLinksSync());
    registry.failAt = registry.writes + 1;
    expect(() => host.migrate(target), throwsStateError);
    expect(() => OfflineLedger.open(target, registry), throwsStateError);
    reopen();
    expect(host.recoveryEpoch, 1);
  });

  test('D1/D3: both bound snapshots restored after simulated handoff remain uncertain', () {
    host.recordDispute(_case('a'));
    final d = registry.sign(_proposal(host));
    final marker = host.markPreparing('p', 'i', 'binding');
    final files = [file('ledger.db'), file('project-${host.projects['p']}.db')];
    host.close();
    for (final f in files) {
      final snapshot = f.readAsBytesSync();
      final db = sqlite3.open(f.path, mode: OpenMode.readWrite);
      try {
        db.execute(
          "INSERT INTO entry VALUES(3,'consumed','i','simulated A/B','p')",
        );
      } finally {
        db.close();
      }
      f.writeAsBytesSync(snapshot, flush: true);
    }
    for (var i = 0; i < 2; i++) {
      reopen();
      expect(host.possiblySent, marker);
      expect(() => host.markPreparing('p', 'i2', 'binding'), throwsStateError);
      expect(() => host.confirmSync(marker, 'not sent'), throwsStateError);
      expect(() => host.consume(d), throwsStateError);
      frozen();
    }
    registry.synced[marker] = 'proof';
    host.confirmSync(marker, 'proof');
    expect(host.possiblySent, isNull);
    expect(() => host.markPreparing('p', 'i', 'binding'), throwsStateError);
    final later = host.markPreparing('p', 'next', 'binding');
    host.confirmSync(marker, 'proof');
    expect(host.possiblySent, later);
  });

  test(
    'D1: failed marker acknowledgement conservatively survives migration',
    () {
      registry.failAt = registry.writes + 3;
      registry.afterWrite = true;
      expect(() => host.markPreparing('p', 'i', 'binding'), throwsStateError);
      reopen();
      final marker = host.possiblySent;
      expect(marker, isNotNull);
      final target = directory('target');
      registry.migration = (registry.value!, target.resolveSymbolicLinksSync());
      host = host.migrate(target);
      expect(host.possiblySent, marker);
      expect(() => host.markPreparing('p', 'i2', 'binding'), throwsStateError);
    },
  );

  test(
    'D1: missing registry precommit rolls back review; no partial release',
    () {
      host.recordDispute(_case('a'));
      final d = registry.sign(_proposal(host));
      registry.failAt = registry.writes + 1;
      expect(() => host.consume(d), throwsStateError);
      reopen();
      frozen();
    },
  );

  test('D1: desktop commit without checkpoint confirmation is fenced until verified', () {
    host.recordDispute(_case('a'));
    final d = registry.sign(_proposal(host));
    registry.failAt = registry.writes + 2;
    expect(() => host.consume(d), throwsStateError);
    expect(() => host.reviewPosition, throwsStateError);
    reopen();
    released();
    expect(host.consume(d), 2);
    released();
  });

  test(
    'D1: sync confirmed before marker clear; interrupted clear is retryable',
    () {
      final marker = host.markPreparing('p', 'i', 'binding');
      registry.synced[marker] = 'proof';
      registry.failAt = registry.writes + 3;
      expect(() => host.confirmSync(marker, 'proof'), throwsStateError);
      reopen();
      expect(host.possiblySent, marker);
      expect(() => host.confirmSync(marker, 'wrong'), throwsStateError);
      host.confirmSync(marker, 'proof');
      reopen();
      expect(host.possiblySent, isNull);
    },
  );
}
