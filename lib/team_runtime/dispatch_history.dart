part of 'project_dispatch.dart';

// These are observations, not resumable runs. Nothing read here may assign a
// role, authorize a tool, approve a change, or advance the dispatcher.
typedef HistoryDesk = ({String seat, String? objective, String? state});
typedef _Finding = ({String state, String? detail});
typedef _Row = Map<String, Object?>;
typedef _Binding = ({
  bool candidate,
  TeamRole? role,
  String? specialist,
  String? permission,
});

class _Batch {
  _Batch(this.id, this.plan, this.at);
  final String id;
  TeamPlan plan;
  final DateTime? at;
  final workers = <String, List<AgentThread>>{};
  final findings = <String, _Finding>{};
  final revisions = <String>{};
  final received = <String>{};
  final qualified = <String>{};
  TeamAcceptance? acceptance;
  bool invitable = false;
  final receipts = <String, _Receipt>{};

  String? minutes(bool zh) {
    if (receipts.isEmpty) return null;
    final signed = receipts.values.where((r) => r.confirmed).length;
    final count = plan.orders.length;
    return [
      zh ? '项目启动会纪要 · 主持 M01' : 'Project kickoff minutes · M01',
      zh
          ? '已签收 $signed/$count。签收不代表交付或验收。'
          : '$signed/$count confirmed. This is not delivery or acceptance.',
      for (final seat in plan.orders.keys)
        '$seat · ${receipts[seat]?.label(zh) ?? (zh ? '未确认' : 'Unconfirmed')}',
    ].join('\n');
  }
}

// Equality of the set of AgentThread objects is not enough: a saved thread
// can be renamed, rebound, opened with different permissions or moved.
class _HistoryIndex {
  _HistoryIndex(this.members, this.mode, this.limit, this.book);
  final Map<AgentThread, _Binding> members;
  final bool? mode;
  final int? limit;
  final TeamHandbook book;
  bool complete = false;
}

class DispatchHistory {
  DispatchHistory._(this._dispatch);
  final ProjectDispatch _dispatch;
  Workspace get _workspace => _dispatch._workspace;
  final _desks = <Project, Map<AgentThread, HistoryDesk>>{};
  final _batches = <Project, Map<AgentThread, List<_Batch>>>{};
  final _shown = <Project, _HistoryIndex>{};
  final _recent = Expando<DispatchRun>();
  final _reading = <Project, Future<void>>{};

  // A new question that produces a clarification must not destroy the last
  // batch. Keep it by the actual PM, rather than the project's most recent PM.
  void _remember(DispatchRun wave, _Seat pm) {
    _recent[pm.thread] = wave;
  }

  bool isWorker(AgentThread t) {
    final p = t.project;
    final desk = _desks[p]?[t];
    if (desk == null || desk.seat == 'M01') return false;
    if (_canRead(p) &&
        _eligible(t, p) &&
        _shown[p]?.members[t] == _binding(t)) {
      return true;
    }
    _invalidate(p);
    return false;
  }

  static final _generated = RegExp(
    r'^([MBIQ]\d\d[a-z0-9]+) ([^·\n]+) · (\S.*)$',
  );
  static bool _named(AgentThread t) {
    final title = _generated.firstMatch(t.title);
    if (title == null || title[1]!.startsWith('M01')) return false;
    final job = TeamHandbook.current?.jobs[title[1]!.substring(0, 3)];
    return job != null && job.title == title[2];
  }

  bool _eligible(AgentThread t, Project p) =>
      t.project == p &&
      !t.archived &&
      !t.goneOnElsewhere &&
      _workspace.parentOf(t) == null &&
      t.kernel.id == 'claude-code' &&
      t.record?.cwd == p.path &&
      t.id == t.record?.id &&
      t.id != null &&
      (!t.isOpen ||
          t.session.kernelContext.cwd == p.path && t.session.sessionId == t.id);

  _Binding _binding(AgentThread t) {
    final specialist = _workspace.specialist(t);
    return (
      candidate:
          t.record!.teamParent != null || specialist != null || _named(t),
      role: _workspace.teamRole(t),
      specialist: specialist,
      permission: t.isOpen ? t.session.permissions?.selected.id : null,
    );
  }

  bool _canRead(Project p) =>
      _dispatch.allowed(p) &&
      p.host == null &&
      TeamHandbook.current != null &&
      Directory(p.path).isAbsolute &&
      Directory(p.path).existsSync();

  _HistoryIndex? _index(Project p) {
    final previous = _shown[p];
    if (_canRead(p)) {
      final members = {
        for (final t in _workspace.threads)
          if (_eligible(t, p)) t: _binding(t),
      };
      final mode = _workspace.teamMode(p), limit = _workspace.teamLimit(p);
      if (previous != null &&
          previous.mode == mode &&
          previous.limit == limit &&
          previous.book == TeamHandbook.current &&
          mapEquals(previous.members, members)) {
        return previous;
      }
      _invalidate(p);
      return _shown[p] = _HistoryIndex(
        members,
        mode,
        limit,
        TeamHandbook.current!,
      );
    }
    _invalidate(p);
    return null;
  }

  void _invalidate(Project p) {
    _shown.remove(p);
    _desks.remove(p);
    _batches.remove(p);
    _reading.remove(p);
  }

  // Called for the visible floor only. Catch up with listing, archiving and
  // switching projects, without opening an AgentThread or starting a kernel.
  Map<AgentThread, HistoryDesk> desks(Project p) {
    final index = _index(p);
    if (index != null &&
        !index.complete &&
        !loading(p) &&
        index.members.values.any((m) => m.candidate)) {
      unawaited(_restore(p, index));
    }
    return {...?_desks[p]};
  }

  // A title is editable. Name these candidates separately from the roster,
  // never count them as employees or route work or reports through them.
  int unverified(Project p) {
    if (!_canRead(p) || loading(p)) return 0;
    return _shown[p]?.members.keys
            .where(
              (t) =>
                  _named(t) &&
                  _workspace.teamRole(t) == null &&
                  _desks[p]?[t] == null,
            )
            .length ??
        0;
  }

