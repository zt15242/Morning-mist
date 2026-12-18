part of 'project_dispatch.dart';

enum ProgressState {
  working('进行中', 'In progress'),
  waiting('等待前置', 'Waiting for prerequisites'),
  coordinating('协调中', 'Coordinating'),
  input('待答复', 'Awaiting reply'),
  approval('待审批', 'Awaiting approval'),
  qa('待 QA 复核', 'Awaiting QA'),
  acceptance('待 PM 验收', 'Awaiting PM review'),
  passed('验收通过', 'Accepted'),
  blocked('阻塞', 'Blocked'),
  rework('返工', 'Rework'),
  revisionRequired('需补充', 'Needs revision'),
  failed('失败', 'Failed'),
  skipped('未执行', 'Not run'),
  unknown('未知', 'Unknown');

  const ProgressState(this._cn, this._en);
  final String _cn, _en;
  String label(bool zh) => zh ? _cn : _en;
}

// Material returned by a worker and the next step for their order are separate:
// a delivered candidate can be awaiting QA, approval, or a PM decision.
class ProgressOrder {
  ProgressOrder._(
    this.order,
    this.worker,
    this.state,
    this._material, {
    required this.received,
    required this.evidenceReady,
    required this.revised,
    required this.ambiguous,
    this.detail,
    this.decision,
    this.reason,
  });

  final WorkOrder order;
  final AgentThread? worker;
  final ProgressState state;
  final String _material;
  final bool received, evidenceReady, revised, ambiguous;
  final String? detail, decision, reason;

  String? detailFor(bool zh) => ambiguous
      ? (zh ? '同席多条记录，未归属' : 'Multiple records; assignment ambiguous')
      : detail;
}

class TeamProgress {
  TeamProgress._(
    this.pm,
    this.batch,
    this.at,
    this._phase,
    this.active,
    this.patchPending,
    Map<String, AgentThread> requests,
    this._verifying,
    this._verificationFailed,
    this._meeting,
    this._minutes,
    this.scope,
    this.understanding,
    this.verdict,
    this.summary,
    List<ProgressOrder> items,
    List<String> activity,
  ) : pendingInputs = Map.unmodifiable(requests),
      orders = List.unmodifiable(items),
      events = List.unmodifiable(activity);

  final AgentThread pm;
  final String batch, scope, understanding;
  final DateTime? at;
  final DispatchPhase? _phase;
  final bool active, patchPending, _verifying, _verificationFailed, _meeting;
  // The patch is reviewed in M01; interactive requests belong to the session
  // that asked them. Do not infer the destination from a proposal's author.
  final Map<String, AgentThread> pendingInputs;
  bool get needsApproval => patchPending || pendingInputs.isNotEmpty;
  final String? verdict, summary;
  final List<ProgressOrder> orders;
  final List<String> events;
  final String? Function(bool) _minutes;
  String? minutes(bool zh) => _minutes(zh);
  bool get historical => _phase == null;
  late final int linked = orders.where((o) => o.worker != null).length;
  late final int received = orders.where((o) => o.received).length;
  late final int qualified = orders.where((o) => o.evidenceReady).length;
  late final int accepted = orders
      .where((o) => o.state == ProgressState.passed)
      .length;

  bool _has(ProgressState state) => orders.any((o) => o.state == state);

