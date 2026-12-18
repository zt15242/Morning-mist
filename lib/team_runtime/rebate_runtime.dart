part of 'project_store.dart';

// This schema belongs only to the isolated desktop exercise. Business state
// is read from tasks, approvals, artifacts, receipts and unresolved questions;
// there is no stored wizard position or completion percentage.
const _rebateSchema = '''
  CREATE TABLE rebate_record(
    seq INTEGER PRIMARY KEY REFERENCES event(seq), actor TEXT NOT NULL,
    detail TEXT NOT NULL, created INTEGER NOT NULL
  );
  CREATE TABLE rebate_wait(
    task TEXT PRIMARY KEY REFERENCES task(id), waiting TEXT NOT NULL,
    needs TEXT NOT NULL, pausable INTEGER NOT NULL, opened INTEGER NOT NULL REFERENCES event(seq),
    resolved INTEGER REFERENCES event(seq)
  );
  CREATE TABLE rebate_fixture(failures INTEGER NOT NULL, pausable INTEGER NOT NULL);
  DROP VIEW blocked;
  CREATE VIEW blocked AS
    SELECT task FROM event WHERE kind='revoked'
    UNION ALL SELECT task FROM question WHERE decision IS NULL
    UNION ALL SELECT f.task FROM failed_retest f GROUP BY f.task,f.defect
      HAVING count(*) >= 2 + (SELECT count(*) FROM event e WHERE e.task=f.task
        AND e.kind='extraRound' AND e.subject=f.defect);
''';
const _cross = 'rebate.crossQuarter';
const _owner = '本机负责人';
const _cycle = 'QA 等实施解释跨季退款字段 → 实施等 QA 评审同季样例 → QA';
const _decision = 'D-01@1';

void _note(Database db, Receipt receipt, String actor, String detail) =>
    db.execute('INSERT INTO rebate_record VALUES (?,?,?,?)', [
      receipt.sequence,
      actor,
      detail,
      _now(),
    ]);

void _rebateInput(_Scope scope, TeamStep step, _Json input) {
  final db = scope.db;
  if (step == TeamStep.candidate || step == TeamStep.expectation) {
    final decision = db.select(
      'SELECT decision FROM question WHERE task=? AND id=?',
      [TeamStep.candidate.task, _decision],
    ).single;
    if (decision['decision'] !=
        scope.latest(TeamStep.requirements)?['digest']) {
      throw StateError('CONFIRMATION_REQUIRED');
    }
    input['businessDecision'] = 'D-01@1 · 分段累进';
  }
  if (step == TeamStep.candidate) {
    final previous = (scope.lastVersion(step)?['version'] as int?) ?? 0;
    final failures =
        db.select('SELECT failures FROM rebate_fixture').single['failures']
            as int;
    input['perPayment'] = previous <= failures;
    if (previous > 0) input['correction'] = 'F-01 · 检查同季回款的汇总与舍入次序';
  }
  if (step == TeamStep.summary) {
    input['cost'] = 'CNY ${_yuan(_spent(db))}（本机模拟 v1，无付费请求）';
  }
}

int _spent(Database db) =>
    db
            .select('SELECT coalesce(sum(spent),0) AS total FROM action')
            .single['total']
        as int;

