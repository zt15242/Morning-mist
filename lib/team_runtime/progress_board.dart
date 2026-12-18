part of 'project_team_view.dart';

// The batch id is local to an original PM. Neither a seat code nor a chat
// title identifies a session, and the projections are rebuilt on each update.
typedef _BatchKey = (AgentThread, String);

class _ProgressBoard extends StatefulWidget {
  const _ProgressBoard({
    super.key,
    required this.dispatch,
    required this.project,
    required this.focus,
    required this.batches,
    required this.onOpen,
  });

  final ProjectDispatch dispatch;
  final Project project;
  final AgentThread focus;
  final List<TeamProgress> batches;
  final ValueChanged<AgentThread> onOpen;

  @override
  State<_ProgressBoard> createState() => _ProgressBoardState();
}

class _ProgressBoardState extends State<_ProgressBoard> {
  _BatchKey? _selection;
  bool _refreshing = false, _failed = false;

  Future<void> _refresh() async {
    setState(() {
      _refreshing = true;
      _failed = false;
    });
    try {
      await widget.dispatch.history.refresh(widget.project);
    } on Object {
      _failed = true;
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final zh = context.l10n.localeName.startsWith('zh');
    final project = widget.project, dispatch = widget.dispatch;
    if (!dispatch.allowed(project)) {
      return ListView(
        primary: false,
        padding: const EdgeInsets.symmetric(vertical: 16),
        children: [
          Text(zh ? '无法查看团队进度' : 'Team progress unavailable', style: _heading),
          const SizedBox(height: 6),
          Text(
            zh ? '请在设置中开启跨会话工具，并选择有权限的项目。' : 'Enable session tools in Settings and choose a project you can access.',
          ),
        ],
      );
    }
    final loading = _refreshing || dispatch.history.loading(project);
    final batches = widget.batches;
    final selected = _selection == null
        ? batches.firstOrNull
        : batches.where((b) => (b.pm, b.batch) == _selection).firstOrNull;
    final refresh = zh ? '刷新历史' : 'Refresh history';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: selected == null && batches.isEmpty
                  ? Text(zh ? '团队工单' : 'Work orders', style: _heading)
                  : _batches(context, selected, zh),
            ),
            IconButton(
              key: const ValueKey('team-refresh'),
              tooltip: refresh,
              constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
              visualDensity: VisualDensity.standard,
              icon: const Icon(Icons.refresh, size: 20),
              onPressed: loading ? null : _refresh,
            ),
          ],
        ),
        if (loading || _failed)
          Semantics(
            liveRegion: true,
            child: Text(
              loading
                  ? (zh ? '正在读取历史…' : 'Loading history…')
                  : (zh
                        ? '历史刷新失败，请重试。'
                        : 'Could not refresh history. Try again.'),
            ),
          ),
        Expanded(
          child: selected == null
              ? _empty(zh, loading)
              : _BatchProgress(
                  key: ValueKey((selected.pm, selected.batch)),
                  batch: selected,
                  onOpen: widget.onOpen,
                  zh: zh,
                ),
        ),
      ],
    );
  }

  Widget _batches(BuildContext context, TeamProgress? current, bool zh) {
    final batches = widget.batches;
    String caption(int index, TeamProgress batch) {
      final order = '${index + 1}/${batches.length}';
      final source = batch.historical
          ? (zh ? '历史 · 只读' : 'History · Read only')
          : (zh ? '批次' : 'Batch');
      return '$source $order';
    }

    final label = current == null
        ? (zh ? '选择批次' : 'Select batch')
        : caption(batches.indexOf(current), current);
    if (batches.length == 1 && current != null) {
      return Text(label, style: _heading);
    }
    return PopupMenuButton<_BatchKey>(
      key: const ValueKey('team-batches'),
      tooltip: zh ? '切换批次' : 'Switch batch',
      initialValue: current == null ? null : (current.pm, current.batch),
      onSelected: (key) => setState(() => _selection = key),
      itemBuilder: (_) => [
        for (final (index, batch) in batches.indexed)
          PopupMenuItem(
            value: (batch.pm, batch.batch),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '${caption(index, batch)} · ${batch.stage(zh)}',
                    style: _heading,
                  ),
                  if (batch.at case final at?) Text(_time(context, at)),
                  Text(
                    'M01 · ${TeamPlan.publicText(batch.pm.localizedTitle(context.l10n), zh)}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  Text(
                    batch.scope,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
          ),
      ],
      child: _menuLabel(label),
    );
  }

  Widget _empty(bool zh, bool loading) {
    if (loading) return const SizedBox.shrink();
    final run = widget.dispatch.run(widget.project);
    final pm = run?.at('M01');
    final own =
        pm != null &&
        pm.project == widget.project &&
        !pm.archived &&
        (pm == widget.focus || widget.focus.project != widget.project);
    final initial =
        _selection == null &&
        own &&
        (run?.phase == DispatchPhase.planning ||
            run?.phase == DispatchPhase.clarify);
    return ListView(
      primary: false,
      padding: const EdgeInsets.symmetric(vertical: 12),
      children: [
        if (initial) ...[
          Text(
            run!.phase == DispatchPhase.planning
                ? (zh
                      ? 'M01 正在规划，尚未派发工单。'
                      : 'M01 is planning. No assignments yet.')
                : (zh
                      ? '等待确认，尚未派发工单。请回到原 PM 会话补充信息。'
                      : 'No assignments yet. Reply to the clarification in the original PM chat.'),
          ),
          _openPm(pm, zh, widget.onOpen),
        ] else if (_selection != null) ...[
          Text(
            zh ? '所选批次暂不可用，请重新选择或刷新历史。' : 'This batch is unavailable. Select another batch or refresh history.',
          ),
          TextButton(
            onPressed: () => setState(() => _selection = null),
            child: Text(zh ? '查看最新批次' : 'Show latest batch'),
          ),
        ] else ...[
          Text(zh ? '暂无可核实的工单' : 'No verified work orders', style: _heading),
          const SizedBox(height: 6),
          Text(
            zh ? '打开原 PM 会话后刷新历史，或在项目主聊天开启 AI 团队并发送分工任务。' : 'Open the original PM chat and refresh history, or enable AI Team in a project chat and request a team assignment.',
          ),
        ],
      ],
    );
  }
}