  String stage(bool zh) {
    if (_meeting) return zh ? '项目启动会进行中' : 'Kickoff in progress';
    if (_verifying) return zh ? '隔离验证中' : 'Verifying changes';
    if (patchPending) return zh ? '待审批' : 'Awaiting approval';
    if (pendingInputs.isNotEmpty) return zh ? '等待你的答复' : 'Awaiting your reply';
    if (_phase == DispatchPhase.stopped) return zh ? '已停止' : 'Stopped';
    if (_verificationFailed) {
      return zh ? '本地验证未通过' : 'Local verification failed';
    }
    if (verdict == '通过' && accepted == orders.length) {
      return zh ? '验收通过' : 'Accepted';
    }
    if (verdict == '需补充') return zh ? '验收需补充' : 'Revisions required';
    if (verdict == '阻塞' || _phase == DispatchPhase.blocked) {
      return zh ? '项目阻塞' : 'Blocked';
    }
    if (!active) return zh ? '未核实最终验收' : 'Final acceptance unverified';
    if (_phase == DispatchPhase.ready || _phase == DispatchPhase.summarizing) {
      return zh ? 'M01 验收中' : 'M01 reviewing';
    }
    if (_has(ProgressState.rework)) return zh ? '返工与复验' : 'Rework and recheck';
    if (_has(ProgressState.coordinating)) {
      return zh ? '跨岗协调中' : 'Coordinating roles';
    }
    if (_has(ProgressState.qa) && !_has(ProgressState.working)) {
      return zh ? '独立复核中' : 'Independent QA';
    }
    return zh ? '工单执行中' : 'Work in progress';
  }

  String next(bool zh) {
    if (_meeting) {
      return zh
          ? 'M01 收集签收和阻塞项，汇总会议纪要。'
          : 'M01 is collecting receipts and blockers for the minutes.';
    }
    if (_verifying) {
      return zh ? '等待隔离测试及文件版本核对。' : 'Wait for isolated tests and file checks.';
    }
    if (patchPending) {
      return zh
          ? '在原 PM 会话审阅文件改动和测试，决定是否批准。'
          : 'Review the file changes and tests in the original PM chat.';
    }
    if (pendingInputs.isNotEmpty) {
      final seats = pendingInputs.keys.join(zh ? '、' : ', ');
      return zh ? '请到对应会话答复：$seats。' : 'Reply in the following chats: $seats.';
    }
    if (_verificationFailed && _phase != DispatchPhase.stopped) {
      return active
          ? (zh
                ? 'QA 和 M01 正在核对失败结果，本版不能验收通过。'
                : 'QA and M01 are reviewing the failed checks. This version cannot be accepted.')
          : (zh
                ? '在原 PM 会话核对失败项，修正后重新提交审批和验证。'
                : 'Check the failures in the original PM chat, then resubmit the fix for approval and verification.');
    }
    if (verdict == '通过' && accepted == orders.length) {
      return zh ? '在原 PM 会话查看交付结果。' : 'Open the original PM chat for delivery.';
    }
    if (!active) {
      if (verdict != null) {
        return zh
            ? '核对逐席验收意见，在原 PM 会话处理未决项。'
            : 'Check the PM decisions and resolve outstanding items in the original chat.';
      }
      if (historical) {
        return zh
            ? '刷新历史，核对未知工单和原 PM 结论。'
            : 'Refresh history and check the original PM decision and unknown orders.';
      }
      return zh
          ? '回到原 PM 会话核对未完成项，未自动重试。'
          : 'Check unfinished orders in the original PM chat. No automatic retry.';
    }
    if (_has(ProgressState.rework)) {
      return zh
          ? '原席修订，受影响的下游重新交接和复验。'
          : 'Original workers revise; affected handoffs and reviews repeat.';
    }
    if (_has(ProgressState.coordinating)) {
      return zh
          ? '相关员工答复后，由提问席修订交付。'
          : 'Workers answer, then the requester revises the report.';
    }
    if (_has(ProgressState.working) || _has(ProgressState.waiting)) {
      return zh
          ? 'M01 收集回报，前置证据齐备后交接下游。'
          : 'M01 collects reports and hands off verified inputs.';
    }
    if (_has(ProgressState.qa)) {
      return zh
          ? 'QA 独立核对本版成果，再交 M01 验收。'
          : 'QA checks this version before M01 review.';
    }
    return zh
        ? 'M01 核对逐席证据并汇总验收结论。'
        : 'M01 checks each report and issues a decision.';
  }