// Executed inside the corresponding R4 terminal receipt transaction. A replay
// can neither reopen a question nor add another defect or handoff.
void _rebateSubmission(
  _Scope scope,
  TeamStep step,
  String digest,
  _Json proposal,
) {
  final db = scope.db, store = scope.store;
  if (step == TeamStep.requirements) {
    for (final (task, id) in [
      (TeamStep.candidate.task, _decision),
      (_cross, 'D-02'),
    ]) {
      db.execute('INSERT INTO question(task,id) VALUES (?,?)', [task, id]);
      store._event((task: task, revision: 1, epoch: 1), 'asked', subject: id);
    }
  }
  if (step == TeamStep.candidate && scope.latest(step)!['version'] == 1) {
    final pausable = db
        .select('SELECT pausable FROM rebate_fixture')
        .single['pausable'];
    for (final (task, waiting, needs, safe) in [
      (_cross, 'QA', '实施', pausable),
      (step.task, '实施', 'QA', 1),
    ]) {
      final r = store._event(
        (task: task, revision: 1, epoch: 1),
        'waiting',
        subject: needs,
      );
      db.execute('INSERT INTO rebate_wait VALUES (?,?,?,?,?,NULL)', [
        task,
        waiting,
        needs,
        safe,
        r.sequence,
      ]);
    }
    final waits = db.select('SELECT * FROM rebate_wait WHERE resolved IS NULL');
    final cycle = waits.any(
      (a) => waits.any(
        (b) => a['waiting'] == b['needs'] && a['needs'] == b['waiting'],
      ),
    );
    if (cycle) {
      final review = scope.target(TeamStep.review);
      final independent =
          waits.every((w) => w['pausable'] == 1) &&
          !store.pending().any((c) => c.target.task == _cross);
      if (!independent) {
        db.execute('INSERT INTO question(task,id) VALUES (?,?)', [
          review.task,
          'waitCycle',
        ]);
      }
      final receipt = store._event(
        review,
        independent ? 'yieldSeat' : 'waitCycle',
        subject: digest,
      );
      _note(
        db,
        receipt,
        'Runtime',
        independent ? '$_cycle。跨季问题可暂停，先安排独立同季复核。' : '$_cycle。无法安全暂停，等待负责人处理。',
      );
    }
  }
  if (step == TeamStep.review) {
    // In the exercise, each completed QA comparison is one repair attempt.
    // The same principal grant covers duplicate corrections and failed retests.
    final versions = db.select(
      'SELECT * FROM team_artifact WHERE task=? AND revision=? ORDER BY version DESC LIMIT 2',
      [TeamStep.candidate.task, scope.revision],
    );
    if (versions.length == 2) {
      _attempt(
        scope,
        scope.target(TeamStep.candidate),
        'noChange',
        versions.first['digest'] as String,
        _substance(scope.verifiedBody(versions.first)) ==
            _substance(scope.verifiedBody(versions.last)),
      );
    }
    final receipt = store._event(
      scope.target(step),
      proposal['passed'] == true ? 'verified' : 'returned',
      subject: digest,
    );
    db.execute(
      'UPDATE rebate_wait SET resolved=? WHERE task=? AND resolved IS NULL',
      [receipt.sequence, TeamStep.candidate.task],
    );
    _note(db, receipt, 'QA', proposal['evidence'] as String);
  }
}

enum RebateAction {
  propose,
  activate,
  decide,
  prepare,
  review,
  takeOver,
  handBack,
  repair,
  grant,
  defer,
  summarize,
  sign,
  signed,
  reconcile,
  blocked,
}

typedef RebateView = ({
  int sequence,
  RebateAction action,
  String fingerprint,
  bool readOnly,
  String owner,
  int epoch,
  int failed,
  int limit,
  int spent,
  int reserved,
  Set<String> questions,
  List<PendingCall> pending,
  List<Map<String, Object?>> sources,
  List<Map<String, Object?>> artifacts,
  List<Map<String, Object?>> records,
  List<Map<String, Object?>> calls,
  List<Map<String, Object?>> waits,
});

/// Single local fixed project. A second host has no command capability.
/// The lock file is separate from the WAL so SQLite readers remain available.
final class RebateRuntime {
  static const _project = 'bao.rebate.local.v1';
  static final _writers = <String>{};
  final ProjectStore _store;
  final RandomAccessFile? _lock;
  final String _path;
  final TeamCoordinator _team;
  bool _busy = false, _closed = false;
  Database get _db => _store._db;
  RebateRuntime._(this._store, this._lock, this._path, this._team);

