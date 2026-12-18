import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:sqlite3/sqlite3.dart';

import 'fixed_input_executor.dart';
import 'team_role.dart';

export 'team_role.dart';

part 'team_coordinator.dart';
part 'team_evidence.dart';
part 'team_collaboration.dart';
part 'team_materials.dart';
part 'rebate_runtime.dart';
part 'rebate_sample.dart';

/// Identities are supplied by the desktop host, not by the model payload.
typedef CommandId = ({String actor, String id});
typedef TaskRef = ({String task, int revision, int epoch});
typedef Receipt = ({int sequence, String? dispatchKey});
typedef QueuedAction = ({
  String key,
  TaskRef target,
  String run,
  int ordinal,
  String inputDigest,
  String requestDigest,
  int reservedUnits,
  int callNumber,
});

typedef PendingCall = ({String id, TaskRef target, String state});

String _hash(List<Object?> fields) =>
    sha256.convert(utf8.encode(jsonEncode(fields))).toString();

/// Synchronous, local to the runtime's storage isolate. No model calls here.
final class ProjectStore {
  ProjectStore._(this._db, this.projectId, this._files);

  final Directory _files;

  final Database _db;
  final String projectId;

  static ProjectStore create(File file, String projectId) {
    if (projectId.isEmpty) throw ArgumentError.value(projectId);
    file.createSync(exclusive: true);
    return _connect(file, projectId, create: true);
  }

  static ProjectStore open(File file, String projectId) =>
      _connect(file, projectId, create: false);

  static ProjectStore _connect(File file, String id, {required bool create}) {
    final db = sqlite3.open(file.path, mode: OpenMode.readWrite);
    final store = ProjectStore._(
      db,
      id,
      Directory('${file.absolute.path}.team'),
    );
    try {
      db.execute('PRAGMA busy_timeout = 5000');
      db.execute('PRAGMA foreign_keys = ON');
      if (create) db.select('PRAGMA journal_mode = WAL');
      db.execute('PRAGMA synchronous = FULL');
      if (db.select('PRAGMA journal_mode').single.values.first != 'wal' ||
          db.select('PRAGMA synchronous').single.values.first != 2 ||
          db.select('PRAGMA foreign_keys').single.values.first != 1) {
        throw StateError('Unsupported project database settings');
      }
      if (create) {
        store._transaction(() {
          db.execute(_schema);
          db.execute('INSERT INTO project VALUES (?)', [id]);
        });
      }
      if (![1, 2, 3, 4, 5].contains(db.userVersion) ||
          db.select('SELECT id FROM project').single['id'] != id) {
        throw StateError('Wrong project or unsupported database version');
      }
      if (db.userVersion < 5) {
        store._transaction(() {
          if (db.userVersion == 1) db.execute(_upgrade);
          if (db.userVersion == 2) db.execute(_authorizationSchema);
          if (db.userVersion == 3) db.execute(_teamSchema);
          if (db.userVersion == 4) _upgradeTeam(store);
        });
      }
      store._checkDeadlines();
      return store;
    } catch (_) {
      db.close();
      rethrow;
    }
  }

  Timer? _deadline;
  void close() {
    _deadline?.cancel();
    _db.close();
  }

  T _transaction<T>(T Function() write) {
    _db.execute('BEGIN IMMEDIATE');
    try {
      final result = write();
      _db.execute('COMMIT');
      return result;
    } catch (_) {
      if (!_db.autocommit) _db.execute('ROLLBACK');
      rethrow;
    }
  }

  Receipt _submit(
    CommandId command,
    TaskRef ref,
    String kind,
    List<Object?> args,
    Receipt Function() apply,
  ) {
    if (command.actor.isEmpty || command.id.isEmpty || ref.task.isEmpty) {
      throw ArgumentError('Missing command identity or task');
    }
    final digest = _hash([
      1,
      projectId,
      kind,
      ref.task,
      ref.revision,
      ref.epoch,
      ...args,
    ]);
    return _transaction(() {
      final prior = _db.select(
        '''
        SELECT c.digest, e.seq, e.dispatch_key FROM command_receipt c
        JOIN event e ON e.seq=c.seq WHERE c.actor=? AND c.id=?
      ''',
        [command.actor, command.id],
      );
      if (prior.isNotEmpty) {
        final row = prior.single;
        if (row['digest'] != digest) throw StateError('KEY_CONFLICT');
        return (
          sequence: row['seq'] as int,
          dispatchKey: row['dispatch_key'] as String?,
        );
      }
      if (kind != 'created' &&
          _db
              .select(
                '''
        SELECT 1 FROM task WHERE id=? AND revision=? AND epoch=?
      ''',
                [ref.task, ref.revision, ref.epoch],
              )
              .isEmpty) {
        throw StateError('STALE_TARGET');
      }
      final result = apply();
      _db.execute('INSERT INTO command_receipt VALUES (?,?,?,?)', [
        command.actor,
        command.id,
        digest,
        result.sequence,
      ]);
      return result;
    });
  }