TextStyle get _heading =>
    TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: AppColors.text);

String _time(BuildContext context, DateTime value) {
  final local = value.toLocal();
  final l = MaterialLocalizations.of(context);
  return '${l.formatShortDate(local)} ${l.formatTimeOfDay(TimeOfDay.fromDateTime(local), alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context))}';
}

Widget _menuLabel(String text) => ConstrainedBox(
  constraints: const BoxConstraints(minHeight: 44),
  child: Row(
    children: [
      Expanded(child: Text(text, style: _heading)),
      const Icon(Icons.arrow_drop_down),
    ],
  ),
);

ButtonStyle get _boardButton => TextButton.styleFrom(
  alignment: AlignmentDirectional.centerStart,
  minimumSize: const Size(44, 44),
  visualDensity: VisualDensity.standard,
  padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
  foregroundColor: AppColors.text,
  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
);

Widget _openPm(
  AgentThread pm,
  bool zh,
  ValueChanged<AgentThread> open, {
  bool approval = false,
}) => TextButton.icon(
  key: const ValueKey('open-M01'),
  style: _boardButton.copyWith(
    foregroundColor: WidgetStatePropertyAll(AppColors.accent),
  ),
  onPressed: () => open(pm),
  icon: Icon(
    approval ? Icons.fact_check_outlined : Icons.chat_bubble_outline,
    size: 18,
  ),
  label: Text(
    approval
        ? (zh ? '待审批 · 前往原 PM 会话' : 'Approval pending · Go to original PM chat')
        : (zh ? '打开原 PM 会话' : 'Open original PM chat'),
  ),
);

class _BatchProgress extends StatefulWidget {
  const _BatchProgress({
    super.key,
    required this.batch,
    required this.zh,
    required this.onOpen,
  });
  final TeamProgress batch;
  final bool zh;
  final ValueChanged<AgentThread> onOpen;

  @override
  State<_BatchProgress> createState() => _BatchProgressState();
}

class _BatchProgressState extends State<_BatchProgress> {
  ProgressState? _filter;
  // Keep expansion when lazy children leave the viewport, but never across PMs.
  final _expanded = <String>{};
  bool get zh => widget.zh;
  TeamProgress get batch => widget.batch;

  Widget _toggle(String id, Widget title) {
    final expanded = _expanded.contains(id);
    return Semantics(
      expanded: expanded,
      child: TextButton(
        key: ValueKey(id),
        style: _boardButton,
        onPressed: () => setState(() {
          if (!_expanded.remove(id)) _expanded.add(id);
        }),
        child: Row(
          children: [
            Expanded(child: title),
            const SizedBox(width: 4),
            Icon(expanded ? Icons.expand_less : Icons.expand_more, size: 20),
          ],
        ),
      ),
    );
  }