  bool loading(Project p) => _reading.containsKey(p);
  Future<void> refresh(Project p) => _refresh(p);

  Future<void> _refresh(Project p, {AgentThread? only}) async {
    final index = _index(p);
    if (index == null) return;
    // A manual refresh must also see an append made during an automatic read.
    while (loading(p)) {
      await _reading[p];
      if (_index(p) != index) return;
    }
    final done = _restore(p, index, only: only);
    if (!_dispatch._disposed) _dispatch._historyChanged();
    await done;
  }

  Future<void> _restore(
    Project p,
    _HistoryIndex index, {
    AgentThread? only,
  }) async {
    final reading = _reading[p] = _read(p, index, only: only);
    try {
      await reading;
    } finally {
      if (_reading[p] == reading) {
        _reading.remove(p);
        if (!_dispatch._disposed) _dispatch._historyChanged();
      }
    }
  }

  @visibleForTesting
  Future<void> loaded(Project p) async => _reading[p];

  static final _question = RegExp(
    r'^(?:请你?|麻烦你?)?(?:帮我|给我)?(?:再|重新)?(?:按(?:照)?(?:各个|各|每个)?(?:席位|岗位|员工|成员|人员|工单)(?:分别|逐一)?'
    r'(?:汇总|总结|统计|查看|看看|看下|报告|汇报|同步|列出|梳理)(?:一下|下)?(?:已有|已收到|现有|目前|现在|当前|最新|本次|这批)?(?:的)?'
    r'(?:团队|员工|成员|工单)?(?:工作|任务|执行|完成|交付)?(?:情况|状态|进展|进度|成果|回报|汇报|完成度)'
    r'|(?:汇总|总结|统计|查看|看看|看下|说下|报告|汇报|同步|列出|梳理)?(?:一下|下)?'
    r'(?:目前|现在|当前|本次|这个|这个项目的?|本项目的?|项目的?)?(?:这批|下面的?|下边的?|以上的?|上述的?|刚才的?|各个|所有|各|各位|这些|已派发的?)?'
    r'(?:AI\s*)?(?:团队(?:成员|人员|员工)?|项目组(?:成员|人员)?|员工|成员|人员|岗位|席位|工单|同事|下属|组员|智能体|agents?)'
    r'(?:们)?(?:的)?(?:目前|当前|最新|现在|已有|现有)?(?:的)?(?:工作|任务|项目|执行|完成|回报|交付|处理|协作|汇报)?(?:的)?'
    r'(?:情况|状态|进展|进度|成果|回报|汇报|完成度|怎么样了?|如何了?|做得怎么样了?|做了什么|都在做什么|都做了什么|完成了吗)(?:怎么样了?|如何了?|到哪了|了吗|呢)?)(?:吧)?[。？?!！]*$'
    r'|^(?:please )?(?:(?:show|report|summari[sz]e|check|give me) )?(?:the |our |this )?(?:project )?(?:team|workers?|agents?|work orders?)\s+(?:progress|status|reports?|updates?)(?: by (?:seat|role))?[?.!]*$',
    caseSensitive: false,
  );

  // Null means ordinary chat. A recognized read never falls through to
  // planning, even if access is currently disabled or a record is unavailable.
  Future<String>? status(AgentThread pm, String text) {
    if (text.length > 120 || text.contains(RegExp(r'[\r\n]'))) return null;
    final zh = RegExp(r'[\u4e00-\u9fff]').hasMatch(text);
    if (!_question.hasMatch(
      text.trim().replaceAll(RegExp(r'[ \t]+'), zh ? '' : ' '),
    )) {
      return null;
    }
    return _answer(pm, pm.project, zh);
  }

  Future<String> _answer(AgentThread pm, Project p, bool zh) async {
    String label(String cn, String en) => zh ? cn : en;
    final unavailable = label(
      '当前会话没有可核实的团队批次。未重新派发。',
      'No verifiable team batch in this conversation. No assignments were sent.',
    );
    if (!pm.isOpen) return unavailable;
    final session = pm.session;
    final id = pm.id;
    bool valid() =>
        !_dispatch._disposed &&
        _dispatch.allowed(p) &&
        _dispatch.canLead(pm) &&
        pm.project == p &&
        pm.isOpen &&
        pm.session == session &&
        pm.id == id &&
        (pm.record == null ||
            pm.record!.id == id && pm.record!.cwd == p.path) &&
        !pm.goneOnElsewhere &&
        session.kernelContext.cwd == p.path;
    if (!valid()) {
      if (!_dispatch.allowed(p)) _invalidate(p);
      return label(
        '当前无权读取团队回报，未发起新任务。',
        'Team reports are unavailable with current permissions. No work was started.',
      );
    }
    if (session.loadingHistory) {
      return label(
        '本地历史仍在加载，请稍后再查。',
        'Local history is loading. Please try again.',
      );
    }
    final current = _dispatch.run(p);
    final wave = current?.at('M01') == pm && current!.active
        ? current
        : _recent[pm];
    if (wave != null &&
        wave.project == p &&
        wave._seats['M01']?.id == id &&
        wave._seats['M01']?.session == session &&
        (wave._plan == null || session.hasPrompt(wave._planTurn!))) {
      if (wave._plan == null) {
        return label(
          'M01 正在规划，尚无已派发工单。',
          'M01 is planning. No assignments yet.',
        );
      }
    } else {
      if (!_canRead(p) || !_eligible(pm, p)) return unavailable;
      try {
        final index = _index(p);
        await _refresh(p, only: pm);
        if (!valid() || session.loadingHistory || _index(p) != index) {
          return unavailable;
        }
      } on Object {
        return unavailable;
      }
    }
    return _progress(this, pm)?.render(zh) ?? unavailable;
  }