  Receipt _event(TaskRef ref, String kind, {String? subject, String? key}) {
    _db.execute(
      '''
      INSERT INTO event(task, revision, epoch, kind, subject, dispatch_key)
      VALUES (?,?,?,?,?,?)
    ''',
      [ref.task, ref.revision, ref.epoch, kind, subject, key],
    );
    return (sequence: _db.lastInsertRowId, dispatchKey: key);
  }

  Receipt createTask(
    CommandId command,
    String task, {
    required String owner,
    required String inputDigest,
    int revision = 1,
  }) {
    if (owner.isEmpty || inputDigest.isEmpty || revision < 1) {
      throw ArgumentError('Missing owner, input digest or valid revision');
    }
    final ref = (task: task, revision: revision, epoch: 1);
    return _submit(command, ref, 'created', [owner, inputDigest], () {
      _db.execute('INSERT INTO task VALUES (?,?,1,?,?)', [
        task,
        revision,
        owner,
        inputDigest,
      ]);
      return _event(ref, 'created', subject: owner);
    });
  }

  /// The durable action is also its outbox entry. Its reservation lives on the
  /// same row so a replay cannot reserve twice or release a different action.
  Receipt enqueue(
    CommandId command,
    TaskRef ref, {
    required String run,
    required int ordinal,
    required String requestDigest,
    required int reservedUnits,
  }) => _enqueue(
    command,
    ref,
    run: run,
    ordinal: ordinal,
    requestDigest: requestDigest,
    reservedUnits: reservedUnits,
  );

  Receipt _enqueue(
    CommandId command,
    TaskRef ref, {
    required String run,
    required int ordinal,
    required String requestDigest,
    required int reservedUnits,
    void Function(String key)? register,
  }) {
    if (ordinal < 1 ||
        reservedUnits < 0 ||
        requestDigest.isEmpty ||
        run.isEmpty) {
      throw ArgumentError('Invalid dispatch');
    }
    return _submit(
      command,
      ref,
      'queued',
      [run, ordinal, requestDigest, reservedUnits],
      () {
        final key = _hash([
          1,
          projectId,
          ref.task,
          ref.revision,
          ref.epoch,
          run,
          ordinal,
        ]);
        final existing = _db.select(
          'SELECT * FROM action WHERE dispatch_key=?',
          [key],
        );
        if (existing.isNotEmpty) {
          final row = existing.single;
          if (row['request_digest'] != requestDigest ||
              row['units'] != reservedUnits) {
            throw StateError('KEY_CONFLICT');
          }
          return (sequence: row['seq'] as int, dispatchKey: key);
        }
        if (_blocked(ref.task)) throw StateError('BLOCKED');
        if (_db.select(
          "SELECT 1 FROM action WHERE task=? AND state IN ('queued','active')",
          [ref.task],
        ).isNotEmpty) {
          throw StateError('ACTION_PENDING');
        }
        if (register == null && _teamTask(_db, ref.task)) {
          throw StateError('MANAGED_TASK');
        }
        register?.call(key);
        final receipt = _event(ref, 'queued', key: key);
        _db.execute(
          '''
        INSERT INTO action VALUES (?,?,?,?,?,?,?,?,?,'queued',1,0)
      ''',
          [
            key,
            ref.task,
            ref.revision,
            ref.epoch,
            run,
            ordinal,
            requestDigest,
            reservedUnits,
            receipt.sequence,
          ],
        );
        return receipt;
      },
    );
  }

  Receipt ask(CommandId command, TaskRef ref, String question) =>
      _submit(command, ref, 'asked', [question], () {
        _db.execute('INSERT INTO question(task,id) VALUES (?,?)', [
          ref.task,
          question,
        ]);
        return _event(ref, 'asked', subject: question);
      });

