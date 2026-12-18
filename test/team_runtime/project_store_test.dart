import 'dart:io';
import 'dart:isolate';

import 'package:baocode/team_runtime/project_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

import 'crash_process.dart';

const ref = (task: 'T05', revision: 1, epoch: 1);
CommandId cmd(String id) => (actor: 'desktop', id: id);

Receipt queue(
  ProjectStore store,
  String id, {
  String digest = 'request-1',
  TaskRef target = ref,
  int units = 37,
}) => store.enqueue(
  cmd(id),
  target,
  run: 'run-1',
  ordinal: 1,
  requestDigest: digest,
  reservedUnits: units,
);

Matcher failure(String code) =>
    throwsA(isA<StateError>().having((e) => e.message, 'reason', code));

Future<Receipt> submit(String path, SendPort ready, int i) async {
  final store = ProjectStore.open(File(path), 'rebate');
  final start = ReceivePort();
  try {
    ready.send(start.sendPort);
    await start.first;
    return queue(store, 'request-${i % 4}');
  } finally {
    start.close();
    store.close();
  }
}

// Keep the closure outside main so it cannot capture the fixture's FFI handle.
Future<Receipt> startWorker(String path, SendPort port, int index) =>
    Isolate.run(() => submit(path, port, index));

void main() {
  late Directory root;
  late File file;
  late ProjectStore store;
  setUp(() {
    root = Directory.systemTemp.createTempSync('team-store-');
    file = File('${root.path}/team.db');
    store = ProjectStore.create(file, 'rebate');
    store.createTask(
      cmd('create'),
      ref.task,
      owner: 'BA',
      inputDigest: 'source-1',
    );
  });
  tearDown(() {
    store.close();
    root.deleteSync(recursive: true);
  });
  void reopen() {
    store.close();
    store = ProjectStore.open(file, 'rebate');
  }

  test(
    'abrupt writer exit preserves committed state but not a partial command',
    () async {
      final result = await runCrashProbe([
        'test/team_runtime/crash_writer.dart',
        file.absolute.path,
      ]);
      expect(result.exitCode, 77, reason: '${result.stdout}\n${result.stderr}');
      for (var i = 0; i < 2; i++) {
        reopen();
        final state = store.snapshot(ref.task);
        expect(state.target.epoch, 2);
        expect(state.owner, 'QA');
        expect(state.questions, {'D-01'});
        expect(state.failures, {'F-01': 1});
        expect(state.reservedUnits, 37);
        expect(store.ready(), isEmpty);
        expect(queue(store, 'queued', target: state.target).sequence, 3);
      }
      store.answer(
        cmd('answer'),
        store.snapshot(ref.task).target,
        'D-01',
        'confirmed',
      );
      expect(store.ready().single.target.epoch, 2);
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );

  test(
    'eight concurrent submissions share one durable action and reservation',
    () async {
      final ready = ReceivePort();
      final port = ready.sendPort;
      final path = file.path;
      final jobs = Future.wait([
        for (var i = 0; i < 8; i++) startWorker(path, port, i),
      ]);
      try {
        final participants = await ready
            .take(8)
            .toList()
            .timeout(const Duration(seconds: 10));
        for (final p in participants.cast<SendPort>()) {
          p.send(true);
        }
        final receipts = await jobs;
        expect(receipts.toSet(), hasLength(1));
        reopen();
        expect(queue(store, 'request-0'), receipts.first);
        expect(store.ready().single.key, receipts.first.dispatchKey);
        expect(store.ready().single.inputDigest, 'source-1');
        expect(store.snapshot(ref.task).reservedUnits, 37);
        expect(store.snapshot(ref.task).sequence, 2);
      } finally {
        ready.close();
      }
    },
  );

  test('neither command nor dispatch identity can change payload', () {
    final first = queue(store, '1');
    expect(() => queue(store, '1', digest: 'other'), failure('KEY_CONFLICT'));
    expect(() => queue(store, '2', digest: 'other'), failure('KEY_CONFLICT'));
    expect(() => queue(store, '2', units: 12), failure('KEY_CONFLICT'));
    expect(() => store.ask(cmd('1'), ref, 'D-01'), failure('KEY_CONFLICT'));
    expect(queue(store, '2'), first);
    expect(store.snapshot(ref.task).sequence, 2);
  });

  test('a failed receipt rolls back its action, event and reservation', () {
    final db = sqlite3.open(file.path);
    try {
      db.execute(
        "CREATE TRIGGER fail BEFORE INSERT ON command_receipt BEGIN SELECT RAISE(ABORT,'fault'); END",
      );
      expect(() => queue(store, '1'), throwsA(isA<SqliteException>()));
      db.execute('DROP TRIGGER fail');
    } finally {
      db.close();
    }
    reopen();
    expect(store.ready(), isEmpty);
    expect(store.snapshot(ref.task).reservedUnits, 0);
    expect(store.snapshot(ref.task).sequence, 1);
    expect(queue(store, '1').sequence, 2);
  });

  test(
    'unanswered questions survive recovery and only matching decisions unblock',
    () {
      final receipt = queue(store, '1');
      store.ask(cmd('2'), ref, 'D-01');
      store.ask(cmd('3'), ref, 'D-02');
      reopen();
      expect(store.ready(), isEmpty);
      expect(store.snapshot(ref.task).questions, {'D-01', 'D-02'});
      store.answer(cmd('4'), ref, 'D-01', 'decision-1');
      expect(
        () => store.answer(cmd('5'), ref, 'D-01', 'changed'),
        failure('STALE_TARGET'),
      );
      reopen();
      expect(store.ready(), isEmpty);
      expect(store.snapshot(ref.task).questions, {'D-02'});
      final answer = store.answer(cmd('6'), ref, 'D-02', 'decision-2');
      expect(store.answer(cmd('6'), ref, 'D-02', 'decision-2'), answer);
      expect(store.ready().single.key, receipt.dispatchKey);
    },
  );

  test('ownership change cancels old reservation without reviving replays', () {
    final first = queue(store, '1');
    final moved = store.reassign(cmd('2'), ref, 'human');
    reopen();
    expect(store.reassign(cmd('2'), ref, 'human'), moved);
    expect(queue(store, '1'), first);
    expect(() => queue(store, '3'), failure('STALE_TARGET'));
    expect(
      () => store.reassign(cmd('4'), ref, 'other'),
      failure('STALE_TARGET'),
    );
    expect(store.ready(), isEmpty);
    final state = store.snapshot(ref.task);
    expect(state.owner, 'human');
    expect(state.target.epoch, 2);
    expect(state.reservedUnits, 0);
    final next = queue(store, '5', target: state.target);
    expect(next.dispatchKey, isNot(first.dispatchKey));
    expect(store.ready().single.target, state.target);
  });

  test('failed retests deduplicate per defect, block after two and survive reassignment', () {
    queue(store, '1');
    final result = store.failedRetest(cmd('2'), ref, 'F-01', 'review-1');
    expect(store.failedRetest(cmd('3'), ref, 'F-01', 'review-1'), result);
    store.failedRetest(cmd('4'), ref, 'F-02', 'review-2');
    expect(store.ready(), hasLength(1));
    store.failedRetest(cmd('5'), ref, 'F-01', 'review-3');
    expect(store.ready(), isEmpty);
    expect(store.snapshot(ref.task).reservedUnits, 0);
    store.reassign(cmd('6'), ref, 'other');
    reopen();
    final state = store.snapshot(ref.task);
    expect(state.failures, {'F-01': 2, 'F-02': 1});
    expect(() => queue(store, '7', target: state.target), failure('BLOCKED'));
  });

  test('recovery never creates a missing project or opens the wrong one', () {
    final missing = File('${root.path}/missing.db');
    expect(
      () => ProjectStore.open(missing, 'rebate'),
      throwsA(isA<SqliteException>()),
    );
    expect(missing.existsSync(), isFalse);
    expect(() => ProjectStore.open(file, 'other'), throwsStateError);
    expect(
      () => ProjectStore.create(file, 'other'),
      throwsA(isA<FileSystemException>()),
    );
    reopen();
    expect(store.snapshot(ref.task).owner, 'BA');
  });
}
