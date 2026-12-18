import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../theme/app_theme.dart';
import '../workspace/workspace.dart';
import 'office_scene.dart';
import 'project_dispatch.dart';
import 'team_role.dart';
import 'team_handbook.dart';

part 'dispatch_office.dart';
part 'progress_board.dart';

/// The project office in the side panel of [thread]’s conversation.
class ProjectTeamView extends StatefulWidget {
  const ProjectTeamView({
    super.key,
    required this.workspace,
    required this.thread,
    required this.onOpenAgent,
  });

  final Workspace workspace;
  final AgentThread thread;
  final ValueChanged<AgentThread> onOpenAgent;

  @override
  State<ProjectTeamView> createState() => _ProjectTeamViewState();
}

class _ProjectTeamViewState extends State<ProjectTeamView> {
  Workspace get workspace => widget.workspace;
  String? _floorPath;
  bool _board = false;

  @override
  void didUpdateWidget(ProjectTeamView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.thread != widget.thread || oldWidget.workspace != workspace) {
      _floorPath = null;
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([workspace, workspace.teamDispatch]),
    builder: (context, _) {
      // A pane can belong to a different project than the focused chat.
      final own = widget.thread.project;
      final projects = workspace.sidebarProjectsHere;
      final floors = projects.contains(own) ? projects : [own, ...projects];
      final project =
          floors.where((p) => p.path == _floorPath).firstOrNull ?? own;
      return Material(
        type: MaterialType.transparency,
        child: _floor(floors, project, context.l10n),
      );
    },
  );