  // A question ID identifies one immutable version, never reopened in place.
  Receipt answer(
    CommandId command,
    TaskRef ref,
    String question,
    String decisionRef,
  ) {
    if (decisionRef.isEmpty) throw ArgumentError.value(decisionRef);
    return _submit(command, ref, 'answered', [question, decisionRef], () {
      _db.execute(
        'UPDATE question SET decision=? WHERE task=? AND id=? AND decision IS NULL',
        [decisionRef, ref.task, question],
      );
      if (_db.updatedRows != 1) throw StateError('STALE_TARGET');
      return _event(ref, 'answered', subject: question);
    });
  }

  void _freeze(String task) {
    _db.execute(
      '''
      UPDATE model_call SET state='stopping' WHERE cost IS NULL AND
        dispatch_key IN (SELECT dispatch_key FROM action WHERE task=?)
    ''',
      [task],
    );
    _db.execute(
      "UPDATE action SET state='cancelled' WHERE task=? AND state='queued'",
      [task],
    );
  }

  void _invalidate(String task) {
    for (final affected in _affected(task)) {
      _freeze(affected);
      _db.execute(
        "UPDATE team_delivery SET state='superseded' WHERE state='pending' AND key IN (SELECT dispatch_key FROM action WHERE task=?)",
        [affected],
      );
    }
    if (task == TeamStep.requirements.task || task == TeamStep.candidate.task) {
      _db.execute(
        "UPDATE team_thread SET state='archived',waiting=NULL WHERE state IN ('open','resolved')",
      );
    }
  }

  Receipt reassign(CommandId command, TaskRef ref, String owner) {
    if (owner.isEmpty) throw ArgumentError.value(owner);
    return _submit(command, ref, 'reassigned', [owner], () {
      _invalidate(ref.task);
      _db.execute('UPDATE task SET owner=?, epoch=epoch+1 WHERE id=?', [
        owner,
        ref.task,
      ]);
      return _event(
        (task: ref.task, revision: ref.revision, epoch: ref.epoch + 1),
        'reassigned',
        subject: owner,
      );
    });
  }

  /// Only failed retests count, not the original defect report.
  Receipt failedRetest(
    CommandId command,
    TaskRef ref,
    String defect,
    String reviewId,
  ) => _submit(command, ref, 'failedRetest', [defect, reviewId], () {
    final prior = _db.select(
      'SELECT * FROM failed_retest WHERE task=? AND review=?',
      [ref.task, reviewId],
    );
    if (prior.isNotEmpty) {
      if (prior.single['defect'] != defect) throw StateError('KEY_CONFLICT');
      return (sequence: prior.single['seq'] as int, dispatchKey: null);
    }
    final receipt = _event(ref, 'failedRetest', subject: defect);
    _db.execute('INSERT INTO failed_retest VALUES (?,?,?,?)', [
      ref.task,
      defect,
      reviewId,
      receipt.sequence,
    ]);
    if (_failures(ref.task)[defect]! >= 2) _freeze(ref.task);
    return receipt;
  });

  Map<String, int> _failures(String task) => {
    for (final row in _db.select(
      '''
      SELECT defect, count(*) AS n FROM failed_retest WHERE task=? GROUP BY defect
    ''',
      [task],
    ))
      row['defect'] as String: row['n'] as int,
  };

  bool _blocked(String task) => _db.select(
    'SELECT 1 FROM blocked WHERE task=? LIMIT 1',
    [task],
  ).isNotEmpty;

  /// Unsettled calls, including ambiguous starts, keep their reservations.
  List<PendingCall> pending() => [
    for (final row in _db.select('''
      SELECT c.id,c.state,a.task,a.revision,a.epoch FROM model_call c
      JOIN action a USING(dispatch_key) WHERE c.cost IS NULL ORDER BY a.seq
    '''))
      (
        id: row['id'] as String,
        target: _target(row),
        state: row['state'] as String,
      ),
  ];

