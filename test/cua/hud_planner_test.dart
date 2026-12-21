import 'dart:async';

import 'package:baocode/cua/hud_planner.dart';
import 'package:baocode/cua/hud_process.dart';
import 'package:flutter_test/flutter_test.dart';

class _Process implements HudProcess {
  final controller = StreamController<Map<String, dynamic>>.broadcast(
    sync: true,
  );
  final commands = <Map<String, Object?>>[];
  bool closed = false;
  @override
  Stream<Map<String, dynamic>> get events => controller.stream;
  @override
  void write(Map<String, Object?> command) => commands.add(command);
  @override
  void close() {
    closed = true;
    unawaited(controller.close());
  }
}

void main() {
  const model = (id: '@test/foo', label: 'fixture', live: false);

  test(
    'native runs serialize pending actions, steer and isolate a fresh task',
    () async {
      final child = _Process();
      final planner = HudPlanner(
        start: () async => child,
        route: (m) async => {'model': m.id},
      );
      addTearDown(planner.dispose);
      expect(planner.send(model, 'inspect', memory: 'fixture'), isTrue);
      await pumpEventQueue();
      expect(child.commands.single['fresh'], true);
      expect(child.commands.single['memory'], 'fixture');
      for (final id in ['a', 'b']) {
        child.controller.add({
          'type': 'approval',
          'id': id,
          'name': 'observe',
          'args': {'app': id},
        });
      }
      expect(planner.approval?.id, 'a');
      planner.approve('b', true);
      expect(child.commands, hasLength(1));
      planner.approve('a', false);
      expect(child.commands.last['allow'], false);
      expect(planner.approval?.id, 'b');
      planner.approve('b', true);
      expect(child.commands.last['allow'], true);
      expect(planner.send(model, 'correction'), isTrue);
      expect(child.commands.last['type'], 'steer');
      child.controller.add({'type': 'text', 'delta': 'preview'});
      expect(planner.output, 'preview');
      child.controller.add({
        'type': 'final',
        'state': 'done',
        'ok': true,
        'text': 'result',
      });
      expect(planner.running, false);
      expect(planner.history.last, 'result');
      planner.send(model, 'again');
      await pumpEventQueue();
      expect(child.commands.last['fresh'], false);
      planner.stop();
      expect(child.commands.last['type'], 'stop');
      child.controller.add({
        'type': 'final',
        'text': 'stopped',
        'state': 'stopped',
      });
      expect(planner.interrupted, true);
      planner.clear();
      expect(planner.history, isEmpty);
      expect(child.closed, true);
    },
  );

  test('stop during model setup cannot start a late native task', () async {
    final ready = Completer<Map<String, Object?>>();
    final planner = HudPlanner(
      route: (_) => ready.future,
      start: () => fail('unexpected launch'),
    );
    addTearDown(planner.dispose);
    planner.send(model, 'pending');
    planner.stop();
    ready.complete({});
    await pumpEventQueue();
    expect(planner.interrupted, true);
    expect(planner.running, false);
  });
}