  /// Fault injection is fixed on initial creation, never reset on reopen.
  static RebateRuntime open(
    File file, {
    int failedRepairs = 0,
    bool canPause = true,
    void Function(String)? observeInput,
  }) {
    if (failedRepairs < 0 || failedRepairs > 2) {
      throw ArgumentError.value(failedRepairs);
    }
    file.parent.createSync(recursive: true);
    final path = file.absolute.path;
    RandomAccessFile? lock;
    if (_writers.add(path)) {
      try {
        lock = File('$path.lock').openSync(mode: FileMode.append);
        lock.lockSync();
      } on FileSystemException {
        lock?.closeSync();
        lock = null;
        _writers.remove(path);
      }
    }
    ProjectStore? store;
    try {
      if (!file.existsSync() &&
          (lock == null ||
              lock.lengthSync() != 0 ||
              ['.team', '-wal', '-shm', '-journal'].any(
                (suffix) =>
                    FileSystemEntity.typeSync(
                      '$path$suffix',
                      followLinks: false,
                    ) !=
                    FileSystemEntityType.notFound,
              ))) {
        throw StateError('PROJECT_DATABASE_MISSING');
      }
      store = file.existsSync() || lock == null
          ? ProjectStore.open(file, _project)
          : ProjectStore.create(file, _project);
      if (lock != null && lock.lengthSync() == 0) {
        lock.writeStringSync(_project);
        lock.flushSync();
      }
      final executor = FixedInputExecutor.local(store, (text) {
        observeInput?.call(text);
        return _localProposal(text);
      });
      final team = TeamCoordinator(
        executor,
        principal: _owner,
        model: 'rebate-local-v1',
        maxTokens: 2048,
        approvedEndpoint: executor.messagesUri,
        costOf: (_) => 0,
      );
      final runtime = RebateRuntime._(store, lock, path, team);
      if (lock != null) runtime._initialize(failedRepairs, canPause);
      team._scope();
      return runtime;
    } catch (_) {
      store?.close();
      if (lock != null) {
        lock.closeSync();
        _writers.remove(path);
      }
      rethrow;
    }
  }

  void _initialize(int failures, bool safe) {
    if (_db.select('SELECT 1 FROM team_scope').isEmpty) {
      _team.configure(
        revision: 1,
        members: _members,
        sources: _sources(),
        budget: 3,
      );
    }
    if (_db.select('SELECT 1 FROM task WHERE id=?', [_cross]).isEmpty) {
      _store._transaction(() {
        _db.execute(_rebateSchema);
        _db.execute('INSERT INTO rebate_fixture VALUES (?,?)', [
          failures,
          safe ? 1 : 0,
        ]);
        _db.execute('INSERT INTO task VALUES (?,1,1,?,?)', [
          _cross,
          'QA',
          _team._scope().digest,
        ]);
      });
    }
  }

  void close() {
    if (_closed) return;
    if (_busy) throw StateError('ACTION_PENDING');
    _closed = true;
    _store.close();
    if (_lock != null) {
      _lock.closeSync();
      _writers.remove(_path);
    }
  }

  RebateView snapshot() {
    _db.execute('BEGIN');
    try {
      return _read();
    } finally {
      _db.execute('ROLLBACK');
    }
  }