  ({String id, TeamPlan plan, Map<String, AgentThread> workers})?
  _kickoffRoster(AgentThread pm) {
    final p = pm.project;
    if (!_canRead(p) ||
        !_eligible(pm, p) ||
        !pm.isOpen ||
        !_dispatch.canLead(pm) ||
        _workspace.teamMode(p) != true ||
        _workspace.teamLimit(p) != null ||
        pm.session.permissions == null ||
        _recent[pm] != null) {
      return null;
    }
    // Opening saved seats or writing invitations can invalidate a read. Once
    // started, revalidate the exact captured members, never a replacement list.
    final active = _dispatch.kickoff._active[p];
    if (active != null && (active.pm != pm || active.run != null)) return null;
    if (active == null && _index(p) == null) return null;
    final saved = _batches[p]?[pm]?.lastOrNull;
    if (active == null && saved?.invitable != true) return null;
    final id = active?.batch ?? saved!.id;
    final plan = active?.plan ?? saved!.plan;
    if (!pm.session.hasPrompt(id)) return null;
    final workers = <String, AgentThread>{};
    final ids = {pm.id};
    for (final order in plan.orders.values) {
      final seat = order.seat;
      final t = active != null
          ? active.seats[seat]?.thread
          : saved!.workers[seat]?.singleOrNull;
      if (t == null ||
          !_eligible(t, p) ||
          t.kernel != pm.kernel ||
          t.record!.teamParent != pm.id ||
          !_dispatch._member(t, p, order.job.zone) ||
          _workspace.specialist(t) != seat ||
          !ids.add(t.id) ||
          t.isOpen &&
              t.session.permissions?.selected.id !=
                  pm.session.permissions?.selected.id) {
        return null;
      }
      workers[seat] = t;
    }
    if (_workspace.threads.where((t) => ids.contains(t.id)).length !=
        ids.length) {
      return null;
    }
    return (id: id, plan: plan, workers: workers);
  }

  Future<void> _read(
    Project p,
    _HistoryIndex index, {
    AgentThread? only,
  }) async {
    final listed = index.members;
    final byId = {for (final t in listed.keys) t.record!.id: t};
    final batches = <AgentThread, List<_Verification>>{};
    bool current(AgentThread t) =>
        _shown[p] == index &&
        _canRead(p) &&
        _eligible(t, p) &&
        listed[t] == _binding(t) &&
        _workspace.threads.contains(t);
    Future<List<_Verification>> plans(AgentThread pm) async {
      if (!current(pm) ||
          pm.record!.teamParent != null ||
          _workspace.specialist(pm) != null ||
          _workspace.teamRole(pm) != null &&
              _workspace.teamRole(pm) != TeamRole.pm) {
        return const [];
      }
      return batches[pm] ??= _plans(await _turns(pm.record!, manager: true));
    }

    if (byId.length == listed.length) {
      if (only != null && listed.containsKey(only)) await plans(only);
      // A previously verified PM may no longer have any listed workers. Do
      // not turn a manual refresh into a scan of unrelated conversations.
      if (only == null) {
        for (final pm in _batches[p]?.keys ?? const <AgentThread>[]) {
          await plans(pm);
        }
      }
      for (final MapEntry(key: t, value: binding) in listed.entries) {
        if (!binding.candidate || t == only) continue;
        if (!current(t)) break;
        final hint = t.record!.teamParent;
        if (hint != null &&
            (!byId.containsKey(hint) || only != null && hint != only.id)) {
          continue;
        }
        try {
          final turns = await _turns(t.record!, manager: false);
          if (turns.isEmpty || !current(t)) continue;
          final first = turns.first;
          final parent = first.from;
          final pm = byId[parent];
          if (first.kickoff ||
              pm == null ||
              pm == t ||
              pm.kernel != t.kernel ||
              hint != null && parent != hint ||
              only != null && pm != only) {
            continue;
          }
          final packet = TeamPlan.report(first.text);
          final seat = packet['seat'] as String;
          if (!TeamPlan.isSeat(seat) || packet['reviewer'] != 'M01') continue;
          final job = index.book.jobs[seat.substring(0, 3)];
          if (job == null ||
              !job.stages.containsKey(packet['stage']) ||
              binding.specialist != null && binding.specialist != seat ||
              binding.role != null && binding.role != job.zone) {
            continue;
          }
          final waves = await plans(pm);
          final matches = waves.where((record) {
            final wave = record.wave;
            final order = wave.plan.orders[seat];
            if (order == null || !_matches(order, packet, wave.plan)) {
              return false;
            }
            if (first.batch != null) return first.batch == wave.id;
            if (waves.length > 1 && waves.any((next) => next.wave.at == null)) {
              return false;
            }
            // Old packets name only the PM. The same order reused in another
            // round belongs to the most recent plan preceding its first send.
            if (first.at == null || wave.at == null) return waves.length == 1;
            return !first.at!.isBefore(wave.at!) &&
                !waves.any(
                  (next) =>
                      next.wave.at != null &&
                      next.wave.at!.isAfter(wave.at!) &&
                      !first.at!.isBefore(next.wave.at!),
                );
          }).toList();
          if (matches.length == 1) matches.single.employee(t, seat, turns);
        } on Object {
          // One unreadable, malformed or stale conversation never joins a run.
        }
      }
    }
    if (_shown[p] != index || _index(p) != index) return;
    final verified = <AgentThread, List<_Batch>>{
      if (only != null) ...?_batches[p],
    };
    if (only != null) verified.remove(only);
    for (final entry in batches.entries) {
      if (entry.value.isEmpty) continue;
      try {
        verified[entry.key] = [for (final v in entry.value) v.finish()];
      } on Object {
        // A projection can itself fail schema validation. Do not fall back
        // from an unreadable latest batch to an older invitable one.
        verified.remove(entry.key);
      }
    }
    final desks = <AgentThread, HistoryDesk>{};
    for (final MapEntry(key: pm, value: waves) in verified.entries) {
      for (final wave in waves) {
        for (final MapEntry(key: id, value: seats) in wave.workers.entries) {
          if (seats.length != 1) continue;
          desks[pm] = (
            seat: 'M01',
            objective: TeamPlan.statusSnippet(pm.title, true),
            state: null,
          );
          desks[seats.single] = (
            seat: id,
            objective: wave.plan.orders[id]!.objective,
            state: wave.findings[id]?.state,
          );
        }
      }
    }
    if (only == null) index.complete = true;
    _batches[p] = verified;
    _desks[p] = desks;
  }

