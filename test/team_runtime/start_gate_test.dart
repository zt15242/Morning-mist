import 'dart:async';
import 'dart:io';

import 'package:baocode/team_runtime/project_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

final class _Executor implements TeamExecutor {
  final starts = <String>[];
  final stops = <String>{};
  StartEvidence evidence = StartEvidence.accepted;
  bool loseReply = false;

  @override
  StartEvidence start(String callId, QueuedAction action) {
    starts.add(callId);
    if (loseReply) throw StateError('lost start reply');
    return evidence;
  }

  @override
  void requestStop(String callId) => stops.add(callId);
}

void main() {
  const ref = (task: 'T05', revision: 1, epoch: 1);
  CommandId cmd(String id) => (actor: 'host', id: id);
  late Directory root;
  late File file;
  late ProjectStore store;
  late StartGate gate;
  late _Executor executor;

  Receipt queue([TaskRef target = ref]) => store.enqueue(
    cmd('queue-${target.epoch}'),
    target,
    run: 'calc',
    ordinal: 1,
    requestDigest: 'calculate@1',
    reservedUnits: 20,
  );

  void reopen() {
    store.close();
    store = ProjectStore.open(file, 'demo');
    gate = StartGate(store, executor);
  }

  void takeover() {
    gate.takeOver(cmd('takeover'), ref, 'human');
  }

  setUp(() {
    root = Directory.systemTemp.createTempSync('team-start-');
    file = File('${root.path}/project.db');
    store = ProjectStore.create(file, 'demo');
    executor = _Executor();
    gate = StartGate(store, executor);
    store.createTask(
      cmd('create'),
      ref.task,
      owner: 'AI',
      inputDigest: 'inputs@1',
    );
    queue();
  });
  tearDown(() {
    store.close();
    root.deleteSync(recursive: true);
  });

  test(
    'takeover before dequeue releases once and replays do not revive work',
    () {
      takeover();
      reopen();
      takeover();
      queue();
      expect(store.ready(), isEmpty);
      expect(store.snapshot(ref.task).reservedUnits, 0);
      expect(store.snapshot(ref.task).target.epoch, 2);
      expect(executor.starts, isEmpty);
    },
  );

  test('a dequeued ticket cannot outlive takeover on another connection', () {
    final ticket = store.ready().single;
    final other = ProjectStore.open(file, 'demo');
    try {
      StartGate(other, executor).takeOver(cmd('move'), ref, 'human');
    } finally {
      other.close();
    }
    expect(gate.start(ticket), isNull);
    expect(executor.starts, isEmpty);
    expect(store.pending(), isEmpty);
  });

  test(
    'transport readiness is not permission to start after takeover',
    () async {
      final waiting = Completer<void>();
      final ready = Completer<void>();
      Future<String?> prepare() async {
        final ticket = store.ready().single;
        waiting.complete();
        await ready.future;
        return gate.start(ticket);
      }

      final pending = prepare();
      await waiting.future;
      takeover();
      ready.complete();
      expect(await pending, isNull);
      expect(executor.starts, isEmpty);
    },
  );

  test(
    'takeover between tool result and continuation forbids the next call',
    () {
      final first = store.ready().single;
      final id = gate.start(first)!;
      gate.settle(id, cost: 6, more: true);
      final next = store.ready().single;
      expect(next.reservedUnits, 14);
      expect(next.callNumber, 2);
      expect(gate.start(first), isNull);
      takeover();
      expect(gate.start(next), isNull);
      expect(executor.starts, [id]);
      expect(store.snapshot(ref.task).spentUnits, 6);
      expect(store.snapshot(ref.task).reservedUnits, 0);
    },
  );

  test('a late reply cannot publish, restart a run or charge twice', () {
    final ticket = store.ready().single;
    final id = gate.start(ticket)!;
    expect(gate.start(ticket), isNull);
    expect(store.pending().single.state, 'running');
    takeover();
    expect(executor.stops, {id});
    reopen();
    expect(store.pending().single.state, 'stopping');
    final current = store.snapshot(ref.task);
    expect(current.reservedUnits, 20);
    expect(() => queue(current.target), throwsStateError);
    gate.settle(id, cost: 7, resultRef: 'old');
    expect(store.snapshot(ref.task).resultRef, isNull);
    expect(store.pending(), isEmpty);
    queue(current.target);
    final fresh = gate.start(store.ready().single)!;
    gate.settle(fresh, cost: 3, resultRef: 'new');
    reopen();
    gate.settle(id, cost: 7, resultRef: 'old');
    expect(() => gate.settle(id, cost: 8, resultRef: 'old'), throwsStateError);
    final state = store.snapshot(ref.task);
    expect(state.spentUnits, 10);
    expect(state.reservedUnits, 0);
    expect(state.resultRef, 'new');
    expect(executor.starts, [id, fresh]);
  });

  for (final lost in [false, true]) {
    test(
      'uncertain start stays pending across two reopens (throws: $lost)',
      () {
        final ticket = store.ready().single;
        executor.evidence = StartEvidence.unknown;
        executor.loseReply = lost;
        if (lost) {
          expect(() => gate.start(ticket), throwsStateError);
        } else {
          gate.start(ticket);
        }
        final id = executor.starts.single;
        for (var i = 0; i < 2; i++) {
          reopen();
          expect(store.pending().single.id, id);
          expect(store.pending().single.state, 'starting');
          expect(store.ready(), isEmpty);
          expect(gate.start(ticket), isNull);
          expect(store.snapshot(ref.task).reservedUnits, 20);
        }
        expect(executor.starts, [id]);
        takeover();
        gate.settle(id, cost: 5, more: true);
        expect(store.ready(), isEmpty);
        expect(store.snapshot(ref.task).spentUnits, 5);
      },
    );
  }

  test('new questions and exhausted reservations gate every continuation', () {
    final ticket = store.ready().single;
    store.ask(cmd('ask'), ref, 'D-01');
    expect(gate.start(ticket), isNull);
    store.answer(cmd('answer'), ref, 'D-01', 'confirmed');
    final first = gate.start(ticket)!;
    gate.settle(first, cost: 5, more: true);
    gate.settle(first, cost: 5, more: true);
    final second = gate.start(store.ready().single)!;
    expect(second, isNot(first));
    gate.settle(second, cost: 16, more: true);
    expect(store.ready(), isEmpty);
    expect(store.snapshot(ref.task).spentUnits, 21);
    expect(executor.starts, [first, second]);
  });

  test('upgrade keeps R1 action, receipt and reservation', () {
    final key = queue().dispatchKey;
    final db = sqlite3.open(file.path);
    try {
      db.execute('''
        DROP TABLE model_call;
        DROP INDEX pending_task;
        ALTER TABLE action DROP COLUMN spent;
        ALTER TABLE action DROP COLUMN call_number;
        CREATE UNIQUE INDEX pending_task ON action(task) WHERE state='queued';
        PRAGMA user_version=1;
      ''');
    } finally {
      db.close();
    }
    reopen();
    expect(queue().dispatchKey, key);
    final ticket = store.ready().single;
    expect(ticket.key, key);
    expect(ticket.reservedUnits, 20);
    expect(ticket.callNumber, 1);
    gate.settle(gate.start(ticket)!, cost: 2, resultRef: 'ok');
    expect(store.snapshot(ref.task).resultRef, 'ok');
  });
}