  Widget _floor(List<Project> projects, Project project, AppLocalizations l) {
    final dispatch = workspace.teamDispatch;
    final run = dispatch.run(project);
    // Keep the visible floor's history up to date in both views. The pane's
    // thread, not the workspace selection, identifies its original PM.
    final history = dispatch.history.desks(project);
    final batches = dispatch.allowed(project)
        ? dispatch.progress(project, widget.thread)
        : const <TeamProgress>[];
    final zh = l.localeName.startsWith('zh');
    final unverified = dispatch.history.unverified(project);
    final orders = <AgentThread, ProgressOrder>{
      if (!_board)
        for (final batch in batches.reversed)
          for (final item in batch.orders) ?item.worker: item,
    };
    final statuses = <AgentThread, String>{};
    final zones = <TeamRole, List<AgentThread>>{
      for (final role in TeamRole.values) role: [],
    };
    // Compute desk state only while the office is visible. A completed
    // dispatch doesn't confer a PM role on later ordinary turns.
    final kickoff = _board ? null : dispatch.kickoff.attendance(project, zh);
    final manager =
        kickoff?.pm ?? (run != null && run.active ? run.at('M01') : null);
    final activeChats = <AgentThread>[];
    if (!_board) {
      for (final thread in workspace.threads) {
        if (thread.project != project || thread.archived) continue;
        final parent = workspace.parentOf(thread);
        if (parent != null &&
            (parent.project != project || !workspace.isSpecialist(thread))) {
          continue;
        }
        final role =
            workspace.teamRole(thread) ??
            (thread == manager ? TeamRole.pm : null) ??
            (history[thread] == null
                ? null
                : TeamHandbook
                      .current
                      ?.jobs[history[thread]!.seat.substring(0, 3)]
                      ?.zone);
        if (role != null) {
          zones[role]!.add(thread);
          final status =
              kickoff?.statuses[thread] ??
              run?.statusFor(thread) ??
              switch (thread.shownStatus) {
                ThreadStatus.running || ThreadStatus.needsInput => null,
                _ => orders[thread]?.state.label(zh),
              };
          if (status != null) statuses[thread] = status;
        } else if (thread.shownStatus
            case ThreadStatus.running || ThreadStatus.needsInput) {
          // Reading shownStatus never opens a historical session.
          activeChats.add(thread);
        }
      }
    }
    return Padding(
      key: ValueKey(project.path),
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  workspace.projectLabel(project),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.w600,
                    color: AppColors.text,
                  ),
                ),
              ),
              PopupMenuButton<String>(
                tooltip: l.teamFloors,
                initialValue: project.path,
                onSelected: (path) => setState(() => _floorPath = path),
                itemBuilder: (_) => [
                  for (final (i, floor) in projects.indexed)
                    PopupMenuItem(
                      value: floor.path,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('${i + 1}F · ${workspace.projectLabel(floor)}'),
                          Text(
                            floor.root,
                            style: TextStyle(
                              color: AppColors.textMuted,
                              fontSize: 12,
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 12,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.layers_outlined, size: 18),
                      const SizedBox(width: 6),
                      Text('${projects.indexOf(project) + 1}F'),
                      const Icon(Icons.arrow_drop_down),
                    ],
                  ),
                ),
              ),
            ],
          ),
          Text(
            project.root,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: AppColors.textMuted),
          ),
          _TeamViews(
            board: _board,
            zh: zh,
            onChanged: (value) => setState(() => _board = value),
          ),
          if (_board)
            Expanded(
              child: _ProgressBoard(
                key: ObjectKey(widget.thread),
                dispatch: dispatch,
                project: project,
                focus: widget.thread,
                batches: batches,
                onOpen: widget.onOpenAgent,
              ),
            )
          else ...[
            if (unverified > 0)
              Text(
                zh
                    ? '$unverified 个会话仅标题符合岗位，未核实，不计入团队'
                    : '$unverified title matches not verified or counted as members',
                style: TextStyle(color: AppColors.textMuted, fontSize: 12),
              ),
            const SizedBox(height: 10),
            if (run != null && run.exchanges.isNotEmpty)
              _ExchangeLog(key: ObjectKey(run), run: run),
            Expanded(
              child: LayoutBuilder(
                builder: (context, box) {
                  if (box.maxWidth <= 0 || box.maxHeight <= 0) {
                    return const SizedBox.shrink();
                  }
                  return ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: SingleChildScrollView(
                      primary: false,
                      child: _DispatchOffice(
                        run: run,
                        kickoff: kickoff,
                        zones: zones,
                        history: history,
                        statuses: statuses,
                        titles: {
                          for (final t in zones.values.expand((g) => g))
                            if (workspace.specialist(t) ?? history[t]?.seat
                                case final seat?)
                              if (TeamHandbook.current?.jobs[seat.substring(
                                    0,
                                    3,
                                  )]
                                  case final job?)
                                t: '$seat ${job.title}',
                        },
                        activeChats: activeChats,
                        viewport: box.biggest,
                        current: widget.thread,
                        onOpen: widget.onOpenAgent,
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _TeamViews extends StatelessWidget {
  const _TeamViews({
    required this.board,
    required this.zh,
    required this.onChanged,
  });
  final bool board, zh;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    Widget tab(bool progress, String label) {
      final selected = board == progress;
      return Expanded(
        child: Semantics(
          selected: selected,
          child: TextButton(
            key: ValueKey(progress ? 'team-board' : 'team-office'),
            onPressed: () => onChanged(progress),
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.standard,
              minimumSize: const Size(44, 44),
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
              foregroundColor: selected
                  ? AppColors.textPrimary
                  : AppColors.textMuted,
              backgroundColor: selected ? AppColors.surface : null,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(6),
              ),
              textStyle: TextStyle(
                fontSize: 13,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
            child: Text(label, textAlign: TextAlign.center),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: AppColors.hover,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Padding(
          padding: const EdgeInsets.all(2),
          child: Row(
            children: [
              tab(false, zh ? '办公室' : 'Office'),
              tab(true, zh ? '进度看板' : 'Progress'),
            ],
          ),
        ),
      ),
    );
  }
}

String _attention(DispatchRun run, bool zh) {
  final pending = run.coordinating, gaps = run.unsuccessful;
  return [
    if (pending > 0) zh ? '待协调 $pending' : 'Pending coordination: $pending',
    if (gaps > 0) zh ? '证据未达标 $gaps' : 'Insufficient evidence: $gaps',
  ].join(' · ');
}

/// The dispatcher supplies the public event text. Never infer a handoff from
/// a desk animation or read the specialist conversations to populate the log.
class _ExchangeLog extends StatefulWidget {
  const _ExchangeLog({super.key, required this.run});
  final DispatchRun run;

  @override
  State<_ExchangeLog> createState() => _ExchangeLogState();
}

class _ExchangeLogState extends State<_ExchangeLog> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final zh = context.l10n.localeName.startsWith('zh');
    final entries = widget.run.exchanges;
    final attention = _attention(widget.run, zh);
    final heading = [
      zh ? '协作记录 ${entries.length}' : 'Team activity (${entries.length})',
      if (attention.isNotEmpty) attention,
    ].join(' · ');
    final style = TextStyle(fontSize: 13, color: AppColors.text);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Semantics(
          expanded: _expanded,
          child: TextButton(
            key: const ValueKey('team-exchanges'),
            style: TextButton.styleFrom(
              minimumSize: const Size(0, 44),
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
              foregroundColor: AppColors.text,
            ),
            onPressed: () => setState(() => _expanded = !_expanded),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        heading,
                        style: style.copyWith(fontWeight: FontWeight.w600),
                      ),
                      if (!_expanded)
                        Text(
                          TeamPlan.publicText(entries.last, zh),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: style.copyWith(fontWeight: FontWeight.normal),
                        ),
                    ],
                  ),
                ),
                Icon(
                  _expanded ? Icons.expand_less : Icons.expand_more,
                  size: 20,
                ),
              ],
            ),
          ),
        ),
        if (_expanded)
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 200),
            child: ListView.separated(
              primary: false,
              shrinkWrap: true,
              padding: const EdgeInsets.fromLTRB(4, 0, 12, 8),
              itemCount: entries.length,
              itemBuilder: (_, index) => SelectableText(
                TeamPlan.publicText(entries[index], zh),
                style: style,
              ),
              separatorBuilder: (_, _) => const Divider(height: 16),
            ),
          ),
      ],
    );
  }
}