  static bool _matches(
    WorkOrder order,
    Map packet,
    TeamPlan plan, {
    String? stage,
  }) {
    final source = packet['sources'];
    return packet['seat'] == order.seat &&
        packet['stage'] == (stage ?? order.stage) &&
        packet['reviewer'] == 'M01' &&
        packet['objective'] == order.objective &&
        packet['criterion'] == order.criterion &&
        source is Map &&
        source.length == 1 &&
        source['U1'] == order.source &&
        (order.target == null ||
            packet['authorCriterion'] ==
                plan.orders[order.target]!.criterion) &&
        (stage != null ||
            !packet.keys.any(
              const {'sealed', 'candidate', 'revision', 'author'}.contains,
            ));
  }

  static List<_Verification> _plans(List<_Turn> turns) {
    final waves = <_Verification>[];
    for (final turn in turns) {
      try {
        if (!turn.planning) {
          if (turn.from == null &&
              waves.isNotEmpty &&
              (turn.batch == null || turn.batch == waves.last.wave.id)) {
            waves.last.manager(turn);
          }
          continue;
        }
        if (turn.failed || turn.reply == null) {
          if (waves.isNotEmpty) waves.last.superseded = true;
          continue;
        }
        final plan = TeamPlan.parse(turn.reply!, turn.text, null);
        if (plan != null) waves.add(_Verification(turn, plan));
      } on Object {
        // Only an explicit clarification preserves the prior invitation. A
        // malformed later plan is not permission to reuse an older roster.
        if (turn.planning && waves.isNotEmpty) waves.last.superseded = true;
      }
    }
    return waves;
  }

  static Future<List<_Turn>> _turns(
    SessionRecord record, {
    required bool manager,
  }) async {
    final path = record.path;
    if (path == null ||
        !path.endsWith('/${record.id}.jsonl') ||
        !TeamKickoff._id.hasMatch(record.id) ||
        await FileSystemEntity.type(path, followLinks: false) !=
            FileSystemEntityType.file) {
      return const [];
    }
    try {
      final page = await ClaudeStorage.readPage(
        record,
        turns: manager ? 32 : 12,
      );
      if (!manager && page.earlier != null) return const [];
      final turns = <_Turn>[];
      _Turn? current;
      for (final row in page.entries) {
        if (!const {'user', 'assistant'}.contains(row['type'])) continue;
        if (row['sessionId'] != record.id ||
            row['cwd'] != record.cwd ||
            row['isSidechain'] == true ||
            row['parent_tool_use_id'] != null ||
            row['uuid'] is! String) {
          return const [];
        }
        if (row['type'] == 'user') {
          if (row['message'] case {'content': final List blocks}
              when blocks.any((b) => b is Map && b['type'] == 'tool_result')) {
            current?.failed = true;
          }
          current = _Turn.parse(row);
          if (current == null || !manager && current.from == null) {
            if (!manager) {
              if (turns.isNotEmpty) turns.last.interrupted = true;
              break;
            }
            continue;
          }
          turns.add(current);
        } else {
          current?.append(row);
        }
      }
      return turns;
    } on Object {
      return const [];
    }
  }
}

// Unlike mapEquals/listEquals this checks nested JSON values as well. The
// order of object keys is immaterial, array order and all field names matter.
bool _samePacket(Object? a, Object? b) {
  if (a is Map && b is Map) {
    return a.length == b.length &&
        a.keys.every((k) => b.containsKey(k) && _samePacket(a[k], b[k]));
  }
  if (a is List && b is List) {
    return a.length == b.length &&
        a.asMap().keys.every((i) => _samePacket(a[i], b[i]));
  }
  return a == b;
}

// All raw packets, comparisons and QA evidence are scoped to a single read.
// Only finish()'s projection can enter the history cache.
class _Verification {
  _Verification(this.planning, TeamPlan plan)
    : wave = _Batch(planning.id, plan, planning.at);
  final _Turn planning;
  final _Batch wave;
  final _evidence = <String, _Delivery>{};
  final _outcomes = <String, String>{};
  final _coordination = <_Turn>[];
  _Turn? _review;
  _Row? _packet;
  String? _meeting;
  bool _invited = false, _mixed = false, superseded = false;
  late String _previous = wave.id;
  int _reviews = 0;

  void manager(_Turn turn) {
    if (turn.coordination) {
      // QA may return the author before M01's first acceptance. Its revision
      // then binds to the last coordination, which was not itself a review.
      if (planning.normal && _review == null) _coordination.add(turn);
      return;
    }
    _reviews++;
    _previous = _review?.id ?? _coordination.lastOrNull?.id ?? wave.id;
    _review = turn;
    _packet = null;
    final packet = TeamPlan.report(turn.text);
    final reports = packet['reports'];
    if (packet['understanding'] != wave.plan.understanding ||
        packet['scope'] != wave.plan.scope ||
        reports is! Map ||
        reports.length != wave.plan.orders.length) {
      return;
    }
    final records = <String, String>{};
    for (final order in wave.plan.orders.values) {
      final entry = reports[order.seat];
      if (entry is! Map ||
          entry['objective'] != order.objective ||
          entry['source'] != order.source ||
          entry['criterion'] != order.criterion ||
          entry['report'] is! Map ||
          entry['evidenceReady'] is! bool) {
        return;
      }
      if (entry['evidenceReady'] == false) {
        records[order.seat] = switch (entry['report']['status']) {
          'skipped' => 'skipped',
          'failed' => 'failed',
          _ => 'blocked',
        };
      }
    }
    _outcomes
      ..clear()
      ..addAll(records);
    _packet = packet;
  }

  final _assigned = <String, _Turn>{};