  RebateView _read() {
    final scope = _team._scope();
    final artifacts = <Map<String, Object?>>[
      for (final a in _db.select('SELECT * FROM team_artifact ORDER BY seq'))
        {...a, 'body': scope.verifiedBody(a)},
    ];
    final sources = [
      for (final s in scope.sources)
        {...s, 'text': _store._read(s['blob'] as String)},
    ];
    final records = _db
        .select(
          'SELECT e.*, r.* FROM event e JOIN rebate_record r USING(seq) ORDER BY seq',
        )
        .toList();
    final calls = _db.select(
      '''SELECT a.task,a.epoch,a.run,a.dispatch_key,a.state AS action_state,c.id,c.state,c.cost,a.units,a.spent
      FROM action a LEFT JOIN model_call c USING(dispatch_key) ORDER BY a.seq''',
    ).toList();
    final waits = _db
        .select('SELECT * FROM rebate_wait ORDER BY opened')
        .toList();
    final pending = _store.pending();
    final questions = {
      for (final q in _db.select(
        'SELECT id FROM question WHERE decision IS NULL',
      ))
        q['id'] as String,
    };
    final target = _db.select('SELECT * FROM task WHERE id=?', [
      TeamStep.candidate.task,
    ]).single;
    final failed = _store._failures(TeamStep.candidate.task)['F-01'] ?? 0;
    final limit = 2 + records.where((r) => r['kind'] == 'extraRound').length;
    final reserved = calls
        .where((c) => ['queued', 'active'].contains(c['action_state']))
        .fold<int>(
          0,
          (sum, c) => sum + (c['units'] as int) - (c['spent'] as int),
        );
    final seq =
        _db.select('SELECT max(seq) AS n FROM event').single['n'] as int;
    final spent = _spent(_db);
    final fingerprint = _hash([
      scope.digest,
      artifacts.map((a) => a['digest']).toList(),
      _scopeText,
      _excluded,
      spent,
      calls.map((c) => [c['id'], c['cost']]).toList(),
    ]);
    final action = _next(
      scope,
      pending,
      questions,
      failed,
      limit,
      target,
      records,
      fingerprint,
    );
    return (
      sequence: seq,
      action: action,
      fingerprint: fingerprint,
      readOnly: _lock == null,
      owner: target['owner'] as String,
      epoch: target['epoch'] as int,
      failed: failed,
      limit: limit,
      spent: spent,
      reserved: reserved,
      questions: questions,
      pending: pending,
      sources: sources,
      artifacts: artifacts,
      records: records,
      calls: calls,
      waits: waits,
    );
  }

  RebateAction _next(
    _Scope scope,
    List<PendingCall> pending,
    Set<String> questions,
    int failed,
    int limit,
    Row target,
    List<Row> records,
    String fingerprint,
  ) {
    if (pending.isNotEmpty ||
        _db
            .select("SELECT 1 FROM event WHERE kind='missingReply'")
            .isNotEmpty) {
      return RebateAction.reconcile;
    }
    if (_db.select("SELECT 1 FROM event WHERE kind='revoked'").isNotEmpty ||
        questions.difference({_decision, 'D-02', 'waitCycle'}).isNotEmpty) {
      return RebateAction.blocked;
    }
    final plan = scope.latest(TeamStep.plan);
    if (plan == null) return RebateAction.propose;
    bool approved(Row row) => _db.select(
      'SELECT 1 FROM team_approval WHERE digest=? AND principal=?',
      [row['digest'], _owner],
    ).isNotEmpty;
    if (!approved(plan)) return RebateAction.activate;
    final ba = scope.latest(TeamStep.requirements);
    if (ba == null) return RebateAction.prepare;
    if (!approved(ba)) return RebateAction.decide;
    if (questions.contains(_decision)) return RebateAction.blocked;
    if (questions.contains('waitCycle')) return RebateAction.defer;
    if (failed >= limit) return RebateAction.grant;
    final candidate = scope.latest(TeamStep.candidate);
    if (candidate == null && scope.returned() != null) {
      return target['owner'] == _owner
          ? RebateAction.handBack
          : RebateAction.repair;
    }
    if (candidate == null || scope.latest(TeamStep.expectation) == null) {
      return RebateAction.prepare;
    }
    final review = scope.latest(TeamStep.review);
    if (review == null) return RebateAction.review;
    final body = scope.verifiedBody(review);
    if (body['candidate'] != candidate['digest']) return RebateAction.review;
    if (body['passed'] != true) {
      if (target['owner'] == _owner) return RebateAction.handBack;
      return target['epoch'] == 1 ? RebateAction.takeOver : RebateAction.repair;
    }
    if (scope.latest(TeamStep.summary) == null) return RebateAction.summarize;
    _verifyDelivery(scope);
    final signatures = records.where((r) => r['kind'] == 'signed');
    if (signatures.length > 1) throw StateError('INVALID_EVIDENCE');
    final signed = signatures.firstOrNull;
    if (signed == null) return RebateAction.sign;
    if (signed['subject'] != fingerprint || signed['actor'] != _owner) {
      throw StateError('INVALID_EVIDENCE');
    }
    return RebateAction.signed;
  }