String _status(ThreadStatus status, AppLocalizations l) => switch (status) {
  ThreadStatus.needsInput => l.sidebarNeedsInput,
  ThreadStatus.running => l.sidebarRunning,
  ThreadStatus.unread => l.sidebarUnread,
  ThreadStatus.idle => l.teamIdle,
};

class _Desk extends StatelessWidget {
  const _Desk({
    super.key,
    required this.thread,
    required this.role,
    required this.number,
    required this.selected,
    required this.onOpen,
    this.sprite,
    this.jobTitle,
    this.objective,
    this.dispatchStatus,
  });

  const _Desk.standby(this.role, {super.key})
    : thread = null,
      number = null,
      selected = false,
      onOpen = null,
      jobTitle = null,
      objective = null,
      dispatchStatus = null,
      sprite = null;

  final AgentThread? thread;
  final TeamRole? role;
  final int? number;
  final bool selected;
  final VoidCallback? onOpen;
  final Widget? sprite;
  final String? jobTitle;
  final String? objective;
  final String? dispatchStatus;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final title =
        jobTitle ??
        switch (role) {
          null =>
            selected ? l.quotaBarThisChat : '${l.chatConversation} $number',
          final role =>
            number == null ? role.short(l) : '${role.short(l)} $number',
        };
    final state = thread?.shownStatus;
    final status =
        dispatchStatus ??
        (state == null ? l.teamUnassigned : _status(state, l));
    final description = TeamPlan.publicText(
      objective ?? role?.title(l) ?? thread!.localizedTitle(l),
      l.localeName.startsWith('zh'),
    );
    final label = '$title · $description · $status';
    final color = switch (state) {
      ThreadStatus.running => const Color(0xff145637),
      ThreadStatus.needsInput => const Color(0xff8a360e),
      _ when dispatchStatus != null => const Color(0xff204e87),
      ThreadStatus.unread => const Color(0xff204e87),
      ThreadStatus.idle || null => const Color(0xff4b4e52),
    };
    final animate =
        state == ThreadStatus.running &&
        !MediaQuery.disableAnimationsOf(context);
    return Tooltip(
      message: label,
      excludeFromSemantics: true,
      child: Semantics(
        label: label,
        hint: onOpen == null ? null : l.teamOpenChat,
        button: onOpen != null,
        selected: onOpen == null ? null : selected,
        onTap: onOpen,
        excludeSemantics: true,
        child: TextButton(
          onPressed: onOpen,
          style: TextButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 2),
            foregroundColor: const Color(0xff28354a),
            disabledForegroundColor: const Color(0xff28354a),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(4),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(child: sprite ?? officeSprite(role ?? TeamRole.pm)),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
                decoration: BoxDecoration(
                  color: const Color(0xfffff9e9),
                  border: Border.all(
                    width: 2,
                    color: selected
                        ? const Color(0xff23518b)
                        : const Color(0xffb18a60),
                  ),
                ),
                child: Column(
                  children: [
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 13,
                          height: 1.2,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    if (objective != null)
                      Text(
                        description,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 12, height: 1.2),
                      ),
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (animate) ...[
                            SizedBox.square(
                              dimension: 10,
                              child: CircularProgressIndicator(
                                strokeWidth: 1.5,
                                color: color,
                              ),
                            ),
                            const SizedBox(width: 4),
                          ],
                          Text(
                            status,
                            style: TextStyle(
                              fontSize: 12,
                              height: 1.2,
                              color: color,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Project-scoped opt-in next to the desktop composer. No session is opened
/// by inspecting a role; the real send path rechecks permissions every time.
class ProjectTeamMode extends StatelessWidget {
  const ProjectTeamMode({
    super.key,
    required this.workspace,
    required this.thread,
  });
  final Workspace workspace;
  final AgentThread thread;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final dispatch = workspace.teamDispatch;
    final project = thread.project;
    return ListenableBuilder(
      listenable: Listenable.merge([workspace, dispatch]),
      builder: (context, _) {
        if (workspace.isAppFolder(project.path) ||
            !workspace.sidebarProjects.contains(project) ||
            !dispatch.canLead(thread)) {
          return const SizedBox.shrink();
        }
        final allowed = dispatch.allowed(project);
        final enabled = dispatch.enabled(project);
        final run = dispatch.run(project);
        final active = dispatch.busy(project);
        final zh = l.localeName.startsWith('zh');
        final kickoff = dispatch.kickoff.statusFor(thread, zh);
        final dev = dispatch.developing(project);
        final legacy = enabled && workspace.teamLimit(project) != null;
        final patch = run?.pendingPatch;
        if (active && run != null && patch != null && run.at('M01') == thread) {
          return Wrap(
            children: [
              FilledButton.tonalIcon(
                key: const ValueKey('team-review-patch'),
                icon: const Icon(Icons.difference_outlined, size: 16),
                label: Text(
                  zh
                      ? '审阅 ${patch.edits.length} 个文件'
                      : 'Review ${patch.edits.length} files',
                ),
                onPressed: () async {
                  final decision = await showDialog<bool>(
                    context: context,
                    builder: (ctx) => AlertDialog(
                      scrollable: true,
                      title: Text(zh ? '确认本次改动和测试' : 'Review changes and test'),
                      content: SizedBox(
                        width: 620,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            SelectableText(patch.sources.root),
                            Text(run.task),
                            const SizedBox(height: 12),
                            Text(
                              zh
                                  ? '在隔离副本运行 Python unittest：${patch.test}。通过后立即写入，QA 随后复核。'
                                  : 'Run Python unittest on an isolated copy: ${patch.test}. Save on success, then send to QA.',
                            ),
                            for (final e in patch.edits) ...[
                              const Divider(height: 24),
                              SelectableText(
                                e.path,
                                style: const TextStyle(
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              if (e.before != null) ...[
                                Text(zh ? '原片段' : 'Before'),
                                SelectableText(e.before!),
                              ],
                              Text(
                                e.before == null
                                    ? (zh ? '新文件' : 'New file')
                                    : (zh ? '替换为' : 'After'),
                              ),
                              SelectableText(e.after),
                            ],
                          ],
                        ),
                      ),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.pop(ctx, false),
                          child: Text(zh ? '拒绝' : 'Reject'),
                        ),
                        FilledButton(
                          key: const ValueKey('team-approve-patch'),
                          onPressed: () => Navigator.pop(ctx, true),
                          child: Text(
                            zh ? '运行测试，通过后写入' : 'Test and save if successful',
                          ),
                        ),
                      ],
                    ),
                  );
                  if (decision != null &&
                      context.mounted &&
                      thread.project == project) {
                    await dispatch.decide(run, patch, approve: decision);
                  }
                },
              ),
              TextButton(
                onPressed: () => dispatch.stop(project),
                child: Text(l.teamDispatchStop),
              ),
            ],
          );
        }
        final label = dispatch.kickoff.active(project)
            ? (zh ? '停止启动会并关闭团队模式' : 'Stop kickoff and turn off AI Team')
            : active
            ? run?.verifying == true
                  ? (zh ? '正在测试 · 停止' : 'Testing · Stop')
                  : l.teamDispatchStop
            : !allowed
            ? l.teamModeUnavailable
            : legacy
            ? l.teamModeLegacy
            : enabled
            ? dev
                  ? '${l.teamDevelopment} · ${l.teamModeOn}'
                  : l.teamModeOn
            : l.teamModeOff;
        final status =
            kickoff ??
            (enabled
                ? dispatch.blockedReason(thread) ??
                      (run != null && run.at('M01') == thread
                          ? _status(run, zh, l)
                          : null)
                : null);
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (status != null)
              Semantics(
                liveRegion: true,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 2,
                  ),
                  child: Text(
                    status,
                    key: const ValueKey('team-dispatch-status'),
                    style: TextStyle(color: AppColors.text, fontSize: 12),
                  ),
                ),
              ),
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: Tooltip(
                message: !allowed
                    ? l.teamDispatchOff
                    : active
                    ? l.teamDispatchStopped
                    : legacy
                    ? l.teamModeLegacy
                    : '${l.teamDispatchHelp}\n\n${dev ? l.teamDevelopmentHelp : l.teamDraftHelp}',
                child: TextButton.icon(
                  key: const ValueKey('project-team-mode'),
                  style: TextButton.styleFrom(
                    foregroundColor: enabled && allowed
                        ? AppColors.accent
                        : AppColors.textMuted,
                    textStyle: const TextStyle(fontSize: 12),
                    minimumSize: const Size(44, 44),
                    visualDensity: VisualDensity.standard,
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  icon: Icon(
                    active ? Icons.stop_circle_outlined : Icons.groups_outlined,
                    size: 16,
                  ),
                  label: Text(
                    label,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  onPressed: !allowed && !enabled && !active
                      ? null
                      : () async {
                          if (active || (enabled && (!legacy || !allowed))) {
                            dispatch.stop(project);
                            return;
                          }
                          var local = dev && dispatch.canDevelop(thread);
                          final confirmed = await showDialog<bool>(
                            context: context,
                            builder: (context) => AlertDialog(
                              scrollable: true,
                              title: Text(workspace.projectLabel(project)),
                              content: StatefulBuilder(
                                builder: (context, setLocal) => Column(
                                  mainAxisSize: MainAxisSize.min,
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(l.teamDispatchHelp),
                                    const SizedBox(height: 12),
                                    if (dispatch.canDevelop(thread))
                                      SwitchListTile.adaptive(
                                        key: const ValueKey('team-development'),
                                        contentPadding: EdgeInsets.zero,
                                        title: Text(l.teamDevelopment),
                                        value: local,
                                        onChanged: (v) =>
                                            setLocal(() => local = v),
                                      ),
                                    Text(
                                      local
                                          ? l.teamDevelopmentHelp
                                          : l.teamDraftHelp,
                                    ),
                                    const SizedBox(height: 12),
                                    Text(
                                      zh
                                          ? '在原 PM 会话明确发送「召开项目启动会」等命令，会在本批原席位的会话中额外调用模型，占用现有额度。'
                                          : 'An explicit command such as “Hold a project kickoff” in the original PM chat makes extra model calls in the original participants’ chats, using your existing quota.',
                                    ),
                                    const SizedBox(height: 12),
                                    Text(
                                      zh
                                          ? '普通任务首轮，获准的 BA 和实施岗可在同批已派单的这两类岗位间互相提问。答复和修订会在各自原会话中额外调用模型，受现有额度限制。QA、受限模式和开发任务不参与。'
                                          : 'In the first round of a standard task, authorized BA and implementation specialists in the same batch can ask each other questions. Replies and revisions use extra model calls in their original chats, within existing limits. This excludes QA, restricted modes and development tasks.',
                                    ),
                                  ],
                                ),
                              ),
                              actions: [
                                TextButton(
                                  onPressed: () => Navigator.pop(context),
                                  child: Text(
                                    MaterialLocalizations.of(context)
                                        .cancelButtonLabel,
                                  ),
                                ),
                                if (legacy)
                                  TextButton(
                                    onPressed: () =>
                                        Navigator.pop(context, false),
                                    child: Text(l.teamModeDisable),
                                  ),
                                FilledButton(
                                  onPressed: () => Navigator.pop(context, true),
                                  child: Text(l.teamAutoProject),
                                ),
                              ],
                            ),
                          );
                          if (!context.mounted || thread.project != project) {
                            return;
                          }
                          if (confirmed == true) {
                            dispatch.setEnabled(
                              project,
                              true,
                              development: local && dispatch.canDevelop(thread),
                            );
                          } else if (confirmed == false) {
                            dispatch.stop(project);
                          }
                        },
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  String _status(DispatchRun run, bool zh, AppLocalizations l) {
    if (run.active && run.pendingDraft && run.phase != DispatchPhase.planning) {
      return zh
          ? '等待处理草稿 · 请先保存到别处并清空待发内容'
          : 'Waiting for a draft · Save it elsewhere and clear the composer.';
    }
    final attention = _attention(run, zh);
    final manager = run.statusFor(thread);
    final status = switch (run.phase) {
      DispatchPhase.planning => zh ? 'M01 正在规划 · 尚未派发，可在输入框停止请求' : 'M01 is planning · No assignments yet. Stop the request in the composer.',
      DispatchPhase.clarify => zh ? '等待确认 · 尚未派发。请在本会话回复「确认」并补充所需信息' : 'Waiting for clarification · No assignments. Reply “Confirm” with the requested details here.',
      DispatchPhase.working => [
        if (manager != null) 'M01 · $manager',
        zh
            ? '已派发 ${run.assigned}/${run.planned} · 收到回合 ${run.received}'
            : 'Assigned ${run.assigned}/${run.planned} · Turns received: ${run.received}',
      ].join(' · '),
      DispatchPhase.waiting =>
        zh
            ? '等待处理 · 请查看团队会话中的确认请求'
            : 'Waiting for input · Check team conversations for requests.',
      DispatchPhase.summarizing || DispatchPhase.ready =>
        manager == null ? l.teamDispatchSummary : 'M01 · $manager',
      DispatchPhase.done => zh ? '团队已通过验收' : 'Team review passed',
      DispatchPhase.stopped => l.teamDispatchStopped,
      DispatchPhase.blocked => zh ? '团队工作受阻 · 请查看协作记录和待补材料' : 'Team work blocked · Check team activity and missing information.',
      DispatchPhase.incomplete =>
        zh
            ? '团队未通过验收 · 请查看回报和待补材料'
            : 'Review incomplete · Check reports and missing information.',
      DispatchPhase.failed when run.assigned > 0 =>
        zh
            ? '派发已中止 · 已分配 ${run.assigned} 项，请先检查各会话，避免重复派发'
            : 'Dispatch halted · Check the ${run.assigned} assigned tasks before resubmitting.',
      DispatchPhase.failed => switch (run.planIssue) {
        PlanIssue.missingOrders => zh ? '未派发 · 工单为空。回复「重新规划」让 M01 补全工单' : 'Not dispatched · Empty work orders. Reply “Retry” for a complete plan.',
        PlanIssue.seats => zh ? '未派发 · 工单与指定岗位不符。请在这里补充任务和岗位码后重新规划。' : 'Not assigned · Seat mismatch. Restate the task and seat codes here.',
        PlanIssue.source => zh ? '未派发 · 工单引用不匹配。回复「重新规划」并补充需求原文' : 'Not dispatched · Source mismatch. Reply “Retry” with the original requirement.',
        PlanIssue.budget =>
          zh
              ? '未派发 · 超过现有授权。请精简范围或切换为按需团队'
              : 'Not dispatched · Reduce scope or switch to an on-demand team.',
        PlanIssue.invalidOrders => zh ? '未派发 · 工单未通过校验。回复「重新规划」生成完整工单' : 'Not dispatched · Invalid work orders. Reply “Retry” for a new plan.',
        null => zh ? '未派发 · 请求失败或已停止。检查模型与网络后手动重发完整需求' : 'Not dispatched · Request failed or stopped. Check the model and network, then resend the full task manually.',
      },
    };
    return attention.isEmpty ? status : '$status · $attention';
  }
}