  void employee(AgentThread t, String seat, List<_Turn> turns) {
    final employees = wave.workers[seat] ??= [];
    employees.add(t);
    if (employees.length != 1) {
      _assigned.remove(seat);
      _evidence.remove(seat);
      wave.findings.remove(seat);
      wave.receipts.remove(seat);
      return;
    }
    final order = wave.plan.orders[seat]!;
    final work = turns.takeWhile((turn) => !turn.kickoff).toList();
    final delivery = _Delivery(work.first);
    final finding = delivery.read(order, wave.plan, work);
    if (planning.normal && _business(order) && !delivery.code) {
      _assigned[seat] = work.first;
    }
    wave.findings[seat] = finding;
    if (finding.state != 'unknown') _evidence[seat] = delivery;
    if (turns.length == work.length) return;
    _invited = true;
    if (turns.length != work.length + 1 || !turns.last.kickoff) {
      _mixed = true;
      if (turns.skip(work.length).any((turn) => !turn.kickoff)) {
        delivery.verified = false;
      }
      return;
    }
    final turn = turns.last;
    if (turn.batch != wave.id ||
        turn.from != turns.first.from ||
        turns.first.batch != wave.id) {
      return;
    }
    try {
      final body = TeamPlan.report(turn.text);
      final meeting = (body['receipt'] as Map)['meeting'] as String;
      if (!TeamKickoff._id.hasMatch(meeting)) return;
      final expected = {
        'meeting': meeting,
        'batch': wave.id,
        'seat': seat,
        'role': order.job.id,
        'dependsOn': [...order.dependsOn, ?order.target],
        'firstDelivery': order.job.stages[order.stage]!.fields,
      };
      if (!_samePacket(body, {
        'stage': 'kickoff',
        'objective': order.objective,
        'receipt': expected,
      })) {
        return;
      }
      _meeting ??= meeting;
      if (_meeting != meeting) _mixed = true;
      if (turn.failed || turn.reply == null) {
        wave.receipts[seat] = _Receipt.failed;
        return;
      }
      wave.receipts[seat] = _Receipt.invalid;
      final data = TeamPlan.report(turn.reply!);
      final blocker = data.remove('blocker');
      if (!_samePacket(data, expected)) return;
      wave.receipts[seat] = switch (blocker) {
        'none' => _Receipt.ready,
        'input' => _Receipt.input,
        'dependency' => _Receipt.dependency,
        'decision' => _Receipt.decision,
        'scope' => _Receipt.scope,
        _ => _Receipt.invalid,
      };
    } on Object {
      // Sending even one invitation consumes this batch; never retain prose.
    }
  }

  // A PM packet can name earlier work, not necessarily the set of peers on
  // the original brief. Check each seat against the actual dispatch instead.
  Map<String, ({String? to, String? quote})> _routes(_Turn turn) {
    final body = TeamPlan.report(turn.text);
    final blockers = body['blockers'];
    if (!turn.follows(planning) ||
        body.length != 3 ||
        body['stage'] != 'coordinate' ||
        body['roles'] is! Map ||
        blockers is! List ||
        blockers.isEmpty) {
      throw const FormatException();
    }
    final recipients = <String, Set<String>>{};
    for (final blocker in blockers.cast<Map>()) {
      final seat = blocker['seat'] as String;
      final work = _evidence[seat];
      final peers = (blocker['peers'] as List).cast<String>();
      final allowed = peers.toSet();
      if (work == null ||
          work.batch != wave.id ||
          work.gaps.isEmpty ||
          !work.first.follows(planning) ||
          !turn.follows(work.first) ||
          blocker.length != 3 ||
          !_samePacket(blocker['gaps'], [
            for (final gap in work.gaps.entries)
              {'id': gap.key, 'question': gap.value},
          ]) ||
          allowed.length != peers.length ||
          work.gaps.keys.any(recipients.containsKey)) {
        throw const FormatException();
      }
      for (final peer in allowed) {
        final other = _assigned[peer];
        if (peer == seat ||
            other == null ||
            other.batch != wave.id ||
            other.at == null ||
            other.at!.isBefore(planning.ended!) ||
            other.at!.isAfter(turn.at!)) {
          throw const FormatException();
        }
      }
      for (final id in work.gaps.keys) {
        recipients[id] = allowed;
      }
    }
    return TeamPlan.routes(turn.reply!, recipients, planning.text);
  }

  // Join only after all unique employee records are known. A revise body is
  // a claim, not proof: reconstruct every answer from the recipient's own
  // transcript (or an exact PM quote), in the original gap order.
  void _verifyCoordination() {
    final claims = _evidence.entries.where((e) => e.value.resolution != null);
    if (claims.isEmpty) return;
    final ids = <String>{}, ambiguous = <String>{};
    for (final first in _assigned.values) {
      if (!ids.add(first.id)) ambiguous.add(first.id);
    }
    final routes = <String, ({_Turn turn, String? to, String? quote})?>{};
    for (final turn in _coordination) {
      try {
        for (final entry in _routes(turn).entries) {
          routes[entry.key] = routes.containsKey(entry.key)
              ? null
              : (turn: turn, to: entry.value.to, quote: entry.value.quote);
        }
      } on Object {
        // Missing or malformed routing cannot authorize any revision.
      }
    }
    final rejected = <String>{};
    for (final MapEntry(key: seat, value: work) in claims) {
      final revise = work.resolution!;
      final answers = <_Row>[];
      for (final gap in work.gaps.entries) {
        final route = routes[gap.key];
        if (route == null || route.to == null || !revise.follows(route.turn)) {
          break;
        }
        var answer = route.quote;
        if (route.to != 'M01') {
          final peer = _evidence[route.to];
          final actual = peer?.answers[gap.key];
          if (peer == null ||
              !peer.verified ||
              !peer.first.follows(planning) ||
              peer.revised ||
              actual == null ||
              actual.from != seat ||
              actual.question != gap.value ||
              !actual.turn.follows(route.turn) ||
              !revise.follows(actual.turn)) {
            break;
          }
          answer = actual.answer;
        }
        answers.add({
          'id': gap.key,
          'from': route.to,
          'question': gap.value,
          'answer': answer,
        });
      }
      if (ambiguous.contains(work.first.id) ||
          answers.length != work.gaps.length ||
          !_samePacket(TeamPlan.report(revise.text), {
            'stage': 'revise',
            'seat': seat,
            'answers': answers,
          })) {
        rejected.add(seat);
      }
    }
    // A worker can also answer other workers' questions. Never let the order
    // of the catalog determine which of those independent answers exist.
    for (final seat in rejected) {
      final work = _evidence[seat]!;
      work.verified = false;
      wave.findings[seat] = work.blocked!;
    }
  }