  void _verifyDelivery(_Scope scope) {
    final r = scope.artifact(TeamStep.review),
        c = scope.artifact(TeamStep.candidate),
        s = scope.artifact(TeamStep.expectation);
    final summary = scope.artifact(TeamStep.summary)['body'] as _Json;
    final review = r['body'] as _Json;
    scope.artifact(TeamStep.plan, approved: true);
    scope.artifact(TeamStep.requirements, approved: true);
    if (review['passed'] != true ||
        review['candidate'] != c['digest'] ||
        review['seal'] != s['digest'] ||
        review['actual'] != (s['body'] as _Json)['expected'] ||
        review['actual'] != (c['body'] as _Json)['actual'] ||
        summary['review'] != r['digest'] ||
        summary['unverified'] != _excluded ||
        !(summary['scope'] as String).startsWith(_scopeText) ||
        _store.ready().isNotEmpty ||
        _store.pending().isNotEmpty) {
      throw StateError('INVALID_EVIDENCE');
    }
  }

  TeamAssignment _bind(TeamStep step) =>
      _team.bind(_members[step.role]!, step, _team._scope().target(step));
  QueuedAction _queue(TeamStep step) {
    final member = _bind(step);
    final existing = _store
        .ready()
        .where((t) => t.target == member.target)
        .firstOrNull;
    if (existing != null) return existing;
    final version = (_team._scope().lastVersion(step)?['version'] as int?) ?? 0;
    final id =
        '${step.name}-$version-${member.target.epoch}-${snapshot().sequence}';
    final receipt = member.queue(id, reservedUnits: 1);
    return _store
            .ready()
            .where((t) => t.key == receipt.dispatchKey)
            .firstOrNull ??
        (throw StateError('RECONCILING'));
  }

  Future<void> _run(TeamStep step) async {
    if (_bind(step).resumeDelivery() != null) return;
    final ticket = _queue(step);
    if (await _bind(step).execute(ticket) == null) {
      throw StateError('STALE_TARGET');
    }
  }

