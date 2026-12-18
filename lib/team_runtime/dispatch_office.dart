part of 'project_team_view.dart';

/// Only a dispatch exchanges briefs and reports. A separately invited kickoff
/// can use the same room even when the batch came from saved history.
class _DispatchOffice extends StatefulWidget {
  const _DispatchOffice({
    required this.run,
    required this.kickoff,
    required this.zones,
    required this.titles,
    required this.history,
    required this.statuses,
    required this.activeChats,
    required this.viewport,
    required this.current,
    required this.onOpen,
  });

  final DispatchRun? run;
  final KickoffAttendance? kickoff;
  final Map<AgentThread, String> titles, statuses;
  final Map<AgentThread, HistoryDesk> history;
  final Map<TeamRole, List<AgentThread>> zones;
  final List<AgentThread> activeChats;
  final Size viewport;
  final AgentThread? current;
  final ValueChanged<AgentThread> onOpen;

  @override
  State<_DispatchOffice> createState() => _DispatchOfficeState();
}

class _DispatchOfficeState extends State<_DispatchOffice>
    with SingleTickerProviderStateMixin {
  late OfficeMeeting<AgentThread> _meeting;
  KickoffAttendance? _kickoff;
  late final AnimationController _clock =
      AnimationController(vsync: this, duration: Duration.zero)
        ..addStatusListener((status) {
          if (status == AnimationStatus.completed && _clock.value == 1) {
            setState(() {
              _atTable = false;
              _kickoff = null;
            });
          }
        });

  // DispatchRun is mutated in place. Snapshot transitions, not oldWidget.run
  // fields, so unrelated workspace notifications cannot replay a delivery.
  DispatchRun? _run;
  DispatchPhase? _phase;
  final _reported = <AgentThread>{};
  final _seen = <AgentThread>{};
  final _flights = <AgentThread, bool>{}; // false: brief, true: report
  bool _reduced = false, _atTable = false, _pendingMeeting = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduced =
        MediaQuery.disableAnimationsOf(context) ||
        !TickerMode.valuesOf(context).enabled;
    _sync();
  }

  @override
  void didUpdateWidget(_DispatchOffice oldWidget) {
    super.didUpdateWidget(oldWidget);
    _sync(allowBrief: true);
  }

  @override
  void dispose() {
    _clock.dispose();
    super.dispose();
  }

  void _clear() {
    _flights.clear();
    _pendingMeeting = _atTable = false;
    _kickoff = null;
    _clock.stop();
  }

  // The four chairs are representative. Keep every participant's own desk
  // and prefer one guest per zone before filling the other chairs.
  void _arrange(AgentThread pm, Iterable<AgentThread> workers) {
    final representatives = <AgentThread>{
      for (final zone in widget.zones.values)
        ?workers.where(zone.contains).firstOrNull,
      ...workers,
    };
    _meeting = OfficeMeeting([...representatives.take(3), pm]);
    _clock.duration = Duration(milliseconds: _meeting.duration);
  }

  // Only animate outgoing briefs for a dispatch started on this floor.
  // Mounting a floor mid-run restores its current status without replay.
  void _sync({bool allowBrief = false}) {
    final run = widget.run;
    final fresh = run != _run;
    if (fresh) {
      _clear();
      _reported.clear();
      _seen.clear();
      _run = run;
      _phase = null;
    }
    final previous = _phase;
    _phase = run?.phase;
    final visible = widget.zones.values.expand((g) => g).toSet();
    // A kickoff can preempt a review's walk back, or have no live run at
    // all. Receipts change captions, not the roster or the animation clock.
    final kickoff = widget.kickoff;
    if (kickoff != null) {
      final attendees = kickoff.statuses.keys;
      if (!visible.containsAll(attendees)) return _clear();
      if (kickoff.id != _kickoff?.id) {
        _clear();
        _arrange(kickoff.pm, attendees.where((t) => t != kickoff.pm));
        _atTable = true;
        _clock.reset();
        if (!_reduced) _clock.animateTo(_meeting.lastTurn);
      }
      _kickoff = kickoff;
      if (_reduced) _clock.value = _meeting.lastTurn;
      return;
    }
    if (_kickoff case final last?) {
      if (!last.canReturn ||
          _reduced ||
          _clock.value == 0 ||
          widget.activeChats.contains(last.pm) ||
          !_meeting.members.every((t) => t == last.pm || visible.contains(t))) {
        return _clear();
      }
      if (_clock.value <= _meeting.lastTurn) {
        // Mirror an unfinished walk, skipping any remaining speaker poses.
        final leaving = _meeting.lastTurn + 2 / _meeting.duration;
        _clock.forward(from: (1 - _clock.value).clamp(leaving, 1.0));
      }
      return;
    }
    final pm = run?.at('M01');
    final workers =
        run?.participants.where((t) => t != pm).toList() ?? <AgentThread>[];
    if (run == null ||
        pm == null ||
        !visible.contains(pm) ||
        !visible.containsAll(workers) ||
        workers.isEmpty ||
        (!run.active && run.phase != DispatchPhase.done) ||
        run.phase == DispatchPhase.waiting) {
      _clear();
      _seen.addAll(workers);
      return;
    }
    _arrange(pm, workers);
    if (_reduced) {
      _clear();
      _atTable = run.phase == DispatchPhase.summarizing;
      if (_atTable) _clock.value = _meeting.lastTurn;
      _seen.addAll(workers);
      _reported.addAll(workers.where(run.reported));
      return;
    }
    if (run.phase == DispatchPhase.done &&
        (fresh || previous == DispatchPhase.done)) {
      return;
    }
    for (final t in workers) {
      final arrived = _seen.add(t);
      if (run.reported(t)) {
        if (_reported.add(t) && !fresh) _flights[t] = true;
      } else if (arrived && allowBrief && run.phase == DispatchPhase.working) {
        _flights[t] = false;
      }
    }
    if (run.phase == DispatchPhase.summarizing ||
        run.phase == DispatchPhase.done) {
      if (!_atTable) {
        _pendingMeeting = true;
        _startMeetingIfReady();
      } else if (run.phase == DispatchPhase.done) {
        _clock.forward();
      }
    }
  }

  void _startMeetingIfReady() {
    if (!_pendingMeeting || _flights.isNotEmpty) return;
    _pendingMeeting = false;
    _atTable = true;
    _clock.reset();
    // Finish walking and taking turns even for a very fast summary. For a
    // long one, hold the final pose without ticking until the actual reply.
    _clock.animateTo(_phase == DispatchPhase.done ? 1 : _meeting.lastTurn);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final run = widget.run;
    final host = _kickoff?.pm;
    // An ordinary conversation may host a kickoff without an assigned PM
    // role. Keep its temporary desk only until the walk back has ended.
    final zones = {...widget.zones};
    if (host != null && !zones[TeamRole.pm]!.contains(host)) {
      zones[TeamRole.pm] = [...zones[TeamRole.pm]!, host];
    }
    final layout = TeamOfficeLayout(
      widget.viewport.width,
      MediaQuery.textScalerOf(context).scale(13) / 13,
      // Keep the standby desk and member count independent of chats.
      zones.map(
        (role, group) => MapEntry(
          role,
          (group.isEmpty ? 1 : group.length) +
              (role == TeamRole.pm ? widget.activeChats.length : 0),
        ),
      ),
      showStatus: true,
      minHeight: widget.viewport.height,
    );
    final roles = <AgentThread, (TeamRole?, int)>{
      for (final zone in zones.entries)
        for (final (i, thread) in zone.value.indexed) thread: (zone.key, i + 1),
      for (final (i, thread) in widget.activeChats.indexed)
        thread: (null, i + 1),
    };
    final participants =
        _kickoff?.statuses.keys ?? run?.participants ?? const <AgentThread>[];
    final seats = <AgentThread, Rect>{
      for (final t in participants)
        if (roles[t] case (final role?, final index))
          t: layout.seats[role]![index - 1],
    };
    String? jobTitle(AgentThread t) {
      if (t == host) return 'M01 ${TeamHandbook.current!.jobs['M01']!.title}';
      return _kickoff == null && seats.containsKey(t)
          ? run?.title(t)
          : widget.titles[t];
    }

    Widget? activity(AgentThread member) {
      if (!seats.containsKey(member)) return null;
      final role = roles[member]!.$1;
      if (role == null) return null;
      if (_atTable && _meeting.members.contains(member)) {
        final index = _meeting.members.indexOf(member);
        final empty = Align(
          key: ValueKey(('away', member)),
          alignment: Alignment.bottomCenter,
          child: AspectRatio(
            aspectRatio: 164 / 102,
            child: officeFrame(role, 0),
          ),
        );
        return AnimatedBuilder(
          animation: _clock,
          child: officeSprite(role),
          builder: (_, seated) =>
              _meeting.progress(_clock.value, index) > 0 ? empty : seated!,
        );
      }
      if (_kickoff != null ||
          _phase != DispatchPhase.working &&
              _phase != DispatchPhase.ready &&
              _phase != DispatchPhase.summarizing) {
        return null;
      }
      final reported = run!.reported(member);
      final manager = member == run.at('M01');
      if (!manager && !reported && member.shownStatus != ThreadStatus.running) {
        return null;
      }
      return Stack(
        fit: StackFit.expand,
        children: [
          officeSprite(role),
          Positioned(
            top: 0,
            right: 0,
            child: _DeskBubble(
              key: ValueKey((reported ? 'reported' : 'typing', member)),
              // M01's first reply is a plan, not a completed review. A
              // specialist's reply likewise isn't proof of acceptance.
              reported: reported && !manager,
              animate: !_reduced && !reported,
            ),
          ),
        ],
      );
    }

    String? objective(AgentThread thread) {
      if (run != null && run.active && run.at('M01') == thread) {
        return run.task;
      }
      final saved = widget.history[thread];
      if (saved != null) return saved.objective;
      final title = widget.titles[thread];
      if (title == null) return null;
      final prefix = '$title · ';
      if (!thread.title.startsWith(prefix)) return null;
      final goal = thread.title.substring(prefix.length).trim();
      return goal.isEmpty ? null : goal;
    }

    String? historyStatus(AgentThread t) {
      if (t.shownStatus != ThreadStatus.idle) return null;
      final desk = widget.history[t];
      if (desk == null) return null;
      final zh = l.localeName.startsWith('zh');
      return switch (desk.state) {
        'reported' => zh ? '已回报' : 'Reported',
        'blocked' => zh ? '有阻塞' : 'Blocked',
        'failed' => zh ? '失败' : 'Failed',
        'pending' => zh ? '待处理' : 'Pending',
        'unknown' => zh ? '回报未知' : 'Unknown',
        _ => zh ? '历史' : 'History',
      };
    }

    return OfficeScene<AgentThread>(
      zones: zones,
      activeChats: widget.activeChats,
      layout: layout,
      standbyDesk: (role) =>
          _Desk.standby(role, key: ValueKey('standby-${role.name}')),
      desk: (thread) => _Desk(
        key: ValueKey(('desk', thread)),
        thread: thread,
        role: roles[thread]!.$1,
        number: roles[thread]!.$2,
        selected: widget.current == thread,
        onOpen: () => widget.onOpen(thread),
        sprite: activity(thread),
        objective: objective(thread),
        dispatchStatus: widget.statuses[thread] ?? historyStatus(thread),
        jobTitle: jobTitle(thread),
      ),
      overlay: _atTable
          ? OfficeRoundTable<AgentThread>(
              _meeting,
              _clock,
              layout,
              describe: (t) {
                final zone = roles[t]!.$1!;
                final manager = t == _meeting.members.last;
                final title = jobTitle(t) ?? zone.short(l);
                final status = _kickoff?.statuses[t] ?? widget.statuses[t];
                return (
                  role: zone,
                  desk: seats[t]!,
                  tag: manager
                      ? 'pm'
                      : _meeting.members
                                .where((m) => roles[m]!.$1 == zone)
                                .length ==
                            1
                      ? zone.name
                      : title,
                  caption: manager
                      ? status ??
                            (_phase == DispatchPhase.done
                                ? 'PM · ${l.teamSummarized}'
                                : l.teamDispatchSummary)
                      : '$title · ${status ?? l.teamReturned}',
                );
              },
            )
          : _flights.isEmpty
          ? null
          : IgnorePointer(
              child: ExcludeSemantics(
                child: RepaintBoundary(
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      for (final MapEntry(key: t, value: returning)
                          in _flights.entries)
                        _OfficeLetter(
                          key: ValueKey((run, t, returning)),
                          pm: seats[run!.at('M01')]!,
                          worker: seats[t]!,
                          role: roles[t]!.$1!,
                          member: t,
                          returning: returning,
                          onEnd: () => setState(() {
                            _flights.remove(t);
                            _startMeetingIfReady();
                          }),
                        ),
                    ],
                  ),
                ),
              ),
            ),
    );
  }
}