  /// One consistent recovery snapshot, including blocked reservations.
  ({
    TaskRef target,
    String owner,
    Set<String> questions,
    Map<String, int> failures,
    int reservedUnits,
    int spentUnits,
    String? resultRef,
    int sequence,
  })
  snapshot(String task) {
    _db.execute('BEGIN');
    try {
      final row = _db.select('SELECT * FROM task WHERE id=?', [task]).single;
      final questions = _db.select(
        'SELECT id FROM question WHERE task=? AND decision IS NULL',
        [task],
      );
      final units = _db
          .select(
            '''
        SELECT coalesce(sum(CASE WHEN state IN ('queued','active')
          THEN max(0,units-spent) ELSE 0 END),0) AS reserved,
          coalesce(sum(spent),0) AS total FROM action WHERE task=?
      ''',
            [task],
          )
          .single;
      final result = _db.select(
        '''
        SELECT c.result_ref FROM model_call c JOIN action a USING(dispatch_key)
        WHERE a.task=? AND a.epoch=? AND a.revision=? AND c.state='completed'
        ORDER BY a.seq DESC LIMIT 1
      ''',
        [task, row['epoch'], row['revision']],
      );
      return (
        target: (
          task: task,
          revision: row['revision'] as int,
          epoch: row['epoch'] as int,
        ),
        owner: row['owner'] as String,
        questions: {for (final q in questions) q['id'] as String},
        failures: _failures(task),
        reservedUnits: units['reserved'] as int,
        spentUnits: units['total'] as int,
        resultRef: result.isEmpty
            ? null
            : result.single['result_ref'] as String?,
        sequence:
            _db.select('SELECT max(seq) FROM event').single.values.first as int,
      );
    } finally {
      _db.execute('ROLLBACK');
    }
  }

  static TaskRef _target(Row row) => (
    task: row['task'] as String,
    revision: row['revision'] as int,
    epoch: row['epoch'] as int,
  );

  /// Advisory only. A previously fetched ticket has no execution rights.
  List<QueuedAction> ready() => _ready(null);

  bool isReady(QueuedAction ticket) => _ready(ticket.key).contains(ticket);

  List<QueuedAction> _ready(String? key) => [
    for (final row in _db.select(
      '''
      SELECT a.*, t.input_digest FROM action a JOIN task t ON a.task=t.id
      WHERE a.state='queued' AND a.epoch=t.epoch AND a.revision=t.revision
        AND a.units>a.spent AND NOT EXISTS (SELECT 1 FROM blocked b WHERE b.task=t.id)
        ${key == null ? '' : 'AND a.dispatch_key=?'}
      ORDER BY a.seq
    ''',
      [?key],
    ))
      (
        key: row['dispatch_key'] as String,
        target: _target(row),
        run: row['run'] as String,
        ordinal: row['ordinal'] as int,
        inputDigest: row['input_digest'] as String,
        requestDigest: row['request_digest'] as String,
        reservedUnits: (row['units'] as int) - (row['spent'] as int),
        callNumber: row['call_number'] as int,
      ),
  ];
}

/// The handoff must be synchronous and irreversible on return. No async
/// queue, implicit retries, database callbacks or network waits here.
abstract interface class TeamExecutor {
  StartEvidence start(String callId, QueuedAction action);
  void requestStop(String callId);
}

enum StartEvidence { accepted, unknown }

final class StartGate {
  StartGate(this.store, this.executor);
  final ProjectStore store;
  final TeamExecutor executor;
  Database get _db => store._db;

  /// Commit intent before the irreversible step. Never recover an unconfirmed
  /// intent by starting it again. A thrown handoff also leaves it pending.
  String? start(QueuedAction ticket) {
    final id = _hash([1, ticket.key, ticket.callNumber]);
    final ref = ticket.target;
    final claimed = store._transaction(() {
      if (!store.isReady(ticket)) return false;
      _db.execute("UPDATE action SET state='active' WHERE dispatch_key=?", [
        ticket.key,
      ]);
      _db.execute(
        '''
        INSERT INTO model_call(id,dispatch_key,number,state) VALUES (?,?,?,'starting')
      ''',
        [id, ticket.key, ticket.callNumber],
      );
      store._event(ref, 'starting', subject: id);
      return true;
    });
    if (!claimed) return null;

    // This short writer lock orders the local handoff against takeover even
    // for separate connections. It never waits for the model's response.
    return store._transaction(() {
      final rows = _db.select(
        '''
        SELECT c.state,t.epoch,t.revision,t.input_digest FROM model_call c
        JOIN action a USING(dispatch_key) JOIN task t ON t.id=a.task
        WHERE c.id=? AND c.cost IS NULL AND a.state='active' AND a.call_number=c.number
      ''',
        [id],
      );
      if (rows.isEmpty) return null;
      final row = rows.single;
      final managed = _teamTask(_db, ref.task);
      if (managed) store._enforceTeamLimits();
      final valid =
          row['state'] == 'starting' &&
          (!managed ||
              _committed(_db) <= (_Scope(store).manifest['budget'] as int)) &&
          row['epoch'] == ref.epoch &&
          row['revision'] == ref.revision &&
          row['input_digest'] == ticket.inputDigest &&
          _validTeamTicket(store, ticket);
      if (!valid || store._blocked(ref.task)) {
        // We still have positive evidence that this caller never handed off.
        _db.execute(
          "UPDATE model_call SET state='discarded',cost=0,more=0 WHERE id=?",
          [id],
        );
        _db.execute(
          'UPDATE action SET state=?,call_number=call_number+1 WHERE dispatch_key=?',
          [valid ? 'queued' : 'cancelled', ticket.key],
        );
        store._event(ref, 'notStarted', subject: id);
        return null;
      }
      if (executor.start(id, ticket) == StartEvidence.accepted) {
        _db.execute("UPDATE model_call SET state='running' WHERE id=?", [id]);
        store._event(ref, 'started', subject: id);
      }
      return id;
    });
  }