  /// Only a displayed action may be invoked; never substitute the next one on
  /// a second click. Receipt keys are stable for each displayed intent.
  Future<void> apply(RebateView displayed, {String reason = ''}) async {
    if (_closed || _lock == null) throw StateError('READ_ONLY');
    if (_busy) throw StateError('ACTION_PENDING');
    _busy = true;
    try {
      final view = snapshot();
      if (view.action != displayed.action ||
          view.sequence != displayed.sequence ||
          view.fingerprint != displayed.fingerprint) {
        throw StateError('STALE_TARGET');
      }
      final scope = _team._scope();
      final id = '${view.action.name}-${view.sequence}';
      final command = (actor: _owner, id: id);
      final candidate = (
        task: TeamStep.candidate.task,
        revision: 1,
        epoch: view.epoch,
      );
      const impl = TeamStep.candidate;
      switch (view.action) {
        case RebateAction.propose:
          await _run(TeamStep.plan);
        case RebateAction.activate:
          final plan = scope.artifact(TeamStep.plan);
          _team._confirm(
            id,
            TeamStep.plan,
            scope.target(TeamStep.plan),
            plan['digest'] as String,
            onConfirmed: (r) => _note(_db, r, _owner, '确认四角色计划、固定范围与本机模拟预算。'),
          );
          await _run(TeamStep.requirements);
        case RebateAction.decide:
          final digest =
              scope.artifact(TeamStep.requirements)['digest'] as String;
          _team._confirm(
            id,
            TeamStep.requirements,
            scope.target(TeamStep.requirements),
            digest,
            onConfirmed: (r) {
              _db.execute(
                'UPDATE question SET decision=? WHERE task=? AND id=? AND decision IS NULL',
                [digest, impl.task, _decision],
              );
              if (_db.updatedRows != 1) throw StateError('STALE_TARGET');
              _note(
                _db,
                r,
                _owner,
                'D-01@1 · 采纳 S02@1 §4，仅超出部分按 3%，不采用 S01@2 全额方案。',
              );
            },
          );
          await _prepareWorkers();
        case RebateAction.prepare:
          if (scope.latest(TeamStep.requirements) == null) {
            await _run(TeamStep.requirements);
          } else {
            await _prepareWorkers();
          }
        case RebateAction.review:
          await _run(TeamStep.review);
          if (snapshot().action == RebateAction.takeOver) _queue(impl);
        case RebateAction.takeOver:
          final old = _queue(impl);
          _team._executor.gate.takeOver(command, candidate, _owner);
          if (_team._executor.gate.start(old) != null) {
            throw StateError('STALE_TARGET');
          }
        case RebateAction.handBack:
          _team._executor.gate.takeOver(
            command,
            candidate,
            _members[impl.role]!,
          );
        case RebateAction.repair:
          await _run(impl);
        case RebateAction.summarize:
          await _run(TeamStep.summary);
        case RebateAction.defer:
        case RebateAction.grant:
        case RebateAction.sign:
          final why = reason.trim();
          if (why.isEmpty || why.length > 300) {
            throw StateError('REASON_REQUIRED');
          }
          final (kind, ref) = switch (view.action) {
            RebateAction.sign => ('signed', scope.target(TeamStep.summary)),
            RebateAction.grant => ('extraRound', candidate),
            _ => ('deferred', candidate),
          };
          _store._submit(command, ref, kind, [view.fingerprint, why], () {
            final check = _read();
            if (check.sequence != view.sequence ||
                check.action != view.action ||
                check.fingerprint != view.fingerprint) {
              throw StateError('STALE_TARGET');
            }
            final r = _store._event(
              ref,
              kind,
              subject: kind == 'extraRound' ? 'F-01' : view.fingerprint,
            );
            final detail = switch (view.action) {
              RebateAction.sign => '$_scopeText $_excluded',
              RebateAction.grant =>
                'F-01 追加一轮，累计上限 ${view.limit + 1}，仅 AC-02 修正与固定样例回归，预算 CNY 0.00。',
              _ => '跨季字段交负责人另行确认，保留 D-02；同季独立复核。',
            };
            if (kind == 'deferred') {
              _db.execute(
                'UPDATE question SET decision=? WHERE task=? AND id=? AND decision IS NULL',
                [r.sequence.toString(), TeamStep.review.task, 'waitCycle'],
              );
              if (_db.updatedRows != 1) throw StateError('STALE_TARGET');
              _db.execute('UPDATE rebate_wait SET resolved=? WHERE task=?', [
                r.sequence,
                _cross,
              ]);
            }
            _note(_db, r, _owner, '$detail 理由：$why');
            return r;
          });
        case RebateAction.signed:
        case RebateAction.blocked:
        case RebateAction.reconcile:
          throw StateError('BLOCKED');
      }
    } finally {
      _busy = false;
    }
  }

  Future<void> _prepareWorkers() async {
    final scope = _team._scope();
    const workers = [TeamStep.candidate, TeamStep.expectation];
    for (final step in workers) {
      if (scope.latest(step) == null) _bind(step).resumeDelivery();
    }
    final tickets = {
      for (final step in workers)
        if (scope.latest(step) == null) step: _queue(step),
    };
    final results = await Future.wait([
      for (final entry in tickets.entries)
        _bind(entry.key).execute(entry.value),
    ]);
    if (results.contains(null)) throw StateError('STALE_TARGET');
  }
}