class _OfficeLetter extends StatelessWidget {
  const _OfficeLetter({
    super.key,
    required this.pm,
    required this.worker,
    required this.member,
    required this.role,
    required this.returning,
    required this.onEnd,
  });
  final Rect pm, worker;
  final AgentThread member;
  final TeamRole role;
  final bool returning;
  final VoidCallback onEnd;

  @override
  Widget build(BuildContext context) {
    Offset anchor(Rect seat) =>
        Offset(seat.center.dx, seat.top + seat.width * .24);
    final from = anchor(returning ? worker : pm);
    final to = anchor(returning ? pm : worker);
    final delay = returning ? 0 : (role.index - 1).clamp(0, 3) * 160;
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: Duration(milliseconds: 1100 + delay),
      onEnd: onEnd,
      child: CustomPaint(
        key: ValueKey((returning ? 'report' : 'brief', member)),
        size: const Size(28, 24),
        painter: _MessagePixels(returning ? _Mark.report : _Mark.brief),
      ),
      builder: (_, t, letter) {
        final u = ((t * (1100 + delay) - delay) / 1100).clamp(0.0, 1.0);
        final p = Curves.easeInOut.transform(u);
        final point = Offset.lerp(from, to, p)! - Offset(0, 112 * p * (1 - p));
        return Stack(
          children: [
            Positioned(
              left: point.dx - 14,
              top: point.dy - 12,
              child: Transform.scale(
                scale: (8 * u * (1 - u)).clamp(0.0, 1.0),
                child: letter,
              ),
            ),
          ],
        );
      },
    );
  }
}

