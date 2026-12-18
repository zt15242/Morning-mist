part of 'project_store.dart';

enum DiscussionKind { question, unresolved, resolved }

// Only the BA and implementation assignments have a mailbox. Delivery does
// not schedule inference, change an approval or append to any blind prompt.
extension TeamMailbox on TeamAssignment {
  TeamStep get _peer => switch (step) {
    TeamStep.requirements => TeamStep.candidate,
    TeamStep.candidate => TeamStep.requirements,
    _ => throw StateError('FORBIDDEN'),
  };

  Receipt send({
    required String id,
    required String sourceRef,
    required String issue,
    required String text,
    required String expected,
    required DateTime deadline,
    DiscussionKind kind = DiscussionKind.question,
    String? replyTo,
  }) {
    final peer = _peer;
    _host.checkDeadlines();
    final until = deadline.millisecondsSinceEpoch;
    if (issue.trim().isEmpty ||
        expected.trim().isEmpty ||
        id.trim().isEmpty ||
        (kind == DiscussionKind.question) != (replyTo == null)) {
      throw StateError('INVALID_MESSAGE');
    }
    void authorize(_Scope scope) {
      scope.target(peer);
      if (!scope.visible(step.role).any((s) => s['ref'] == sourceRef) ||
          !scope.visible(peer.role).any((s) => s['ref'] == sourceRef)) {
        throw StateError('FORBIDDEN');
      }
    }

    final initial = _scope();
    authorize(initial);
    final blob = _store._put(text);
    final baEpoch = initial.target(TeamStep.requirements).epoch;
    final implEpoch = initial.target(TeamStep.candidate).epoch;
    final identity = [_store.projectId, target.revision, sourceRef, issue];
    final thread =
        _db
                .select(
                  '''SELECT id FROM team_thread WHERE revision=? AND source=?
      AND issue=? AND ba_epoch=? AND impl_epoch=?''',
                  [target.revision, sourceRef, issue, baEpoch, implEpoch],
                )
                .firstOrNull?['id']
            as String? ??
        _hash([...identity, baEpoch, implEpoch]);
    final result = _store._submit(
      (actor: member, id: id),
      target,
      'message',
      [thread, kind.name, replyTo, expected, until, blob],
      () {
        final scope = _scope();
        authorize(scope);
        final recipient = scope.target(peer);
        final now = _now();
        if (until <= now) throw StateError('EXPIRED');
        final existing = _db.select('SELECT * FROM team_thread WHERE id=?', [
          thread,
        ]).firstOrNull;
        if (existing == null) {
          if (replyTo != null) throw StateError('WRONG_REFERENCE');
          if (scope.target(TeamStep.requirements).epoch != baEpoch ||
              scope.target(TeamStep.candidate).epoch != implEpoch) {
            throw StateError('STALE_TARGET');
          }
          _db.execute(
            "INSERT INTO team_thread VALUES (?,?,?,?,?,'open',0,?,?,?)",
            [
              thread,
              target.revision,
              sourceRef,
              issue,
              until,
              step.task,
              baEpoch,
              implEpoch,
            ],
          );
        } else {
          if (existing['state'] != 'open' || existing['deadline'] != until) {
            throw StateError('STALE_TARGET');
          }
          final last = _db
              .select(
                '''SELECT m.*,e.epoch FROM team_message m JOIN event e USING(seq)
            WHERE thread=? ORDER BY seq DESC LIMIT 1''',
                [thread],
              )
              .single;
          if (last['recipient'] != member ||
              last['id'] != replyTo ||
              last['recipient_epoch'] != target.epoch ||
              last['epoch'] != recipient.epoch) {
            throw StateError('WRONG_REFERENCE');
          }
          _db.execute(
            'UPDATE team_thread SET rounds=rounds+1,state=?,waiting=? WHERE id=?',
            [
              kind == DiscussionKind.resolved ? 'resolved' : 'open',
              kind == DiscussionKind.resolved ? null : step.task,
              thread,
            ],
          );
        }
        if (_db.select('SELECT 1 FROM team_message WHERE id=?', [
          id,
        ]).isNotEmpty) {
          throw StateError('KEY_CONFLICT');
        }
        final receipt = _store._event(target, 'message', subject: thread);
        _db.execute('INSERT INTO team_message VALUES (?,?,?,?,?,?,?,?,?,?,?)', [
          receipt.sequence,
          id,
          thread,
          member,
          scope.member(peer.role),
          recipient.epoch,
          kind.name,
          replyTo,
          expected,
          blob,
          now,
        ]);
        // The mail body and thread state are pinned inputs. Do not leave a
        // stale reservation occupying a member after either has changed.
        for (final task in [peer.task, if (replyTo != null) step.task]) {
          _store._freeze(task);
          _db.execute(
            "UPDATE team_delivery SET state='superseded' WHERE state='pending' AND key IN (SELECT dispatch_key FROM action WHERE task=?)",
            [task],
          );
        }
        _escalate(scope, now);
        return receipt;
      },
    );
    _store._scheduleDeadline();
    return result;
  }

