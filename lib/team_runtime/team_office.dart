part of 'team_workbench.dart';

extension _Plan on _Floor {
  TeamOfficeLayout layout(double width, double scale) => TeamOfficeLayout(
    width,
    scale,
    {for (final e in zones.entries) e.key: e.value.length},
  );
}

/// Only the background and character sprites are artwork (from the original
/// workbench sketch). Each desk is an independent, focusable Flutter control.
class _Office extends StatefulWidget {
  const _Office({
    super.key,
    required this.floor,
    required this.selectedDesk,
    required this.assignmentKey,
    required this.view,
    required this.list,
    required this.replay,
    required this.layout,
    required this.selected,
    required this.onPick,
    required this.links,
  });
  final _Floor floor;
  final GlobalKey selectedDesk, assignmentKey;
  final RebateView? view;
  final bool list;
  final int replay;
  final TeamOfficeLayout layout;
  final _Member? selected;
  final ValueChanged<_Member> onPick;
  final List<Widget> links;

  @override
  State<_Office> createState() => _OfficeState();
}

class _OfficeState extends State<_Office> with SingleTickerProviderStateMixin {
  late final AnimationController _clock;
  _Handoff? _playing;
  OfficeMeeting<_Member>? _meeting;
  bool _reduced = false;

  void _toggleMeeting() {
    setState(() {
      if (_meeting != null) {
        _play(null);
      } else {
        _playing = null;
        final layout = widget.layout;
        final meeting = _meeting = OfficeMeeting<_Member>([
          for (final group in widget.floor.zones.entries.take(4))
            layout.signs[group.key]!.right < layout.size.width / 2
                ? group.value.last
                : group.value.first,
        ]);
        _clock.duration = Duration(milliseconds: meeting.duration);
        _clock.forward(from: 0);
      }
    });
  }

  @override
  void initState() {
    super.initState();
    _clock = AnimationController(vsync: this)
      ..addStatusListener((status) {
        if (status == AnimationStatus.completed) {
          setState(() => _play(_playing?.next));
        }
      });
  }

  void _play(_Handoff? handoff) {
    _meeting = null;
    _playing = handoff;
    if (handoff == null) {
      _clock.stop();
      return;
    }
    _clock.duration = Duration(milliseconds: handoff.diagonal ? 2160 : 1620);
    _clock.forward(from: 0);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduced =
        MediaQuery.disableAnimationsOf(context) ||
        !TickerMode.valuesOf(context).enabled;
    if (_reduced) {
      _play(null);
    } else {
      precacheImage(const AssetImage('assets/team/handoff.png'), context);
    }
  }

  @override
  void didUpdateWidget(_Office oldWidget) {
    super.didUpdateWidget(oldWidget);
    final view = widget.view, previous = oldWidget.view;
    if (_reduced || widget.list || widget.floor != oldWidget.floor) {
      _play(null);
    } else if (view != null &&
        previous != null &&
        (widget.replay != oldWidget.replay ||
            view.artifacts.length > previous.artifacts.length)) {
      _play(view.handoff);
    } else if (view?.action != previous?.action) {
      _play(null);
    }
  }

  @override
  void dispose() {
    _clock.dispose();
    super.dispose();
  }

  (String, Color) _status(TeamRole role, AppLocalizations l) {
    final view = widget.view;
    if (view == null) return (role.short(l), AppColors.textMuted);
    final a = view.action;
    final muted = AppColors.textMuted,
        ok = AppColors.added,
        action = AppColors.accent;
    if (a == RebateAction.blocked || a == RebateAction.reconcile) {
      return (l.teamPaused, muted);
    }
    switch (role) {
      case TeamRole.pm:
        if (a == RebateAction.propose) return (l.teamReady, action);
        if (a == RebateAction.activate) return (l.teamReviewPlan, action);
        if (a == RebateAction.summarize) return (l.teamSummary, action);
        if (view.latest(TeamStep.summary) != null) {
          return (l.teamSummarized, ok);
        }
        return (
          view.latest(TeamStep.candidate) == null
              ? l.teamPlanned
              : l.teamWaitQA,
          muted,
        );
      case TeamRole.ba:
        if (a == RebateAction.decide) return (l.teamReviewPlan, action);
        if (view.latest(TeamStep.requirements) != null) {
          return (l.teamDecided, ok);
        }
      case TeamRole.implementation:
        if (a == RebateAction.grant) return (l.teamPaused, muted);
        if (a == RebateAction.takeOver) {
          return (l.teamTake, AppColors.removed);
        }
        if (a == RebateAction.handBack) return (l.teamHeld, muted);
        if (a == RebateAction.repair) return (l.teamFix, action);
        if (view.latest(TeamStep.candidate) != null) {
          return (
            a == RebateAction.review ? l.teamPendingQA : l.teamResults,
            ok,
          );
        }
      case TeamRole.qa:
        if (a == RebateAction.review) {
          return (
            view.latest(TeamStep.review) == null
                ? l.teamPendingQA
                : l.teamRetest,
            action,
          );
        }
        if (view.returned) return (l.teamRejected, AppColors.removed);
        if (view.body(TeamStep.review)?['passed'] == true) {
          return (l.teamApproved, ok);
        }
        if (view.latest(TeamStep.expectation) != null) {
          return (l.teamSealed, ok);
        }
    }
    return (l.teamWaiting, muted);
  }