  Receipt takeOver(CommandId command, TaskRef target, String owner) {
    final receipt = store.reassign(command, target, owner);
    _stop(target);
    return receipt;
  }

  /// Revoke model execution for this task, including future assignments.
  Receipt revoke(CommandId command, TaskRef target) {
    final receipt = store._submit(command, target, 'revoked', [], () {
      store._invalidate(target.task);
      return store._event(target, 'revoked');
    });
    _stop(target);
    return receipt;
  }

  /// Unlike revocation, interrupt only the specified action. An old command
  /// must not cancel a replacement queued under the same ownership epoch.
  Receipt interrupt(CommandId command, QueuedAction ticket) {
    final target = ticket.target;
    final receipt = store._submit(
      command,
      target,
      'interrupted',
      [ticket.key, ticket.callNumber],
      () {
        if (_db
            .select(
              '''
        SELECT 1 FROM action WHERE task=? AND revision=? AND epoch=?
          AND dispatch_key=? AND call_number=? AND state IN ('queued','active')
      ''',
              [
                target.task,
                target.revision,
                target.epoch,
                ticket.key,
                ticket.callNumber,
              ],
            )
            .isEmpty) {
          throw StateError('STALE_TARGET');
        }
        store._freeze(target.task);
        return store._event(target, 'interrupted', subject: ticket.key);
      },
    );
    _stop(target);
    return receipt;
  }

  void _stop(TaskRef target) {
    for (final call in store.pending()) {
      if (_affected(target.task).contains(call.target.task) &&
          call.state == 'stopping') {
        executor.requestStop(call.id);
      }
    }
  }

  /// Consume one trusted terminal receipt per call. Tool continuations return
  /// to the queue with a new number and must pass the gate again.
  void settle(
    String id, {
    required int cost,
    String? resultRef,
    bool more = false,
  }) => _settle(id, cost: cost, resultRef: resultRef, more: more);

  void _settle(
    String id, {
    required int cost,
    String? resultRef,
    bool more = false,
    void Function()? onCompleted,
  }) {
    if (cost < 0 || (more && resultRef != null)) {
      throw ArgumentError('Invalid receipt');
    }
    store._transaction(() {
      final rows = _db.select(
        '''
        SELECT c.*,a.task,a.revision,a.epoch,a.units,a.spent,
          t.epoch AS current_epoch,t.revision AS current_revision
        FROM model_call c JOIN action a USING(dispatch_key) JOIN task t ON t.id=a.task WHERE c.id=?
      ''',
        [id],
      );
      if (rows.isEmpty) throw StateError('UNKNOWN_CALL');
      final row = rows.single;
      if (row['cost'] != null) {
        if (row['cost'] != cost ||
            row['result_ref'] != resultRef ||
            row['more'] != (more ? 1 : 0)) {
          throw StateError('KEY_CONFLICT');
        }
        return;
      }
      final ref = ProjectStore._target(row);
      final current =
          row['state'] != 'stopping' &&
          ref.epoch == row['current_epoch'] &&
          ref.revision == row['current_revision'];
      final spent = (row['spent'] as int) + cost;
      final exhausted = more && spent >= (row['units'] as int);
      final (callState, actionState) = switch ((current, more, exhausted)) {
        (false, _, _) => ('discarded', 'cancelled'),
        (true, true, true) => ('exhausted', 'cancelled'),
        (true, true, false) => ('continued', 'queued'),
        (true, false, _) => ('completed', 'completed'),
      };
      _db.execute(
        'UPDATE model_call SET state=?,cost=?,result_ref=?,more=? WHERE id=?',
        [callState, cost, resultRef, more ? 1 : 0, id],
      );
      _db.execute(
        'UPDATE action SET state=?,spent=?,call_number=call_number+1 WHERE dispatch_key=?',
        [actionState, spent, row['dispatch_key']],
      );
      store._event(ref, callState, subject: id);
      if (callState == 'completed') onCompleted?.call();
      if (_teamTask(_db, ref.task)) store._enforceTeamLimits();
    });
  }
}

