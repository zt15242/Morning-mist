part of 'team_workbench.dart';

// Only show a transfer after the runtime has produced the corresponding result.
// Replaying this sequence has no access to the command or approval handlers.
extension _OfficeDelivery on RebateView {
  _Handoff? get handoff => switch (action) {
    RebateAction.decide => _Handoff.plan,
    RebateAction.review =>
      latest(TeamStep.review) == null &&
              latest(TeamStep.candidate)?['version'] == 1
          ? _Handoff.rules
          : _Handoff.submit,
    RebateAction.takeOver ||
    RebateAction.grant ||
    RebateAction.repair when returned => _Handoff.issue,
    RebateAction.summarize => _Handoff.pass,
    _ => null,
  };
}

enum _Handoff {
  plan(TeamRole.pm, TeamRole.ba),
  rules(TeamRole.ba, TeamRole.implementation),
  submit(TeamRole.implementation, TeamRole.qa),
  issue(TeamRole.qa, TeamRole.implementation),
  pass(TeamRole.qa, TeamRole.pm);

  const _Handoff(this.from, this.to);
  final TeamRole from, to;
  bool get diagonal => this == rules || this == pass;
  _Handoff? get next => this == rules ? submit : null;
}

class _Walk extends StatelessWidget {
  const _Walk(this.route, this.clock, this.layout);
  final TeamOfficeLayout layout;
  final _Handoff route;
  final Animation<double> clock;

  @override
  Widget build(BuildContext context) => IgnorePointer(
    child: ExcludeSemantics(
      child: RepaintBoundary(
        child: LayoutBuilder(
          builder: (context, box) {
            final w = box.maxWidth;
            final source = layout.seats[route.from]!.single;
            final target = layout.seats[route.to]!.single;
            final direction = (target.center.dx - source.center.dx).sign;
            final size = (source.width * .51).clamp(44.0, 90.0);
            // The sprite sits above the caption in each desk's bounds.
            Offset anchor(Rect seat) =>
                Offset(seat.center.dx, seat.top + seat.width * .31);
            final start = anchor(source) + Offset(direction * size * .4, 0);
            final stop = Offset(w / 2 + direction * w * .05, anchor(target).dy);
            final receiver =
                anchor(target) + Offset(-direction * size * .4, size * .075);
            final paper = size * .29;
            final color = switch (route) {
              _Handoff.issue => const Color(0xffa53b2d),
              _Handoff.pass => const Color(0xff38713b),
              _ => const Color(0xff345b86),
            };
            // Follow the aisle rather than cutting across the desk labels.
            Offset position(double p) {
              if (!route.diagonal) return Offset.lerp(start, stop, p)!;
              final turn = Offset(w / 2, start.dy);
              final end = Offset(w / 2, stop.dy);
              if (p < .41) return Offset.lerp(start, turn, p / .41)!;
              if (p < .86) return Offset.lerp(turn, end, (p - .41) / .45)!;
              return Offset.lerp(end, stop, (p - .86) / .14)!;
            }

            return AnimatedBuilder(
              animation: clock,
              builder: (context, _) {
                final t = clock.value;
                final distance = t < .42
                    ? t / .42
                    : t < .64
                    ? 1.0
                    : (1 - t) / .36;
                const steps = [1, 2, 3, 2];
                final stride = (t * (route.diagonal ? 24 : 18)).floor();
                final frame = distance < 1 ? steps[stride % steps.length] : 2;
                final walker = position(distance);
                final hand =
                    walker + Offset(direction * size * .23, size * .045);
                final transfer = ((t - .43) / .16).clamp(0.0, 1.0);
                final note =
                    Offset.lerp(hand, receiver, transfer)! -
                    Offset(0, size * .48 * transfer * (1 - transfer));
                return Stack(
                  children: [
                    Positioned(
                      left: walker.dx - size * 82 / 102,
                      top: walker.dy - size / 2,
                      width: size * 164 / 102,
                      height: size,
                      child: KeyedSubtree(
                        key: ValueKey('walking-${route.from.name}'),
                        child: officeFrame(route.from, frame),
                      ),
                    ),
                    if (t < .82)
                      Positioned(
                        left: note.dx - paper / 2,
                        top: note.dy - paper / 2,
                        child: Transform.scale(
                          scale: t < .72 ? 1 : (.82 - t) * 10,
                          child: Container(
                            width: paper,
                            height: paper,
                            decoration: BoxDecoration(
                              color: const Color(0xfffff8de),
                              border: Border.all(color: color, width: 2),
                              boxShadow: const [
                                BoxShadow(
                                  color: Color(0x40251010),
                                  offset: Offset(1, 2),
                                  blurRadius: 2,
                                ),
                              ],
                            ),
                            child: Icon(
                              switch (route) {
                                _Handoff.issue => Icons.priority_high,
                                _Handoff.pass => Icons.check,
                                _ => Icons.notes,
                              },
                              color: color,
                              size: paper * .74,
                            ),
                          ),
                        ),
                      ),
                  ],
                );
              },
            );
          },
        ),
      ),
    ),
  );
}