  List<Map<String, Object?>> inbox() {
    final peer = _peer;
    _host.checkDeadlines();
    return _store._transaction(() {
      final scope = _scope()..target(peer);
      return _mail(scope, step, target);
    });
  }
}

List<_Json> _mail(_Scope scope, TeamStep step, TaskRef target) {
  final allowed = scope.visible(step.role).map((s) => s['ref']).toSet();
  return [
    for (final row in scope.db.select(
      '''
      SELECT m.id,m.thread,m.kind,m.reply_to,m.expected,m.blob,t.source,t.issue,t.deadline,t.state
      FROM team_message m JOIN team_thread t ON t.id=m.thread JOIN event e USING(seq)
      JOIN task sender ON sender.id=e.task
      WHERE m.recipient=? AND m.recipient_epoch=? AND e.epoch=sender.epoch AND e.revision=?
        AND sender.owner=m.sender AND t.state IN ('open','resolved') ORDER BY m.seq
    ''',
      [scope.member(step.role), target.epoch, target.revision],
    ))
      if (allowed.contains(row['source']))
        {...row, 'text': scope.store._read(row['blob'] as String)}
          ..remove('blob'),
  ];
}

extension _TeamRecovery on ProjectStore {
  void _enforceTeamLimits() {
    final scope = _Scope(this);
    _escalate(scope, _now());
    if (_committed(_db) > (scope.manifest['budget'] as int)) {
      _db.execute(
        "UPDATE action SET state='cancelled' WHERE state='queued' AND task IN (SELECT task FROM team_step)",
      );
    }
  }

  void _scheduleDeadline() {
    _deadline?.cancel();
    final due =
        _db
                .select(
                  "SELECT min(deadline) AS due FROM team_thread WHERE state='open' AND revision=(SELECT max(revision) FROM team_scope)",
                )
                .single['due']
            as int?;
    if (due != null) {
      _deadline = Timer(Duration(milliseconds: due - _now()), _checkDeadlines);
    }
  }

  void _checkDeadlines() {
    if (_db.select('SELECT 1 FROM team_scope').isEmpty) return;
    _transaction(_enforceTeamLimits);
    _scheduleDeadline();
  }
}

extension TeamDeadlines on TeamCoordinator {
  /// Call on recovery and on the desktop's registered deadline, without polling
  /// a model. The original messages remain archived for the principal.
  void checkDeadlines() =>
      _store._transaction(() => _escalate(_scope(), _now()));

  List<Map<String, Object?>> escalations() => _db
      .select(
        '''
    SELECT id,source,issue,deadline,rounds,waiting FROM team_thread
      WHERE revision=? AND state='escalated' ORDER BY deadline
  ''',
        [_scope().revision],
      )
      .toList();
}

void _escalate(_Scope scope, int now) {
  final db = scope.db;
  // An old conversation is audit evidence only. In particular a late
  // deadline must never create a blocker for a replacement assignment.
  final open = db.select(
    '''
    SELECT t.* FROM team_thread t JOIN team_message m ON m.thread=t.id
    JOIN event e ON e.seq=m.seq JOIN task sender ON sender.id=e.task
    JOIN team_step peer ON peer.member=m.recipient JOIN task receiver ON receiver.id=peer.task
    WHERE t.revision=? AND t.state='open' AND e.epoch=sender.epoch
      AND m.recipient_epoch=receiver.epoch AND sender.owner=m.sender
      AND receiver.owner=m.recipient AND m.seq=(SELECT max(seq) FROM team_message WHERE thread=t.id)
  ''',
    [scope.revision],
  );
  final cycle = open.map((r) => r['waiting']).toSet().length > 1;
  for (final row in open) {
    if (!cycle &&
        (row['rounds'] as int) < 2 &&
        (row['deadline'] as int) > now) {
      continue;
    }
    final id = row['id'] as String;
    db.execute("UPDATE team_thread SET state='escalated' WHERE id=?", [id]);
    scope.store._invalidate(TeamStep.requirements.task);
    for (final step in [TeamStep.requirements, TeamStep.candidate]) {
      final task = step.task;
      final epoch =
          db.select('SELECT epoch FROM task WHERE id=?', [task]).single['epoch']
              as int;
      db.execute('INSERT INTO question(task,id) VALUES (?,?)', [task, id]);
      scope.store._event(
        (task: task, revision: scope.revision, epoch: epoch),
        cycle
            ? 'waitCycle'
            : (row['deadline'] as int) <= now
            ? 'deadline'
            : 'disagreement',
        subject: id,
      );
    }
  }
}