  // Verify the employee's own record and the exact inputs it consumed, even
  // when the PM has not reviewed this batch. A blocked report can be genuine
  // without being eligible for downstream use.
  bool _verified(WorkOrder order, _Delivery work) {
    if (!work.verified ||
        !work.received ||
        work.report == null ||
        work.batch != wave.id ||
        planning.at == null ||
        planning.ended == null ||
        planning.ended!.isBefore(planning.at!) ||
        work.start == null ||
        work.start!.isBefore(planning.ended!) ||
        work.at == null ||
        work.at!.isBefore(work.start!) ||
        work.end == null ||
        work.end!.isBefore(work.at!)) {
      return false;
    }
    if (order.target case final target?) {
      if (!work.ready || !wave.qualified.contains(target)) return false;
      final author = _evidence[target]!;
      return work.revised == author.revised &&
          !work.at!.isBefore(author.end!) &&
          _samePacket(work.candidate, author.report);
    }
    for (final dep in order.dependsOn) {
      if (!wave.qualified.contains(dep)) return false;
      final input = _evidence[dep]!;
      if (work.inputsAt == null || work.inputsAt!.isBefore(input.end!)) {
        return false;
      }
      final value = work.inputs?[dep];
      if (wave.plan.orders[dep]!.target == null) {
        if (!_samePacket(value, input.report)) return false;
      } else if (value is! Map ||
          value.length != 3 ||
          value['status'] != 'draft' ||
          value['reviewed'] != true ||
          !const {
            '独立复核符合',
            'Independent review passed',
          }.contains(value['summary'])) {
        return false;
      }
    }
    return true;
  }

  _Batch finish() {
    if (_mixed) wave.receipts.clear();
    _verifyCoordination();
    for (final entry in _evidence.entries) {
      if (entry.value.received) wave.received.add(entry.key);
      if (entry.value.revised) wave.revisions.add(entry.key);
    }
    for (final entry in _outcomes.entries) {
      final result = wave.findings[entry.key];
      if (entry.value == 'skipped' && !wave.workers.containsKey(entry.key)) {
        wave.findings[entry.key] = (state: 'skipped', detail: null);
      } else if (result != null && entry.value != 'skipped') {
        // A negative host check can downgrade a draft, never supply evidence.
        wave.findings[entry.key] = (
          state: entry.value,
          detail: entry.value == 'blocked' ? result.detail : null,
        );
      }
    }
    final plan = wave.plan;
    for (final seat in plan.dependencyOrder) {
      final work = _evidence[seat];
      if (work == null) continue;
      work.verified = _verified(plan.orders[seat]!, work);
      if (work.verified &&
          work.ready &&
          wave.findings[seat]?.state == 'reported') {
        wave.qualified.add(seat);
      }
    }
    try {
      wave.acceptance = _acceptance();
    } on Object {
      // Never use a previous review to cover an invalid latest conclusion.
    }
    // The original U1 excerpts may contain credentials or code. They are
    // needed above for exact matches only; a saved plan is not dispatchable.
    // Keep the original public objective for kickoff, or disallow invitations
    // if a field has to be withheld. Never use a truncated objective to route.
    var withheld = false;
    String public(String text, String fallback) {
      if (TeamPlan.statusSnippet(text, true) !=
              TeamPlan.statusSnippet(text, false) ||
          text.contains('```')) {
        withheld = true;
        return fallback;
      }
      return text;
    }

    wave.plan = TeamPlan.parse(
      jsonEncode({
        'status': 'confirmed',
        'understanding': public(plan.understanding, 'M01'),
        'scope': public(plan.scope, 'M01'),
        'jobs': [
          for (final o in plan.orders.values)
            {
              'seat': o.seat,
              'stage': o.stage,
              'objective': public(o.objective, o.seat),
              'criterion': public(o.criterion, o.seat),
              'source': 'U1',
              'target': o.target,
              if (o.dependsOn.isNotEmpty) 'dependsOn': o.dependsOn.toList(),
            },
        ],
      }),
      'U1',
      null,
    )!;
    wave.invitable =
        !_invited &&
        !superseded &&
        !withheld &&
        planning.normal &&
        wave.acceptance?.verdict == '通过' &&
        wave.findings.values.every((f) => f.state == 'reported');
    return wave;
  }

  TeamAcceptance? _acceptance() {
    final turn = _review, packet = _packet;
    final plan = wave.plan;
    if (turn == null ||
        packet == null ||
        turn.failed ||
        !turn.terminal ||
        turn.reply == null ||
        turn.batch != wave.id ||
        turn.at == null ||
        turn.ended == null ||
        turn.ended!.isBefore(turn.at!) ||
        planning.ended == null ||
        planning.at == null ||
        planning.ended!.isBefore(planning.at!) ||
        packet['task'] != planning.text ||
        packet.keys.any(
          (k) => !const {
            'task',
            'understanding',
            'scope',
            'reports',
            'revision',
            'rework',
            'exchanges',
          }.contains(k),
        ) ||
        wave.received.length != plan.orders.length) {
      return null;
    }
    final revision = packet['revision'] as String?;
    final rework = packet['rework'];
    if (revision != null) {
      if (_reviews > 2 ||
          revision != '$_previous:acceptance' ||
          rework is! Map ||
          rework.isEmpty ||
          !wave.revisions.containsAll(rework.keys)) {
        return null;
      }
    } else if (_reviews != 1 ||
        packet.containsKey('revision') ||
        packet.containsKey('rework') ||
        wave.revisions.isNotEmpty) {
      return null;
    }
    final reports = <String, _Row>{};
    for (final order in plan.orders.values) {
      final seat = order.seat;
      final work = _evidence[seat]!;
      final report = work.report;
      final entry = (packet['reports'] as Map)[seat] as _Row;
      if (!work.verified ||
          report == null ||
          work.end!.isAfter(turn.at!) ||
          work.ready != entry['evidenceReady'] ||
          entry.length !=
              5 + (order.dependsOn.isEmpty ? 0 : 1) + (work.ready ? 0 : 1) ||
          !work.ready && entry['issue'] is! String ||
          !_samePacket(
            entry['dependsOn'],
            order.dependsOn.isEmpty ? null : order.dependsOn.toList(),
          )) {
        return null;
      }
      final expected = order.target == null
          ? report
          : {
              'status': report['status'],
              'summary': report['summary'],
              'reviewed': true,
            };
      if (!_samePacket(entry['report'], expected)) return null;
      reports[seat] = entry;
    }
    final validated = revision == null
        ? turn.reply!
        : jsonEncode(TeamPlan.report(turn.reply!, revision: revision));
    return plan.acceptance(validated, reports);
  }
}