class _DeskBubble extends StatelessWidget {
  const _DeskBubble({super.key, required this.reported, required this.animate});
  final bool reported, animate;

  @override
  Widget build(BuildContext context) {
    Widget bubble(int step) => CustomPaint(
      size: const Size(28, 24),
      painter: _MessagePixels(reported ? _Mark.report : _Mark.dots, step),
    );
    if (!animate) return bubble(-1);
    // A short typing flourish, then leave a steady indicator during long jobs.
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: const Duration(milliseconds: 3600),
      builder: (_, t, _) => bubble(t == 1 ? -1 : (t * 18).floor() % 3),
    );
  }
}

enum _Mark { brief, report, dots }

class _MessagePixels extends CustomPainter {
  const _MessagePixels(this.mark, [this.step = -1]);
  final _Mark mark;
  final int step;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.scale(size.width / 14);
    final art = OfficePixels(canvas);
    const ink = OfficePixels.slate;
    switch (mark) {
      case _Mark.brief:
        art.box(0, 1, 14, 10, OfficePixels.cream, ink);
        for (var i = 1.0; i <= 5; i++) {
          art.block(i, i + 1, 2, 1, ink);
          art.block(12 - i, i + 1, 2, 1, ink);
        }
      case _Mark.report:
        art.box(2, 0, 10, 12, OfficePixels.white, ink);
        art.block(4, 2, 6, 2, OfficePixels.leaf);
        art.block(4, 6, 6, 1, ink);
        art.block(4, 8, 4, 1, ink);
      case _Mark.dots:
        art.box(0, 0, 14, 10, OfficePixels.white, ink);
        art.block(2, 9, 4, 2, ink);
        art.block(2, 11, 2, 1, ink);
        art.block(3, 9, 2, 1, OfficePixels.white);
        for (var i = 0; i < 3; i++) {
          art.block(3.0 + i * 3, i == step ? 2 : 4, 2, 2, ink);
        }
    }
  }

  @override
  bool shouldRepaint(_MessagePixels oldDelegate) =>
      mark != oldDelegate.mark || step != oldDelegate.step;
}
