import 'dart:convert';
import 'dart:io';

import 'package:baocode/team_runtime/project_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  late Directory root;
  late File file;
  late RebateRuntime host;
  late List<String> inputs;
  RebateRuntime open({int failed = 0, bool safe = true}) => RebateRuntime.open(
    file,
    failedRepairs: failed,
    canPause: safe,
    observeInput: inputs.add,
  );
  setUp(() {
    root = Directory.systemTemp.createTempSync('rebate-r5-');
    file = File('${root.path}/sample.db');
    inputs = [];
  });
  tearDown(() {
    host.close();
    root.deleteSync(recursive: true);
  });
  RebateView view() => host.snapshot();
  Future<void> act(RebateAction action, {String reason = ''}) async {
    final before = view();
    expect(before.action, action);
    await host.apply(before, reason: reason);
  }

  void twice() {
    final before = view();
    final n = inputs.length;
    for (var i = 0; i < 2; i++) {
      host.close();
      host = open();
      final now = view();
      expect(now.action, before.action);
      expect(now.sequence, before.sequence);
      expect(now.fingerprint, before.fingerprint);
      expect(now.questions, before.questions);
      expect(now.failed, before.failed);
      expect(now.reserved, before.reserved);
      expect(inputs, hasLength(n));
    }
  }

  Future<void> start() async {
    await act(RebateAction.propose);
    await act(RebateAction.activate);
  }

  Future<void> transfer() async {
    await act(RebateAction.review);
    expect(view().failed, 0);
    expect(view().reserved, 1);
    twice();
    final n = inputs.length;
    await act(RebateAction.takeOver);
    expect(view().epoch, 2);
    expect(view().reserved, 0);
    twice();
    expect(view().calls.last['action_state'], 'cancelled');
    expect(view().calls.last['id'], isNull);
    await act(RebateAction.handBack);
    expect(view().epoch, 3);
    expect(inputs, hasLength(n));
  }

  test('local fixed inputs, two reopens per checkpoint, exact evidence, one decision and one signature', () async {
    host = open();
    await start();
    twice();
    expect(view().questions, {'D-01@1', 'D-02'});
    expect(inputs, hasLength(2));
    final observer = open();
    try {
      expect(observer.snapshot().readOnly, isTrue);
      await expectLater(observer.apply(observer.snapshot()), throwsStateError);
    } finally {
      observer.close();
    }
    final old = view();
    final operation = host.apply(old);
    await expectLater(host.apply(old), throwsStateError);
    await operation;
    twice();
    await expectLater(host.apply(old), throwsStateError);
    expect(view().questions, {'D-02'});
    expect(view().waits.where((e) => e['resolved'] == null), hasLength(2));
    expect(view().records.where((e) => e['kind'] == 'yieldSeat'), hasLength(1));
    final prompt = inputs.singleWhere(
      (t) => jsonDecode(t)['step'] == 'expectation',
    );
    for (final secret in [
      '2600',
      '2,600',
      '3,600',
      '0.02',
      '0.01',
      'S01',
      'S02',
      'actual',
      'perPayment',
      'candidate',
      '逐笔',
    ]) {
      expect(prompt, isNot(contains(secret)));
    }
    expect(
      jsonDecode(prompt)['sources'],
      jsonDecode(
        inputs.singleWhere((t) => jsonDecode(t)['step'] == 'candidate'),
      )['sources'],
    );
    final seal = view().artifacts.singleWhere(
      (e) => e['task'] == TeamStep.expectation.task,
    );
    final results = jsonDecode((seal['body'] as Map)['expected'] as String);
    expect(results['阶梯'], startsWith('2600.00'));
    expect(results['同季退款'], startsWith('2000.00'));
    expect(results['舍入'], startsWith('0.01'));
    expect(results['上界'], endsWith('超档 1 分'));
    await transfer();
    expect(
      view().waits.singleWhere((w) => w['resolved'] == null)['task'],
      'rebate.crossQuarter',
    );
    expect(view().records.last['detail'], contains('0.02 元，预期 0.01 元'));
    await act(RebateAction.repair);
    twice();
    await act(RebateAction.review);
    await act(RebateAction.summarize);
    twice();
    final forSign = view();
    await expectLater(host.apply(forSign), throwsStateError);
    await act(RebateAction.sign, reason: '确认以上样例');
    twice();
    await expectLater(host.apply(forSign, reason: '再签'), throwsStateError);
    expect(view().action, RebateAction.signed);
    expect(view().questions, {'D-02'});
    expect(view().records.last['subject'], forSign.fingerprint);
    expect(view().records.last['detail'], contains('确认以上样例'));
    expect(view().calls.where((c) => c['id'] != null), hasLength(8));
    expect(inputs, hasLength(8));
    expect(view().spent, 0);
    expect(view().reserved, 0);
    final reviews = view().artifacts.where(
      (a) => a['task'] == TeamStep.review.task,
    );
    expect(reviews.map((e) => (e['body'] as Map)['seal']), [
      seal['digest'],
      seal['digest'],
    ]);
    expect(reviews.map((e) => (e['body'] as Map)['passed']), [false, true]);
    final db = sqlite3.open(file.path);
    try {
      final call = view().calls.last['id'] as String;
      final store = ProjectStore.open(file, 'bao.rebate.local.v1');
      try {
        final gate = StartGate(store, _Never());
        gate.settle(call, cost: 0);
        expect(() => gate.settle(call, cost: 1), throwsStateError);
      } finally {
        store.close();
      }
      expect(view().sequence, forSign.sequence + 1);
      expect(view().artifacts, hasLength(8));
      db.execute(
        "UPDATE team_artifact SET epoch=2 WHERE task='team.candidate' AND version=2",
      );
      expect(view, throwsStateError);
    } finally {
      db.close();
    }
  });
  test('unsafe wait escalates; two failures require a reason and bounded extra round without clearing history', () async {
    host = open(failed: 2, safe: false);
    await start();
    await act(RebateAction.decide);
    twice();
    expect(view().questions, {'D-02', 'waitCycle'});
    expect(inputs, hasLength(4));
    expect(view().records.last['detail'], contains('QA 等实施'));
    await act(RebateAction.defer, reason: '单独跟进跨季字段');
    expect(view().questions, {'D-02'});
    await transfer();
    for (var n = 1; n <= 2; n++) {
      await act(RebateAction.repair);
      await act(RebateAction.review);
      twice();
      expect(view().failed, n);
    }
    expect(view().reserved, 0);
    final blocked = view();
    expect(blocked.action, RebateAction.grant);
    await expectLater(host.apply(blocked), throwsStateError);
    expect(inputs, hasLength(9));
    await act(RebateAction.grant, reason: '核对修订后舍入');
    twice();
    await expectLater(host.apply(blocked, reason: 'again'), throwsStateError);
    expect(view().failed, 2);
    expect(view().limit, 3);
    await act(RebateAction.repair);
    await act(RebateAction.review);
    expect(view().action, RebateAction.summarize);
  });
  test('terminal seal retries registration across two restarts without another request', () async {
    host = open();
    await start();
    final db = sqlite3.open(file.path);
    try {
      db.execute(
        "CREATE TRIGGER deny_seal BEFORE INSERT ON team_artifact WHEN NEW.task='team.expectation' BEGIN SELECT RAISE(ABORT,'temporary'); END",
      );
      await expectLater(host.apply(view()), throwsA(isA<SqliteException>()));
      expect(view().action, RebateAction.prepare);
      expect(view().pending, isEmpty);
      expect(view().reserved, 0);
      expect(inputs, hasLength(4));
      expect(
        db.select("SELECT * FROM team_delivery WHERE state='pending'"),
        hasLength(1),
      );
      db.execute('DROP TRIGGER deny_seal');
    } finally {
      db.close();
    }
    twice();
    await act(RebateAction.prepare);
    twice();
    expect(view().action, RebateAction.review);
    expect(
      view().artifacts.where((a) => a['task'] == 'team.expectation'),
      hasLength(1),
    );
    expect(view().calls, hasLength(4));
    expect(inputs, hasLength(4));
    await transfer();
    await act(RebateAction.repair);
    await act(RebateAction.review);
    await act(RebateAction.summarize);
    await act(RebateAction.sign, reason: 'recovered');
    expect(view().action, RebateAction.signed);
    expect(inputs, hasLength(8));
  });

  test('missing database is never silently recreated with a marker or managed content', () async {
    host = open();
    await start();
    final before = view();
    host.close();
    final backup = file.renameSync('${file.path}.backup');
    final managed = Directory('${file.path}.team');
    final copy = managed.renameSync('${file.path}.saved');
    expect(open, throwsStateError);
    expect(file.existsSync(), isFalse);
    copy.renameSync(managed.path);
    File('${file.path}.lock').deleteSync();
    expect(open, throwsStateError);
    expect(file.existsSync(), isFalse);
    backup.renameSync(file.path);
    host = open();
    expect(view().fingerprint, before.fingerprint);
    expect(view().questions, {'D-01@1', 'D-02'});
    expect(inputs, hasLength(2));
    await act(RebateAction.decide);
    expect(view().action, RebateAction.review);
  });

  for (final missing in [false, true]) {
    test('v4 settled proposal migration, missing reply = $missing', () async {
      host = open();
      await start();
      await act(RebateAction.decide);
      final before = view();
      host.close();
      final db = sqlite3.open(file.path);
      try {
        db.execute(
          'DROP TABLE team_delivery; DROP TABLE team_attempt; PRAGMA user_version=4;',
        );
        if (missing) {
          db.execute("DELETE FROM team_artifact WHERE task='team.expectation'");
        }
      } finally {
        db.close();
      }
      host = open();
      twice();
      if (missing) {
        expect(view().action, RebateAction.reconcile);
        await expectLater(host.apply(view()), throwsStateError);
        expect(inputs, hasLength(4));
      } else {
        expect(view().fingerprint, before.fingerprint);
        await transfer();
        await act(RebateAction.repair);
        await act(RebateAction.review);
        await act(RebateAction.summarize);
        await act(RebateAction.sign, reason: 'migrated');
        expect(inputs, hasLength(8));
      }
    });
  }

  test('lost terminal reply stays pending, never reissued on reopen', () async {
    host = RebateRuntime.open(
      file,
      observeInput: (_) => throw StateError('lost'),
    );
    await expectLater(host.apply(view()), throwsStateError);
    twice();
    expect(view().action, RebateAction.reconcile);
    expect(view().pending.single.state, 'starting');
    expect(view().reserved, 1);
    await expectLater(host.apply(view()), throwsStateError);
    expect(inputs, isEmpty);
  });
}

final class _Never implements TeamExecutor {
  @override
  void requestStop(String id) => throw StateError('unexpected stop');
  @override
  StartEvidence start(String id, QueuedAction action) =>
      throw StateError('unexpected call');
}