  String render(bool zh) {
    int count(String state) => orders.where((o) => o._material == state).length;
    final source = historical
        ? (zh ? '本地记录' : 'Local history')
        : (zh ? '本地实时' : 'Live');
    final lines = <String>[
      zh ? '## 团队进度 · $source' : '## Team progress · $source',
      zh
          ? '原项目经理 **M01** · ${orders.length} 张工单，已关联 $linked 名员工（不含项目经理）。'
          : 'Original PM **M01** · ${orders.length} orders, $linked workers linked (excluding PM).',
      zh ? '范围：$scope' : 'Scope: $scope',
      zh
          ? '已收到回合 $received · 证据合格 $qualified · 已验收 $accepted'
          : 'Turns received $received · Verified $qualified · Accepted $accepted',
      zh
          ? '已回报 ${count('reported')} · 回报有阻塞 ${count('blocked')} · 失败 ${count('failed')} · 待处理 ${count('pending')} · 未执行 ${count('skipped')} · 未知 ${count('unknown')}'
          : 'Reported ${count('reported')} · Blocked ${count('blocked')} · Failed ${count('failed')} · Pending ${count('pending')} · Not run ${count('skipped')} · Unknown ${count('unknown')}',
      zh ? '回报仅代表收到工单材料，不代表验收通过。未知包括没有可核实回报或未找到对应会话的工单。' : 'A report does not imply acceptance. Unknown means no verifiable report or matching chat.',
      '${stage(zh)} · ${next(zh)}',
      if (summary != null) '${zh ? 'M01 验收摘要' : 'M01 decision'}：$summary',
      [
        for (final item in orders)
          [
            '- **${item.order.seat} ${item.order.job.title} · ${item.state.label(zh)}**',
            '${zh ? '目标' : 'Objective'}：${TeamPlan.statusSnippet(item.order.objective, zh)}',
            if (item.order.dependsOn.isNotEmpty)
              '${zh ? '前置' : 'Depends on'}：${item.order.dependsOn.join(', ')}',
            if (item.order.target != null)
              '${zh ? '复核对象' : 'QA target'}：${item.order.target}',
            ?item.detailFor(zh),
            ?item.reason,
          ].join(' — '),
      ].join('\n'),
      ?minutes(zh),
    ];
    return lines.join('\n\n');
  }
}

// Resolve only identity-bound records. In particular this must not open a
// historical thread merely to inspect its session or to populate a counter.
List<TeamProgress> _projectProgress(
  DispatchHistory history,
  Project project,
  AgentThread focus,
) {
  final dispatch = history._dispatch;
  if (!dispatch.allowed(project)) return const [];
  history._index(project);
  final saved = history._batches[project];
  final batches = <TeamProgress>[];
  final threads = history._workspace.threads.where(
    (t) => t.project == project && !t.archived,
  );
  final ids = <String>{}, duplicate = <String>{};
  for (final t in threads) {
    final id = t.id;
    if (id != null && !ids.add(id)) duplicate.add(id);
  }
  for (final pm in threads) {
    final wave = history._recent[pm];
    final records = saved?[pm];
    if (wave == null && records == null) continue;
    if (!dispatch.canLead(pm) ||
        pm.goneOnElsewhere ||
        duplicate.contains(pm.id)) {
      continue;
    }
    if (pm.record != null &&
        (pm.record!.cwd != project.path || pm.record!.id != pm.id)) {
      continue;
    }
    final leader = wave?._seats['M01'];
    if (wave != null &&
        wave.project == project &&
        wave._confirmedAt != null &&
        leader != null &&
        leader.thread == pm &&
        leader.id == pm.id &&
        pm.isOpen &&
        leader.session == pm.session &&
        pm.session.kernelContext.cwd == project.path &&
        pm.session.hasPrompt(wave._planTurn!)) {
      batches.add(_snapshot(history, pm, duplicate, run: wave));
    }
    if (records == null || !history._eligible(pm, project)) continue;
    for (final record in records.reversed) {
      if (record.id == wave?._planTurn) continue;
      batches.add(_snapshot(history, pm, duplicate, saved: record));
    }
  }
  int priority(TeamProgress b) =>
      b.pm == focus || b.orders.any((o) => o.worker == focus) ? 0 : 1;
  batches.sort((a, b) {
    final byFocus = priority(a).compareTo(priority(b));
    if (byFocus != 0) return byFocus;
    if (a.active != b.active) return a.active ? -1 : 1;
    if (a.pm == b.pm && a.historical != b.historical) {
      return a.historical ? 1 : -1;
    }
    return (b.at?.microsecondsSinceEpoch ?? 0).compareTo(
      a.at?.microsecondsSinceEpoch ?? 0,
    );
  });
  return List.unmodifiable(batches);
}