bool _business(WorkOrder order) =>
    order.job.zone == TeamRole.ba || order.job.zone == TeamRole.implementation;

typedef _Reply = ({_Turn turn, String from, String question, String answer});

class _Delivery {
  _Delivery(this.first);
  final _Turn first;
  final gaps = <String, String>{};
  final answers = <String, _Reply?>{};
  _Turn? resolution;
  _Finding? blocked;
  bool code = false;
  bool received = false, revised = false, ready = false, verified = true;
  String? batch;
  DateTime? start, inputsAt, at, end;
  _Row? report, inputs;
  Object? candidate;

  void _answer(_Turn turn, _Row packet) {
    try {
      final questions = (packet['questions'] as List).cast<Map>();
      final ids = questions.map((q) => q['id'] as String).toSet();
      if (packet.length != 3 ||
          questions.length != ids.length ||
          questions.any(
            (q) =>
                q.length != 3 ||
                q['from'] is! String ||
                q['question'] is! String,
          )) {
        return;
      }
      final replies = TeamPlan.answers(turn.reply!, ids);
      for (final q in questions) {
        final id = q['id'] as String;
        answers[id] = answers.containsKey(id)
            ? null
            : (
                turn: turn,
                from: q['from'] as String,
                question: q['question'] as String,
                answer: replies[id]!,
              );
      }
    } on Object {
      // A blocked or malformed answer supplies no evidence for another order.
    }
  }

  _Finding read(WorkOrder order, TeamPlan plan, List<_Turn> turns) {
    const unknown = (state: 'unknown', detail: null);
    _Finding result = unknown;
    var asked = false;
    _Row? sealed;
    start = first.at;
    batch = first.batch;
    for (final (i, turn) in turns.indexed) {
      if (turn.interrupted) verified = false;
      if (turn.from != first.from || turn.batch != batch) return unknown;
      final packet = TeamPlan.report(turn.text);
      if (packet['seat'] != order.seat) return unknown;
      final stage = packet['stage'];
      final review = stage == 'review';
      if (i > 0) {
        final prior = turns[i - 1];
        if (turn.at == null ||
            prior.ended == null ||
            turn.at!.isBefore(prior.ended!)) {
          verified = false;
        }
        if (stage == 'answer' && order.target == null) {
          // An answer does not replace this seat's own delivery.
          if (turn.failed || turn.reply == null) {
            verified = false;
          } else {
            _answer(turn, packet);
          }
          continue;
        }
        if (stage == 'revise' && asked) {
          asked = false;
        } else if (stage == 'revise' &&
            gaps.isNotEmpty &&
            resolution == null &&
            !revised) {
          // Provisional until the original PM route and replies are joined.
          resolution = turn;
          blocked = result;
        } else if (review &&
            order.target != null &&
            packet['author'] == order.target &&
            DispatchHistory._matches(order, packet, plan, stage: 'review')) {
          if (result.state != 'pending' && packet['revision'] == null) {
            return unknown;
          }
          if (sealed == null || !_samePacket(sealed, packet['sealed'])) {
            verified = false;
          }
          candidate = packet['candidate'];
        } else if (stage != 'rework' ||
            order.target != null ||
            packet['originalStage'] != order.stage ||
            packet['revision'] == null ||
            !DispatchHistory._matches(order, packet, plan, stage: 'rework')) {
          return unknown;
        }
        if (packet['revision'] != null) {
          if (revised ||
              packet['revision'] != '${prior.id}:$stage' ||
              stage != 'rework' && !(review && i == 2)) {
            return unknown;
          }
          revised = true;
        }
      }
      if (packet.containsKey('code')) {
        code = true;
        verified = false;
      }
      if (stage != 'revise') {
        inputs = packet['inputs'] as _Row?;
        inputsAt = turn.at;
      }
      if ((inputs?.length ?? 0) != order.dependsOn.length) verified = false;
      at = turn.at;
      end = turn.ended;
      received = false;
      final previous = report;
      report = null;
      if (turn.failed) {
        received = turn.hasAssistant;
        return (state: 'failed', detail: null);
      }
      if (turn.reply == null) return unknown;
      try {
        final data = TeamPlan.report(
          turn.reply!,
          revision: packet['revision'] as String?,
        );
        if (i == 0 && data.containsKey('ask')) {
          TeamPlan.questions(
            data,
            (packet['peers'] as List).cast<String>().toSet(),
          );
          asked = true;
          result = (state: 'pending', detail: null);
          continue;
        }
        if (packet.containsKey('code')) data.remove('patch');
        ready = order.evidenced(data, review: review);
        if (i == 0 &&
            !code &&
            _business(order) &&
            data['status'] == 'blocked') {
          for (final (index, question)
              in order.blockingQuestions(data).indexed) {
            gaps['${first.id}:$index'] = question;
          }
        }
        if (stage == 'rework' &&
            (previous == null ||
                ProjectDispatch._unchanged(order, previous, data))) {
          verified = false;
        }
        if (ready && order.target != null && !review) {
          sealed = data;
          result = (state: 'pending', detail: null);
          continue;
        }
        received = true;
        report = data;
        result = (
          state: ready ? 'reported' : 'blocked',
          detail: order.job.zone == TeamRole.qa || packet.containsKey('code')
              ? null
              : TeamPlan.statusSnippet(data['summary'] as String, true),
        );
      } on Object {
        return unknown;
      }
    }
    return result;
  }
}