  Widget _duties(_Assignment job, AppLocalizations l) => LayoutBuilder(
    builder: (context, box) {
      final stacked =
          box.maxWidth < 360 * MediaQuery.textScalerOf(context).scale(13) / 13;
      final rows = [
        for (final (label, value) in [
          (l.teamResponsibility, job.work),
          (l.teamOutput, job.output),
          (l.teamRecipient, job.recipients.map((m) => m.name(l)).join(' · ')),
        ])
          [
            Padding(
              padding: const EdgeInsets.only(top: 7, right: 12),
              child: Text(label, style: TextStyle(color: AppColors.textMuted)),
            ),
            Padding(
              padding: EdgeInsets.only(top: stacked ? 1 : 7),
              child: Text(value),
            ),
          ],
      ];
      if (stacked) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: rows.expand((row) => row).toList(),
        );
      }
      return Table(
        columnWidths: const {0: IntrinsicColumnWidth(), 1: FlexColumnWidth()},
        children: [for (final row in rows) TableRow(children: row)],
      );
    },
  );

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final view = widget.view, list = widget.list;
    final selected = widget.selected, onPick = widget.onPick;
    final links = widget.links, layout = widget.layout;
    Widget desk(_Member member) {
      final role = member.role;
      final name = member.name(l), title = member.assignment(l).title;
      final (state, color) = _status(role, l);
      final active = selected == member;
      Widget emptyDesk() => Align(
        key: ValueKey('away-${member.id ?? role.name}'),
        alignment: Alignment.bottomCenter,
        child: AspectRatio(aspectRatio: 164 / 102, child: officeFrame(role, 0)),
      );
      final meeting = _meeting;
      final index = meeting?.members.indexOf(member) ?? -1;
      final sprite = _playing?.from == role
          ? emptyDesk()
          : meeting != null && index >= 0
          ? AnimatedBuilder(
              animation: _clock,
              child: officeSprite(role),
              builder: (_, seated) => meeting.progress(_clock.value, index) > 0
                  ? emptyDesk()
                  : seated!,
            )
          : officeSprite(role);
      final label = FittedBox(
        fit: BoxFit.scaleDown,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              name,
              style: TextStyle(
                fontSize: 13,
                color: AppColors.textPrimary,
                fontWeight: FontWeight.w600,
              ),
            ),
            if (view != null) ...[
              const SizedBox(width: 8),
              DecoratedBox(
                decoration: BoxDecoration(shape: BoxShape.circle, color: color),
                child: const SizedBox.square(dimension: 5),
              ),
              const SizedBox(width: 5),
              Text(
                state,
                style: TextStyle(
                  fontSize: 12,
                  color: color,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ],
        ),
      );
      return Semantics(
        key: active ? widget.selectedDesk : null,
        button: true,
        selected: active,
        label: view == null ? '$name · $title' : '$name · $title · $state',
        excludeSemantics: true,
        onTap: () => onPick(member),
        child: TextButton(
          key: member.id == null
              ? ValueKey(role)
              : ValueKey('desk-${member.id}'),
          onPressed: () => onPick(member),
          style: ButtonStyle(
            padding: const WidgetStatePropertyAll(EdgeInsets.zero),
            shape: WidgetStatePropertyAll(
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(7)),
            ),
            backgroundColor: WidgetStatePropertyAll(
              active
                  ? AppColors.accent.withValues(alpha: .12)
                  : Colors.transparent,
            ),
            side: WidgetStateProperty.resolveWith(
              (states) =>
                  active ||
                      states.contains(WidgetState.focused) ||
                      states.contains(WidgetState.hovered)
                  ? BorderSide(color: AppColors.accent, width: 2)
                  : BorderSide.none,
            ),
          ),
          child: list
              ? Padding(
                  padding: const EdgeInsets.symmetric(
                    vertical: 10,
                    horizontal: 6,
                  ),
                  child: Row(
                    children: [
                      SizedBox(width: 54, child: sprite),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Wrap(
                          alignment: WrapAlignment.spaceBetween,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          spacing: 8,
                          children: [
                            Text(
                              title,
                              style: TextStyle(color: AppColors.text),
                            ),
                            label,
                          ],
                        ),
                      ),
                    ],
                  ),
                )
              : Column(
                  children: [
                    Expanded(
                      child: SizedBox(width: double.infinity, child: sprite),
                    ),
                    Container(
                      margin: const EdgeInsets.fromLTRB(3, 2, 3, 4),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 9,
                        vertical: 5,
                      ),
                      decoration: BoxDecoration(
                        color: AppColors.code,
                        border: Border.all(color: AppColors.partBorder),
                        borderRadius: BorderRadius.circular(6),
                        boxShadow: const [
                          BoxShadow(
                            color: Color(0x24000000),
                            offset: Offset(0, 2),
                            blurRadius: 5,
                          ),
                        ],
                      ),
                      child: label,
                    ),
                  ],
                ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (list) ...[
          for (final group in widget.floor.zones.entries) ...[
            Text(
              '${group.key.zone(l)} · ${l.teamCount(group.value.length)}',
              style: TextStyle(
                fontWeight: FontWeight.w600,
                color: AppColors.textMuted,
              ),
            ),
            for (final member in group.value) desk(member),
          ],
        ] else
          ClipRRect(
            borderRadius: BorderRadius.circular(7),
            child: OfficeScene<_Member>(
              zones: widget.floor.zones,
              layout: layout,
              desk: desk,
              onMeeting: _reduced ? null : _toggleMeeting,
              meeting: _meeting != null,
              overlay: _meeting != null
                  ? OfficeRoundTable<_Member>(
                      _meeting!,
                      _clock,
                      layout,
                      describe: (member) {
                        final role = member.role;
                        final slot = widget.floor.zones[role]!.indexOf(member);
                        final line = switch (role) {
                          TeamRole.pm => l.teamMeetingPM,
                          TeamRole.ba => l.teamMeetingBA,
                          TeamRole.implementation => l.teamMeetingDev,
                          TeamRole.qa => l.teamMeetingQA,
                        };
                        return (
                          role: role,
                          desk: layout.seats[role]![slot],
                          tag: member.id ?? role.name,
                          caption: '${member.name(l)} · $line',
                        );
                      },
                    )
                  : _playing != null
                  ? _Walk(_playing!, _clock, layout)
                  : view != null &&
                        (view.returned || view.action == RebateAction.review)
                  ? Positioned(
                      left: layout.size.width / 2 - 12,
                      top: layout.seats[TeamRole.qa]!.first.center.dy - 24,
                      child: Icon(
                        view.returned
                            ? Codicons.arrowLeft
                            : Codicons.arrowRight,
                        size: 24,
                        color: view.returned
                            ? const Color(0xff932e21)
                            : const Color(0xff153d63),
                      ),
                    )
                  : null,
            ),
          ),
        if (selected != null)
          Column(
            key: widget.assignmentKey,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Divider(height: 24, color: AppColors.partBorder),
              Wrap(
                spacing: 12,
                runSpacing: 2,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    view == null
                        ? '${selected.name(l)} · ${selected.role.title(l)}'
                        : '${selected.role.title(l)} · ${_status(selected.role, l).$1}',
                    key: const ValueKey('member-detail'),
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      color: AppColors.textPrimary,
                    ),
                  ),
                  Text(
                    selected.assignment(l).title,
                    style: TextStyle(
                      color: AppColors.accent,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
              _duties(selected.assignment(l), l),
              if (links.isNotEmpty) Wrap(spacing: 8, children: links),
              if (view != null && selected.role == TeamRole.implementation)
                Text(
                  l.rebateProgress(
                    view.owner,
                    view.epoch,
                    view.failed,
                    view.limit,
                  ),
                ),
            ],
          ),
      ],
    );
  }
}
