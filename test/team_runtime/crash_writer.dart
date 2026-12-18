import 'dart:io';

import 'package:baocode/team_runtime/project_store.dart';
import 'package:sqlite3/sqlite3.dart';

// Run in a separate process so abrupt exit cannot terminate the test runner.
void main(List<String> args) {
  final file = File(args.single);
  final store = ProjectStore.open(file, 'rebate');
  CommandId cmd(String id) => (actor: 'desktop', id: id);
  store.reassign(cmd('move'), store.snapshot('T05').target, 'QA');
  final target = store.snapshot('T05').target;
  store.enqueue(
    cmd('queued'),
    target,
    run: 'run-1',
    ordinal: 1,
    requestDigest: 'request-1',
    reservedUnits: 37,
  );
  store.failedRetest(cmd('review'), target, 'F-01', 'review-1');
  store.ask(cmd('ask'), target, 'D-01');

  // Leave the next write uncommitted and both connections open.
  final db = sqlite3.open(file.path, mode: OpenMode.readWrite);
  db.execute('BEGIN IMMEDIATE');
  db.execute(
    "UPDATE question SET decision='partial' WHERE task='T05' AND id='D-01'",
  );
  if (db.updatedRows != 1) throw StateError('Missing question');
  exit(77);
}
