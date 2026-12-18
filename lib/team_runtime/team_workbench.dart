import 'dart:convert';

import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../sidebar/sidebar.dart' show SidebarIconButton;
import '../theme/app_theme.dart';
import '../theme/codicons.dart';
import '../workspace/islands.dart';
import '../workspace/title_bar_double_click.dart';
import 'office_scene.dart';
import 'project_store.dart';
import 'rebate_surface.dart';

export 'office_scene.dart' show TeamOfficeLayout, TeamCommonArea;

part 'team_floors.dart';
part 'team_office.dart';
part 'team_handoff.dart';

typedef _Row = Map<String, Object?>;

extension _Delivery on RebateView {
  _Row? latest(TeamStep step) =>
      artifacts.where((e) => e['task'] == step.task).lastOrNull;
  _Row? body(TeamStep step) => latest(step)?['body'] as _Row?;
  int get requests => calls.where((e) => e['id'] != null).length;
  bool get returned =>
      body(TeamStep.review)?['passed'] == false &&
      body(TeamStep.review)?['candidate'] ==
          latest(TeamStep.candidate)?['digest'];
}

TeamStep _step(_Row row) =>
    TeamStep.values.firstWhere((s) => s.task == row['task']);

/// The local exercise shares its database and commands with the footer dialog.
/// All exploration (desks, evidence and history) stays inside this pane.
class TeamWorkbench extends StatefulWidget {
  const TeamWorkbench({
    super.key,
    required this.onClose,
    this.leading,
    this.titleBarInset = 12,
  });
  final VoidCallback onClose;
  final Widget? leading;
  final double titleBarInset;

  @override
  State<TeamWorkbench> createState() => _TeamWorkbenchState();
}

class _TeamWorkbenchState extends RebateSurfaceState<TeamWorkbench> {
  bool _list = false, _audit = false, _allFiles = false, _allEvents = false;
  _Floor _floor = _floors.first;
  _Member? _picked;

  final _selectedDesk = GlobalKey();
  final _assignment = GlobalKey();