  Widget _filters(Map<ProgressState, int> counts) {
    String name(ProgressState? state) => state?.name ?? 'all';
    String label(ProgressState? state) => state == null
        ? '${zh ? '全部工单' : 'All orders'} ${batch.orders.length}'
        : '${state.label(zh)} ${counts[state] ?? 0}';
    return PopupMenuButton<String>(
      key: const ValueKey('team-filter'),
      tooltip: zh ? '按工单状态筛选' : 'Filter orders by status',
      initialValue: name(_filter),
      onSelected: (value) => setState(
        () => _filter = value == 'all'
            ? null
            : ProgressState.values.byName(value),
      ),
      itemBuilder: (_) => [
        for (final state in <ProgressState?>[null, ...ProgressState.values])
          PopupMenuItem(
            key: ValueKey('filter-${name(state)}'),
            value: name(state),
            child: Text(label(state)),
          ),
      ],
      child: _menuLabel(label(_filter)),
    );
  }

  String _decision(String value) => zh
      ? value
      : switch (value) {
          '通过' => 'Passed',
          '需补充' => 'Needs revision',
          '阻塞' => 'Blocked',
          _ => value,
        };

  @override
  Widget build(BuildContext context) {
    final counts = <ProgressState, int>{};
    final reviewers = <String, List<String>>{};
    final shown = <ProgressOrder>[];
    for (final item in batch.orders) {
      counts[item.state] = (counts[item.state] ?? 0) + 1;
      if (item.order.target case final target?) {
        (reviewers[target] ??= []).add(item.order.seat);
      }
      if (_filter == null || _filter == item.state) shown.add(item);
    }
    final minutes = batch.minutes(zh);
    final events = batch.events;
    final details = _expanded.contains('team-scope');
    return CustomScrollView(
      primary: false,
      slivers: [
        SliverToBoxAdapter(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Semantics(
                liveRegion: batch.active,
                header: true,
                child: Text(
                  batch.stage(zh),
                  style: _heading.copyWith(fontSize: 17),
                ),
              ),
              const SizedBox(height: 4),
              Text('${zh ? '下一步：' : 'Next: '}${batch.next(zh)}'),
              if (batch.pendingInputs.isNotEmpty)
                Wrap(
                  spacing: 12,
                  children: [
                    for (final request in batch.pendingInputs.entries)
                      TextButton.icon(
                        key: ValueKey(
                          request.key == 'M01'
                              ? 'open-M01'
                              : 'respond-${request.key}',
                        ),
                        style: _boardButton.copyWith(
                          foregroundColor: WidgetStatePropertyAll(
                            AppColors.accent,
                          ),
                        ),
                        onPressed: () => widget.onOpen(request.value),
                        icon: const Icon(Icons.reply, size: 18),
                        label: Text(
                          request.key == 'M01'
                              ? (zh
                                    ? '到原 PM 会话答复'
                                    : 'Reply in original PM chat')
                              : (zh
                                    ? '答复 ${request.key}'
                                    : 'Reply to ${request.key}'),
                        ),
                      ),
                  ],
                ),
              if (!batch.pendingInputs.containsKey('M01'))
                _openPm(
                  batch.pm,
                  zh,
                  widget.onOpen,
                  approval: batch.patchPending,
                ),
              if (batch.at case final at?)
                Text(
                  '${zh ? '确认时间' : 'Confirmed'} · ${_time(context, at)}',
                  style: TextStyle(color: AppColors.textMuted, fontSize: 13),
                ),
              _toggle(
                'team-scope',
                Text(
                  details
                      ? (zh ? '批次详情' : 'Batch details')
                      : '${zh ? '范围' : 'Scope'} · ${batch.scope}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (details) ...[
                _field(
                  'M01',
                  TeamPlan.publicText(
                    batch.pm.localizedTitle(context.l10n),
                    zh,
                  ),
                ),
                if (batch.understanding.isNotEmpty)
                  _field(zh ? '需求' : 'Request', batch.understanding),
                _field(zh ? '范围' : 'Scope', batch.scope),
                if (batch.verdict case final verdict?)
                  _field(zh ? '验收结论' : 'PM decision', _decision(verdict)),
                if (batch.summary case final summary?)
                  _field(zh ? '公开摘要' : 'Public summary', summary),
              ],
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Wrap(
                  spacing: 14,
                  runSpacing: 6,
                  children: [
                    Text('${zh ? '计划' : 'Planned'} ${batch.orders.length}'),
                    Text('${zh ? '已关联' : 'Linked'} ${batch.linked}'),
                    Text(
                      '${zh ? '已收到回合' : 'Turns received'} ${batch.received}',
                    ),
                    Text(
                      '${zh ? '证据合格' : 'Evidence verified'} ${batch.qualified}',
                    ),
                    Text('${zh ? '已验收' : 'Accepted'} ${batch.accepted}'),
                  ],
                ),
              ),
              if (minutes != null) ...[
                _toggle('team-minutes', Text(zh ? '启动会纪要' : 'Kickoff minutes')),
                if (_expanded.contains('team-minutes')) SelectableText(minutes),
              ],
              if (events.isNotEmpty)
                _toggle(
                  'team-events',
                  Text('${zh ? '公开协作记录' : 'Public activity'} ${events.length}'),
                ),
            ],
          ),
        ),
        if (events.isNotEmpty && _expanded.contains('team-events'))
          SliverList.builder(
            itemCount: events.length,
            itemBuilder: (_, index) => Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: SelectableText(events[index]),
            ),
          ),
        SliverToBoxAdapter(child: _filters(counts)),
        if (shown.isEmpty)
          SliverToBoxAdapter(
            child: Text(
              zh
                  ? '没有符合此状态的工单，请切换筛选条件。'
                  : 'No matching orders. Choose another status.',
            ),
          ),
        SliverList.builder(
          itemCount: shown.length,
          itemBuilder: (_, index) {
            final item = shown[index];
            return _order(item, reviewers[item.order.seat]);
          },
        ),
      ],
    );
  }

  Widget _field(String name, String text) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(name, style: TextStyle(fontSize: 13, color: AppColors.textMuted)),
        SelectableText(text),
      ],
    ),
  );

  Widget _order(ProgressOrder item, List<String>? reviewers) {
    final order = item.order;
    final id = 'order-${order.seat}';
    final expanded = _expanded.contains(id);
    final worker = item.worker;
    final objective = TeamPlan.publicText(order.objective, zh);
    final color = switch (item.state) {
      ProgressState.passed => AppColors.added,
      ProgressState.blocked || ProgressState.failed => AppColors.removed,
      ProgressState.input ||
      ProgressState.approval ||
      ProgressState.rework ||
      ProgressState.revisionRequired => AppColors.caution,
      _ => AppColors.accent,
    };
    return Column(
      key: ValueKey(order.seat),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Divider(height: 1, color: AppColors.border),
        _toggle(
          id,
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text('${order.seat} ${order.job.title}', style: _heading),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.circle, size: 8, color: color),
                      const SizedBox(width: 6),
                      Flexible(child: Text(item.state.label(zh))),
                    ],
                  ),
                ],
              ),
              if (!expanded)
                Text(
                  objective,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontWeight: FontWeight.normal,
                    color: AppColors.textMuted,
                  ),
                ),
            ],
          ),
        ),
        if (expanded) ...[
          _field(zh ? '目标' : 'Objective', objective),
          if (order.dependsOn.isNotEmpty)
            _field(zh ? '前置工单' : 'Depends on', order.dependsOn.join(', ')),
          if (order.target case final target?)
            _field(zh ? 'QA 复核对象' : 'QA target', target),
          if (reviewers != null)
            _field(zh ? 'QA 复核岗' : 'QA reviewers', reviewers.join(', ')),
          _field(
            zh ? '验收条件' : 'Acceptance criteria',
            TeamPlan.publicText(order.criterion, zh),
          ),
          if (item.revised)
            Text(
              order.target == null
                  ? (zh ? '返工版' : 'Revised version')
                  : (zh ? '复验版' : 'Recheck version'),
              style: _heading,
            ),
          if (item.received)
            Text(
              item.evidenceReady
                  ? (zh ? '已收到回合 · 证据合格' : 'Turn received · Evidence verified')
                  : (zh
                        ? '已收到回合 · 证据未达标'
                        : 'Turn received · Insufficient evidence'),
            ),
          if (item.detailFor(zh) case final text?)
            _field(
              item.ambiguous
                  ? (zh ? '会话归属' : 'Assignment')
                  : (zh ? '公开摘要' : 'Public summary'),
              text,
            ),
          if (item.decision case final decision?)
            _field(zh ? 'PM 结论' : 'PM decision', _decision(decision)),
          if (item.reason case final reason?)
            _field(zh ? '理由' : 'Reason', reason),
          if (worker != null &&
              worker.project == batch.pm.project &&
              !worker.archived)
            TextButton.icon(
              key: ValueKey('open-${order.seat}'),
              style: _boardButton.copyWith(
                foregroundColor: WidgetStatePropertyAll(AppColors.accent),
              ),
              onPressed: () => widget.onOpen(worker),
              icon: const Icon(Icons.chat_bubble_outline, size: 18),
              label: Text(
                zh ? '打开 ${order.seat} 会话' : 'Open ${order.seat} chat',
              ),
            )
          else
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Text(zh ? '尚无可核实的关联会话' : 'No verified chat linked'),
            ),
        ],
      ],
    );
  }
}