const _schema =
    '''
  CREATE TABLE project(id TEXT PRIMARY KEY NOT NULL);
  CREATE TABLE task(
    id TEXT PRIMARY KEY NOT NULL, revision INTEGER NOT NULL, epoch INTEGER NOT NULL,
    owner TEXT NOT NULL, input_digest TEXT NOT NULL
  );
  CREATE TABLE event(
    seq INTEGER PRIMARY KEY, task TEXT NOT NULL REFERENCES task(id),
    revision INTEGER NOT NULL, epoch INTEGER NOT NULL, kind TEXT NOT NULL,
    subject TEXT, dispatch_key TEXT UNIQUE
  );
  CREATE TABLE command_receipt(
    actor TEXT NOT NULL, id TEXT NOT NULL, digest TEXT NOT NULL,
    seq INTEGER NOT NULL REFERENCES event(seq), PRIMARY KEY(actor,id)
  );
  CREATE TABLE question(
    task TEXT NOT NULL REFERENCES task(id), id TEXT NOT NULL, decision TEXT,
    PRIMARY KEY(task,id)
  );
  CREATE TABLE failed_retest(
    task TEXT NOT NULL REFERENCES task(id), defect TEXT NOT NULL, review TEXT NOT NULL,
    seq INTEGER NOT NULL UNIQUE REFERENCES event(seq), PRIMARY KEY(task,review)
  );
  CREATE INDEX retests ON failed_retest(task,defect);
  $_executionSchema
  $_authorizationSchema
''';

// A revocation has no implicit expiry, even after an ownership change.
const _authorizationSchema = '''
  DROP VIEW IF EXISTS blocked;
  CREATE INDEX IF NOT EXISTS revoked_task ON event(task) WHERE kind='revoked';
  CREATE VIEW blocked AS
    SELECT task FROM event WHERE kind='revoked'
    UNION ALL
    SELECT task FROM question WHERE decision IS NULL
    UNION ALL
    SELECT task FROM failed_retest GROUP BY task,defect HAVING count(*) >= 2;
  PRAGMA user_version = 3;
''';

const _upgrade =
    '''
  DROP INDEX pending_task;
  ALTER TABLE action RENAME TO action_v1;
  $_executionSchema
  INSERT INTO action SELECT *,1,0 FROM action_v1;
  DROP TABLE action_v1;
''';

const _executionSchema = '''
  CREATE TABLE action(
    dispatch_key TEXT PRIMARY KEY NOT NULL, task TEXT NOT NULL REFERENCES task(id),
    revision INTEGER NOT NULL, epoch INTEGER NOT NULL, run TEXT NOT NULL,
    ordinal INTEGER NOT NULL, request_digest TEXT NOT NULL, units INTEGER NOT NULL,
    seq INTEGER NOT NULL UNIQUE REFERENCES event(seq),
    state TEXT NOT NULL CHECK(state IN ('queued','active','completed','cancelled')),
    call_number INTEGER NOT NULL, spent INTEGER NOT NULL,
    UNIQUE(task,revision,epoch,run,ordinal)
  );
  CREATE UNIQUE INDEX pending_task ON action(task) WHERE state IN ('queued','active');
  CREATE TABLE model_call(
    id TEXT PRIMARY KEY NOT NULL, dispatch_key TEXT NOT NULL REFERENCES action(dispatch_key),
    number INTEGER NOT NULL, state TEXT NOT NULL CHECK(state IN
      ('starting','running','stopping','continued','completed','discarded','exhausted')),
    cost INTEGER, result_ref TEXT, more INTEGER,
    UNIQUE(dispatch_key,number)
  );
  PRAGMA user_version = 2;
''';