  void _locate(_Floor floor, _Member? member) {
    _visit(floor, member);
    if (member == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final target = _selectedDesk.currentContext;
      if (target != null) Scrollable.ensureVisible(target, alignment: .5);
    });
  }

  void _showMember(_Member member) {
    _visit(_floor, member);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_assignment.currentContext case final target?) {
        final box = target.findRenderObject()! as RenderBox;
        final above =
            box.localToGlobal(Offset.zero).dy < AppMetrics.titleBarHeight;
        Scrollable.ensureVisible(
          target,
          alignmentPolicy: above
              ? ScrollPositionAlignmentPolicy.keepVisibleAtStart
              : ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
        );
      }
    });
  }

  void _visit(_Floor floor, _Member? member) {
    setState(() {
      _floor = floor;
      _picked = member;
    });
  }

  int _replay = 0;
  int? _expanded;
  final _expandedKey = GlobalKey();

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TitleBarDoubleClick(
          child: SizedBox(
            height: AppMetrics.titleBarHeight,
            child: Row(
              children: [
                SizedBox(width: widget.titleBarInset),
                if (widget.leading case final leading?) ...[
                  leading,
                  const SizedBox(width: 10),
                ],
                Expanded(
                  child: Text(
                    l.aiTeam,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w500,
                      color: AppColors.textMuted,
                    ),
                  ),
                ),
                if (!_floor.sample)
                  SidebarIconButton(
                    icon: Codicons.refresh,
                    tooltip: l.rebateRefresh,
                    onTap: refresh,
                  ),
                SidebarIconButton(
                  icon: Codicons.close,
                  tooltip: l.teamClose,
                  onTap: widget.onClose,
                ),
                const SizedBox(width: 8),
              ],
            ),
          ),
        ),
        Expanded(
          child: Island(
            color: AppColors.conversationSurface,
            child: Material(
              type: MaterialType.transparency,
              child: DefaultTextStyle.merge(
                style: TextStyle(
                  fontSize: 13,
                  height: 1.5,
                  color: AppColors.text,
                ),
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(18, 16, 18, 24),
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 1480),
                      child: LayoutBuilder(
                        builder: (context, box) {
                          final directory = _FloorDirectory(_floor, _locate);
                          final content = !_floor.sample && view == null
                              ? Text(l.rebateError)
                              : _dashboard(_floor.sample ? null : view, l);
                          if (box.maxWidth < 900 ||
                              MediaQuery.textScalerOf(context).scale(13) > 16) {
                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                directory,
                                const SizedBox(height: 16),
                                content,
                              ],
                            );
                          }
                          return Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              SizedBox(width: 252, child: directory),
                              const SizedBox(width: 20),
                              Expanded(child: content),
                            ],
                          );
                        },
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _dashboard(RebateView? v, AppLocalizations l) => LayoutBuilder(
    builder: (context, box) {
      final wide =
          box.maxWidth >= 810 &&
          MediaQuery.textScalerOf(context).scale(13) <= 16;
      Widget pair(Widget left, Widget right) => wide
          ? Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(flex: 63, child: left),
                const SizedBox(width: 16),
                Expanded(flex: 37, child: right),
              ],
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [left, const SizedBox(height: 14), right],
            );
      final officeWidth =
          (wide ? (box.maxWidth - 16) * .63 : box.maxWidth) - 26;
      final layout = _floor.layout(
        officeWidth,
        MediaQuery.textScalerOf(context).scale(13) / 13,
      );
      final room = _section(
        Codicons.organization,
        l.teamOffice,
        _Office(
          key: ValueKey(_floor.number),
          floor: _floor,
          selectedDesk: _selectedDesk,
          view: v,
          list: _list,
          replay: _replay,
          layout: layout,
          selected: _picked,
          links: [
            for (final step in TeamStep.values)
              if (v != null &&
                  step.role == _picked?.role &&
                  v.latest(step) != null)
                _link(
                  '${stepTitle(step)}  v${v.latest(step)!['version']}',
                  () => _showArtifact(v.latest(step)!),
                  icon: Codicons.file,
                ),
          ],
          assignmentKey: _assignment,
          onPick: (member) =>
              member == _picked ? _visit(_floor, null) : _showMember(member),
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (!_list &&
                v?.handoff != null &&
                !MediaQuery.disableAnimationsOf(context))
              IconButton(
                tooltip: l.teamReplayHandoff,
                style: IconButton.styleFrom(
                  minimumSize: const Size.square(32),
                  padding: EdgeInsets.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                icon: const Icon(Icons.replay_rounded, size: 18),
                color: AppColors.accent,
                onPressed: () => setState(() => _replay++),
              ),
            Flexible(
              child: _link(
                _list ? l.teamDesks : l.teamList,
                () => setState(() => _list = !_list),
                icon: _list ? Codicons.dashboard : Codicons.listUnordered,
              ),
            ),
          ],
        ),
      );
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 10,
            runSpacing: 4,
            children: [
              Text(
                '${_floor.label}  ${_floor.project.title(l)}',
                style: TextStyle(
                  fontSize: 22,
                  fontWeight: FontWeight.w600,
                  color: AppColors.textPrimary,
                ),
              ),
              if (v != null)
                Wrap(
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 10,
                  children: [
                    _link(
                      l.teamCalls(v.requests),
                      () => setState(() => _audit = !_audit),
                      icon: Codicons.history,
                    ),
                    _link(
                      _audit ? l.teamLess : l.teamAudit,
                      () => setState(() => _audit = !_audit),
                      icon: _audit ? Codicons.chevronUp : Codicons.chevronDown,
                    ),
                  ],
                ),
            ],
          ),
          Text(
            v == null ? l.teamPreview : l.rebateLocal,
            style: TextStyle(color: AppColors.textMuted, fontSize: 12),
          ),
          const SizedBox(height: 16),
          if (v == null)
            pair(room, _members(l))
          else ...[
            if (_audit) ...[_details(v, l), const SizedBox(height: 16)],
            pair(room, _decision(v, l, wide ? layout.size.height : 0)),
            const SizedBox(height: 16),
            pair(_files(v, l), _events(v, l)),
          ],
        ],
      );
    },
  );

  Widget _members(AppLocalizations l) {
    final roster = _floor.members;
    return _section(
      Codicons.organization,
      '${l.teamMembers} · ${l.teamCount(roster.length)}',
      ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 540),
        child: ListView.builder(
          primary: false,
          shrinkWrap: true,
          itemCount: roster.length,
          itemBuilder: (context, index) {
            final member = roster[index];
            final job = member.assignment(l);
            return ListTile(
              key: ValueKey('roster-${member.id}'),
              dense: true,
              selected: member == _picked,
              selectedColor: AppColors.accent,
              selectedTileColor: AppColors.accent.withValues(alpha: .1),
              textColor: AppColors.text,
              contentPadding: const EdgeInsets.symmetric(horizontal: 8),
              title: Text(
                '${member.name(l)} · ${job.title}',
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
              subtitle: Text(
                job.output,
                style: TextStyle(fontSize: 12, color: AppColors.textMuted),
              ),
              onTap: () => _showMember(member),
            );
          },
        ),
      ),
    );
  }

  Widget _section(
    IconData icon,
    String title,
    Widget child, {
    Widget? trailing,
  }) => Container(
    padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
    decoration: BoxDecoration(
      borderRadius: BorderRadius.circular(10),
      border: Border.all(color: AppColors.partBorder),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 32),
          child: Row(
            children: [
              Icon(icon, size: 17, color: AppColors.textMuted),
              const SizedBox(width: 8),
              Expanded(
                child: Semantics(
                  header: true,
                  child: Text(
                    title,
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      color: AppColors.textPrimary,
                    ),
                  ),
                ),
              ),
              if (trailing != null)
                Flexible(
                  fit: FlexFit.loose,
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: trailing,
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 8),
        child,
      ],
    ),
  );

  Widget _link(String text, VoidCallback onTap, {IconData? icon}) => TextButton(
    style: TextButton.styleFrom(
      foregroundColor: AppColors.accent,
      minimumSize: const Size(0, 30),
      padding: const EdgeInsets.symmetric(horizontal: 5),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      textStyle: Theme.of(context).textTheme.labelLarge
          ?.copyWith(fontSize: 12, fontWeight: FontWeight.w500),
    ),
    onPressed: onTap,
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (icon != null) ...[Icon(icon, size: 14), const SizedBox(width: 5)],
        Flexible(child: Text(text)),
      ],
    ),
  );

  Widget _decision(RebateView v, AppLocalizations l, double minHeight) {
    final a = v.action;
    final review = v.body(TeamStep.review),
        candidate = v.body(TeamStep.candidate),
        seal = v.body(TeamStep.expectation),
        summary = v.body(TeamStep.summary);
    final heading = switch (a) {
      RebateAction.signed => l.teamSigned,
      RebateAction.sign => l.teamSign,
      RebateAction.activate ||
      RebateAction.decide ||
      RebateAction.takeOver ||
      RebateAction.grant ||
      RebateAction.defer ||
      RebateAction.handBack => l.teamDecisions,
      _ => l.rebateCurrent,
    };
    final title = switch (a) {
      RebateAction.propose => l.teamStart,
      RebateAction.activate => l.rebatePlanTitle,
      RebateAction.decide => l.rebateDecision,
      RebateAction.summarize => l.rebatePassed,
      RebateAction.sign => l.rebateDelivery,
      RebateAction.handBack => l.teamHeld,
      RebateAction.grant => l.rebateStopped,
      RebateAction.takeOver || RebateAction.repair => l.teamDefect,
      RebateAction.review =>
        '${l.rebateCandidate} v${v.latest(TeamStep.candidate)?['version']}',
      _ => actionTitle(v),
    };
    String rounding(Object? data) =>
        (jsonDecode(data as String)['舍入'] as String).split(' · ').first;
    Widget amount(String name, String value, Color color) => Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            name,
            style: TextStyle(fontSize: 12, color: AppColors.textMuted),
          ),
          Text(
            value,
            style: TextStyle(
              color: color,
              fontSize: 20,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
    return _section(
      Codicons.tasklist,
      heading,
      ConstrainedBox(
        constraints: BoxConstraints(minHeight: minHeight),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Divider(height: 1, color: AppColors.partBorder),
                const SizedBox(height: 14),
                Semantics(
                  liveRegion: true,
                  child: Text(
                    title,
                    style: TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w600,
                      color: AppColors.textPrimary,
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                if (a == RebateAction.propose) ...[
                  Text(l.rebateIntro),
                  _paragraph(l.rebateScope),
                ],
                if (a == RebateAction.activate)
                  Text('${v.body(TeamStep.plan)!['scope']}'),
                if (a == RebateAction.decide) ...[
                  Text('${v.body(TeamStep.requirements)!['alternatives']}'),
                  _paragraph('${v.body(TeamStep.requirements)!['rules']}'),
                ],
                if (a == RebateAction.defer)
                  Text('${v.records.last['detail']}'),
                if (v.returned) ...[
                  Text('${review!['evidence']}'),
                  Container(
                    margin: const EdgeInsets.only(top: 12, bottom: 4),
                    padding: const EdgeInsets.symmetric(
                      vertical: 8,
                      horizontal: 12,
                    ),
                    decoration: BoxDecoration(
                      color: AppColors.background,
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Row(
                      children: [
                        amount(
                          '${l.teamCompare} · v${v.latest(TeamStep.candidate)!['version']}',
                          rounding(review['actual']),
                          AppColors.removed,
                        ),
                        amount(
                          l.teamExpected,
                          rounding(seal!['expected']),
                          AppColors.added,
                        ),
                      ],
                    ),
                  ),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: _link(
                      l.teamEvidence,
                      () => _showArtifact(v.latest(TeamStep.review)!),
                      icon: Codicons.search,
                    ),
                  ),
                ],
                if (a == RebateAction.review ||
                    a == RebateAction.summarize) ...[
                  Text('${l.rebateCandidate} · ${candidate!['changes']}'),
                  _paragraph('${l.rebateSeal} · ${seal!['derivation']}'),
                ],
                if (summary != null) ...[
                  Text('${summary['scope']}'),
                  _paragraph('${summary['unverified']}'),
                  if (a == RebateAction.signed)
                    _paragraph(
                      '${v.records.last['actor']} · ${eventDate(v.records.last)}\n${v.records.last['detail']}',
                    ),
                ],
                for (final call in v.pending)
                  _paragraph('${call.target.task} · ${call.state}\n${call.id}'),
              ],
            ),
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (a == RebateAction.takeOver) _paragraph(l.teamHandoff),
                if (a == RebateAction.handBack) _paragraph(l.rebateHeld),
                if (a == RebateAction.grant || a == RebateAction.repair)
                  _paragraph(
                    l.rebateProgress(v.owner, v.epoch, v.failed, v.limit),
                  ),
                ...actionControls(v, fill: true),
              ],
            ),
          ],
        ),
      ),
      trailing: v.returned
          ? Text(
              'AC-02',
              style: TextStyle(
                color: AppColors.removed,
                fontWeight: FontWeight.w600,
              ),
            )
          : null,
    );
  }

  Widget _paragraph(String text) => Padding(
    padding: const EdgeInsets.only(top: 8),
    child: Text(
      text,
      style: TextStyle(color: AppColors.textMuted, fontSize: 12.5),
    ),
  );

  void _showArtifact(_Row row) {
    setState(() {
      _allFiles = true;
      _expanded = row['seq'] as int;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_expandedKey.currentContext case final target?) {
        Scrollable.ensureVisible(target);
      }
    });
  }

  Widget _files(RebateView v, AppLocalizations l) => _section(
    Codicons.folder,
    l.teamFiles,
    Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (v.artifacts.isEmpty) _paragraph(l.teamHints),
        for (final row in v.artifacts.reversed.take(
          _allFiles ? v.artifacts.length : 3,
        )) ...[Divider(height: 1, color: AppColors.partBorder), _file(row)],
        if (v.action == RebateAction.signed) ...[
          Divider(height: 1, color: AppColors.partBorder),
          _paragraph('${l.rebateDelivery} · ${v.fingerprint}'),
        ],
        Divider(height: 1, color: AppColors.partBorder),
        _fold(l.rebateSources, [
          for (final s in v.sources)
            _paragraph(
              "${s['locator']}@${s['version']}\n${evidenceValue(s['text'])}\n${s['ref']}",
            ),
        ]),
      ],
    ),
    trailing: v.artifacts.length <= 3
        ? null
        : _link(
            _allFiles ? l.teamLess : '${l.teamMore} (${v.artifacts.length})',
            () => setState(() => _allFiles = !_allFiles),
          ),
  );

  Widget _file(_Row row) {
    final step = _step(row);
    final open = _expanded == row['seq'];
    final body = row['body'] as _Row;
    final icon = switch (step) {
      TeamStep.expectation => Codicons.lock,
      TeamStep.candidate => Codicons.code,
      TeamStep.review =>
        body['passed'] == true ? Codicons.check : Codicons.reply,
      _ => Codicons.file,
    };
    return Column(
      key: open ? _expandedKey : null,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkWell(
          onTap: () =>
              setState(() => _expanded = open ? null : row['seq'] as int),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 13, horizontal: 4),
            child: Row(
              children: [
                Icon(
                  icon,
                  size: 16,
                  color: body['passed'] == false
                      ? AppColors.removed
                      : AppColors.textMuted,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    '${stepTitle(step)}  v${row['version']}',
                    style: const TextStyle(fontWeight: FontWeight.w500),
                  ),
                ),
                Text(
                  '${row['author']}',
                  style: TextStyle(color: AppColors.textMuted, fontSize: 12),
                ),
                const SizedBox(width: 10),
                Icon(
                  open ? Codicons.chevronDown : Codicons.chevronRight,
                  size: 14,
                  color: AppColors.textMuted,
                ),
              ],
            ),
          ),
        ),
        if (open)
          SelectionArea(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final e in body.entries)
                  if (e.key != 'sources' && e.key != 'assignments')
                    _paragraph('${e.key} · ${evidenceValue(e.value)}'),
                _paragraph(
                  "#${row['seq']} · ${eventDate(row)}\n${row['digest']}\ncall · ${jsonDecode(row['context'] as String).last}",
                ),
                const SizedBox(height: 12),
              ],
            ),
          ),
      ],
    );
  }

  Widget _events(RebateView v, AppLocalizations l) {
    // A review has both an artifact and a verdict receipt. Present it once
    // in the preview, keeping the complete event sequence in the full list.
    final events = [
      ...v.records,
      ...v.artifacts.where(
        (row) => _allEvents || _step(row) != TeamStep.review,
      ),
    ]..sort((x, y) => (y['seq'] as int).compareTo(x['seq'] as int));
    return _section(
      Codicons.pulse,
      l.teamFeed,
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (events.isEmpty) _paragraph(l.teamHints),
          for (final row in events.take(_allEvents ? events.length : 3)) ...[
            Divider(height: 1, color: AppColors.partBorder),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 9),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          '${row['actor'] ?? row['author']}',
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                      ),
                      Text(
                        eventDate(row).substring(11),
                        style: TextStyle(
                          fontSize: 11.5,
                          color: AppColors.textMuted,
                        ),
                      ),
                    ],
                  ),
                  if (row['body'] != null)
                    _link(
                      '${stepTitle(_step(row))}  v${row['version']}',
                      () => _showArtifact(row),
                    )
                  else
                    Text(
                      '${row['detail']}',
                      maxLines: _allEvents ? null : 2,
                      overflow: _allEvents ? null : TextOverflow.ellipsis,
                      style: TextStyle(
                        color: AppColors.textMuted,
                        fontSize: 12.5,
                      ),
                    ),
                  if (_allEvents)
                    _paragraph(
                      "#${row['seq']} · ${eventDate(row)}\n${row['subject'] ?? row['digest']}",
                    ),
                ],
              ),
            ),
          ],
        ],
      ),
      trailing: events.length <= 3
          ? null
          : _link(
              _allEvents ? l.teamLess : l.teamMore,
              () => setState(() => _allEvents = !_allEvents),
            ),
    );
  }

  Widget _fold(String title, List<Widget> children) => ExpansionTile(
    tilePadding: EdgeInsets.zero,
    childrenPadding: const EdgeInsets.only(bottom: 12),
    title: Text(title, style: TextStyle(color: AppColors.text, fontSize: 13)),
    expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
    children: children,
  );

  Widget _details(RebateView v, AppLocalizations l) => _section(
    Codicons.checklist,
    l.teamAudit,
    Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(l.rebateProgress(v.owner, v.epoch, v.failed, v.limit)),
        if (v.questions.contains('D-02')) _paragraph(l.rebateExcluded),
        _paragraph(l.rebateCost(v.requests, money(v.spent), v.reserved)),
        if (v.calls.isNotEmpty)
          _fold(l.rebateCosts, [
            for (final c in v.calls.reversed)
              _paragraph(
                "${c['task']} · #${c['epoch']} · ${c['id'] == null
                    ? (c['action_state'] == 'cancelled' ? l.rebateNoStart : l.rebateQueued)
                    : c['cost'] == null
                    ? l.rebatePending
                    : 'CNY ${money(c['cost'] as int)}'}\n${c['id'] ?? c['dispatch_key']}\nrun · ${c['run']}",
              ),
          ]),
      ],
    ),
  );
}