// Only the active branch's top-level user/assistant pairs. A transcript may
// have been forked or edited. Neither the visible title nor a pasted envelope
// establishes provenance: require the separate host note and matching plan.
class _Turn {
  _Turn(
    this.id,
    this.at,
    this.text,
    this.from,
    this.batch,
    this.planning,
    this.normal,
    this.kickoff,
    this.coordination,
  );
  final String id, text;
  final DateTime? at;
  final String? from, batch;
  final bool planning, normal, kickoff, coordination;
  bool failed = false,
      interrupted = false,
      terminal = false,
      hasAssistant = false;
  String? reply;
  DateTime? ended;

  bool follows(_Turn prior) =>
      !failed &&
      !interrupted &&
      reply != null &&
      at != null &&
      ended != null &&
      !ended!.isBefore(at!) &&
      prior.ended != null &&
      !at!.isBefore(prior.ended!);

  static final _batch = RegExp(
    r'\n\[baocode-team:([a-zA-Z0-9_-]{1,128})\]</system-reminder>$',
  );
  static final _meeting = RegExp(
    r'\n\[baocode-kickoff:([a-zA-Z0-9_-]{1,128})\]</system-reminder>$',
  );
  static _Turn? parse(_Row row) {
    if (row['isMeta'] == true ||
        row['isSynthetic'] == true ||
        row['origin'] != null ||
        row['isCompactSummary'] == true ||
        row['isVisibleInTranscriptOnly'] == true) {
      return null;
    }
    final message = row['message'] as Map;
    final content = message['content'];
    if (message['role'] != 'user' || content is! List || content.length < 2) {
      return null;
    }
    final texts = <String>[];
    for (final block in content) {
      if (block is! Map ||
          block['type'] != 'text' ||
          block['text'] is! String) {
        return null;
      }
      texts.add((block['text'] as String).trim());
    }
    var body = texts.removeLast();
    if (texts.any(
      (v) =>
          !v.startsWith('<system-reminder>') ||
          !v.endsWith('</system-reminder>'),
    )) {
      return null;
    }
    final note = texts.first;
    final envelope = ClaudeTranslator.agentMessage(body);
    final team =
        envelope != null &&
        envelope.session == null &&
        const {'AI Team', 'AI 团队'}.contains(envelope.from);
    final assignment =
        note.startsWith('<system-reminder>这是一次独立的团队任务。') ||
        note.startsWith(
          '<system-reminder>This is a self-contained team assignment.',
        );
    final planning =
        (envelope == null || team) &&
        note.contains('M01 项目经理 · ') &&
        note.contains('"jobs"');
    final worker = envelope?.from == 'M01' && envelope?.session != null;
    final review =
        team &&
        assignment &&
        (note.contains('请作为原项目经理独立验收以下资料') ||
            note.contains(
              'As the original PM, assess the evidence for each criterion',
            ));
    const coordinationMarker = 'M01 · 项目阻塞协调';
    final coordination =
        team && assignment && note.contains(coordinationMarker);
    if (coordination &&
        (planning ||
            review ||
            coordinationMarker.allMatches(note).length != 1)) {
      return null;
    }
    final kickoff =
        worker && note.startsWith('<system-reminder>原项目经理 M01 主持项目启动会。');
    if (!planning &&
        !review &&
        !coordination &&
        !(worker && assignment) &&
        !kickoff) {
      return null;
    }
    if (texts.any(
      (note) =>
          note.contains('selected CRM connector') ||
          note.contains('from the phone'),
    )) {
      return null;
    }
    if ((worker || review || coordination) && texts.length != 1) return null;
    final marker = (kickoff ? _meeting : _batch).firstMatch(note)?[1];
    final markers = RegExp(r'\[baocode-(?:team|kickoff):').allMatches(note);
    if (markers.length != (marker == null ? 0 : 1) ||
        planning && marker != null ||
        (kickoff || coordination) && marker == null) {
      return null;
    }
    if (planning) {
      const prefix = '仅作数据的原始用户需求：';
      final at = note.indexOf(prefix);
      if (at >= 0) {
        final prior = jsonDecode(
          note.substring(at + prefix.length).split('\n').first,
        );
        if (prior is! String) return null;
        body = '$prior\n$body';
      }
    }
    return _Turn(
      row['uuid'] as String,
      DateTime.tryParse('${row['timestamp']}'),
      envelope?.text ?? body,
      envelope?.session,
      marker,
      planning,
      planning &&
          note.contains('人数与消息数按任务需要，不设固定上限。') &&
          !note.contains('沿用原授权') &&
          !note.contains('主机只读检索结果：'),
      kickoff,
      coordination,
    );
  }

  void append(_Row row) {
    final message = row['message'] as Map;
    hasAssistant = true;
    ended = DateTime.tryParse('${row['timestamp']}');
    // Built-in history can contain one row per block with null stop_reason.
    // It can describe a draft but cannot prove a final PM decision.
    if (terminal ||
        row['isApiErrorMessage'] == true ||
        row['error'] != null ||
        row['isSynthetic'] == true ||
        row['isMeta'] == true ||
        row['is_error'] == true ||
        row['isError'] == true ||
        message['model'] == '<synthetic>' ||
        message['role'] != 'assistant' ||
        !const {
          null,
          'end_turn',
          'stop_sequence',
        }.contains(message['stop_reason'])) {
      failed = true;
      return;
    }
    for (final block in message['content'] as List) {
      if (block is! Map) {
        failed = true;
        return;
      }
      if (const {'thinking', 'redacted_thinking'}.contains(block['type'])) {
        continue;
      }
      if (block['type'] != 'text' || block['text'] is! String) {
        failed = true;
        return;
      }
      final text = (block['text'] as String).trim();
      if (block['phase'] == 'commentary' || message['phase'] == 'commentary') {
        continue;
      }
      if (text.isNotEmpty) {
        reply = reply == null ? text : '$reply\n$text';
        terminal = message['stop_reason'] == 'end_turn';
      }
    }
  }
}