TeamProgress? _progress(DispatchHistory history, AgentThread pm) =>
    _projectProgress(
      history,
      pm.project,
      pm,
    ).where((b) => b.pm == pm).firstOrNull;

TeamProgress _snapshot(
  DispatchHistory history,
  AgentThread pm,
  Set<String> duplicates, {
  DispatchRun? run,
  _Batch? saved,
}) {
  final plan = run?._plan ?? saved!.plan;
  final batch = run?._planTurn ?? saved!.id;
  final zh = history._workspace.l10n().localeName.startsWith('zh');
  String safe(String s) => TeamPlan.statusSnippet(s, zh);
  final active = run?.active == true;
  final development = run?.sources != null;
  final waiting = run?.pendingPatch != null;
  final workers = <String, AgentThread>{};
  final findings = <String, _Finding>{};
  final reviewers = <String, List<String>>{};
  final received = run?._received ?? saved!.received;
  final candidates = <String>{}, ambiguous = <String>{};
  final requests = <String, AgentThread>{};
  bool waitingForUser(AgentThread t) =>
      active && (t.pendingInteraction != null || t.canStartPlan);
  if (waitingForUser(pm)) requests['M01'] = pm;
  var valid = true;
  for (final o in plan.orders.values) {
    final id = o.seat;
    if (o.target case final target?) (reviewers[target] ??= []).add(id);
    if (saved != null) {
      final matches = saved.workers[id];
      if (matches != null &&
          (matches.length != 1 || duplicates.contains(matches.single.id))) {
        ambiguous.add(id);
        valid = false;
        continue;
      }
      if (matches != null) workers[id] = matches.single;
      final finding = saved.findings[id];
      if (finding != null) findings[id] = finding;
      if (matches != null && saved.qualified.contains(id)) candidates.add(id);
      continue;
    }
    final seat = run!._seats[id];
    if (seat != null) {
      final t = seat.thread;
      if (seat.order != o ||
          !history._dispatch._member(t, pm.project, o.job.zone) ||
          history._workspace.specialist(t) != id ||
          t.goneOnElsewhere ||
          !t.isOpen ||
          t.session != seat.session ||
          seat.id == null ||
          seat.id!.isEmpty ||
          seat.id != t.id ||
          seat.id != seat.session.sessionId ||
          duplicates.contains(t.id) ||
          t.session.kernelContext.cwd != pm.project.path ||
          (t.record != null &&
              (t.record!.id != t.id || t.record!.cwd != pm.project.path))) {
        valid = false;
        continue;
      }
      workers[id] = t;
      if (waitingForUser(t)) requests[id] = t;
    }
    final entry = run._reports[id];
    if (entry == null) {
      if (active) findings[id] = (state: 'pending', detail: null);
      continue;
    }
    final report = entry['report'] as Map;
    final material = run._skipped.contains(id)
        ? 'skipped'
        : entry['evidenceReady'] == true
        ? 'reported'
        : report['status'] == 'failed' && !run._mismatches.containsKey(id)
        ? 'failed'
        : 'blocked';
    final detail =
        !development &&
            o.job.zone != TeamRole.qa &&
            material != 'failed' &&
            report['status'] != 'skipped' &&
            report['summary'] is String
        ? safe(report['summary'] as String)
        : null;
    findings[id] = (state: material, detail: detail);
    if (seat != null &&
        material == 'reported' &&
        received.contains(id) &&
        (!development ||
            o.job.zone != TeamRole.implementation ||
            run._host?['passed'] == true)) {
      candidates.add(id);
    }
  }
  // A review can fail while unrelated work is still running. The PM packet
  // downgrades these reports at review time; reflect the finding immediately
  // without mutating the originals needed for a possible rework.
  if (run != null) {
    for (final order in plan.orders.values) {
      if (order.target != null &&
          run._reports[order.seat]?['evidenceReady'] == false) {
        candidates.remove(order.target);
      }
    }
  }
  final evidence = _qualifiedOrders(plan, candidates);
  final decision = valid ? run?._acceptance ?? saved?.acceptance : null;
  final items = <ProgressOrder>[];
  for (final o in plan.orders.values) {
    final id = o.seat, seat = run?._seats[o.seat];
    final material = findings[id]?.state ?? 'unknown';
    final linked = workers[id] != null;
    final returned = linked && received.contains(id);
    final ready = returned && evidence.contains(id);
    final check = decision?.decisions[id];
    final revised =
        saved?.revisions.contains(id) == true ||
        seat?.revision != null ||
        run?._rework?.pending.contains(id) == true;
    final qa = reviewers[id] ?? const <String>[];
    final author = development && o.job.zone == TeamRole.implementation;
    final accepted = check == '通过' && ready && qa.every(evidence.contains);
    final state = switch (material) {
      'skipped' => ProgressState.skipped,
      'unknown' => ProgressState.unknown,
      _ when requests.containsKey(id) => ProgressState.input,
      'failed' => ProgressState.failed,
      'blocked' => ProgressState.blocked,
      _ when accepted => ProgressState.passed,
      _ when check == '需补充' => ProgressState.revisionRequired,
      _ when check == '阻塞' => ProgressState.blocked,
      _ when author && waiting && run?._proposals.containsKey(id) == true =>
        ProgressState.approval,
      _ when active && revised && !returned => ProgressState.rework,
      _
          when active &&
              (seat?.needsRevision == true ||
                  seat != null &&
                      seat.result == null &&
                      (seat.step == _Step.answer ||
                          seat.step == _Step.revise)) =>
        ProgressState.coordinating,
      _ when !linked && active => ProgressState.waiting,
      _ when active && !returned && seat?.sealed == null =>
        ProgressState.working,
      _ when author && run?._host?['passed'] != true =>
        active ? ProgressState.working : ProgressState.blocked,
      _ when !returned && o.target != null => ProgressState.qa,
      _ when !returned => ProgressState.unknown,
      _ when !ready && candidates.contains(id) => ProgressState.blocked,
      _
          when qa.any(
            (q) => const {
              'failed',
              'blocked',
              'skipped',
            }.contains(findings[q]?.state),
          ) =>
        ProgressState.blocked,
      _ when !qa.every(evidence.contains) => ProgressState.qa,
      _ when ready => ProgressState.acceptance,
      _ => ProgressState.unknown,
    };
    items.add(
      ProgressOrder._(
        o,
        workers[id],
        state,
        material,
        received: returned,
        evidenceReady: ready,
        revised: revised,
        ambiguous: ambiguous.contains(id),
        detail: findings[id]?.detail,
        decision: check == '通过' && !accepted ? null : check,
        reason: development ? null : decision?.reasons[id],
      ),
    );
  }
  final kickoff = history._dispatch.kickoff;
  final meeting = kickoff._active[pm.project];
  final inMeeting = meeting?.pm == pm && meeting?.batch == batch;
  return TeamProgress._(
    pm,
    batch,
    run?._confirmedAt ?? saved?.at,
    run?.phase,
    active || inMeeting,
    waiting,
    requests,
    run?.verifying == true,
    run?._host?['passed'] == false,
    inMeeting,
    (zh) => kickoff.minutes(pm, batch, zh) ?? saved?.minutes(zh),
    safe(plan.scope),
    safe(plan.understanding),
    decision?.verdict,
    development ? null : decision?.summary,
    items,
    run == null ? const [] : run._events.map(safe).toList(),
  );
}
