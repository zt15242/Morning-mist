part of 'office_scene.dart';

// Each row uses the same registration as the seated asset. Column zero is
// the empty desk, the remaining columns are left step, standing, right step.
Widget officeFrame(TeamRole role, int column) => ClipRect(
  child: FractionallySizedBox(
    widthFactor: 4,
    heightFactor: 4,
    alignment: Alignment(column * 2 / 3 - 1, role.index * 2 / 3 - 1),
    child: Image.asset(
      'assets/team/handoff.png',
      filterQuality: FilterQuality.none,
      excludeFromSemantics: true,
      fit: BoxFit.fill,
    ),
  ),
);

// Keep the original delegates even when the floor reflows. Only the paths
// depend on geometry. An early arrival is also a late departure.
class OfficeMeeting<T> {
  OfficeMeeting(this.members)
    : assert(members.isNotEmpty && members.length <= 4);

  final List<T> members;
  static const _stagger = 300, _turn = 1300;
  int get _arrival => 1520 + (members.length - 1) * 440;
  int get duration => 2 * _arrival + members.length * _turn;
  // A live meeting can hold on the final speaker until the PM finishes.
  double get lastTurn => (duration - _arrival - 1) / duration;

  double progress(double t, int index) {
    final ms = math.min(t, 1 - t) * duration - index * _stagger;
    return (ms / (1460 + index * 140)).clamp(0.0, 1.0);
  }

  int? speaker(double t) {
    final turn = ((t * duration - _arrival) / _turn).floor();
    return turn >= 0 && turn < members.length ? turn : null;
  }
}

class OfficeRoundTable<T> extends StatelessWidget {
  const OfficeRoundTable(
    this.meeting,
    this.clock,
    this.layout, {
    super.key,
    required this.describe,
  });
  final OfficeMeeting<T> meeting;
  final Animation<double> clock;
  final TeamOfficeLayout layout;
  final ({TeamRole role, Rect desk, String tag, String caption}) Function(T)
  describe;

  @override
  Widget build(BuildContext context) {
    final delegates = meeting.members.map(describe).toList();
    final room = layout.commonAreas[TeamCommonArea.meetingRoom]!;
    final pixel = room.width / TeamCommonArea.meetingRoom.width;
    final width = layout.size.width;
    final singleBank = layout.signs.values.first.width > width / 2;
    final lounge = layout.commonAreas[TeamCommonArea.lounge]!;
    // In a stacked layout the corridor between the pantry and lounge leads
    // upstairs to the table. A single bank leaves a free lane on its left.
    final aisle = singleBank
        ? width * .055
        : lounge.top > room.top
        ? lounge.left
        : width / 2;
    final routes = <PathMetric>[];
    for (final (i, member) in delegates.indexed) {
      final desk = member.desk;
      final y = desk.top + desk.width * .31;
      final seatX = room.left + pixel * (i.isEven ? 28.5 : 76.5);
      final seatY = room.top + pixel * (i < 2 ? 20 : 44);
      final door = i < 2 ? room.left + pixel * (i.isEven ? 6 : 98) : seatX;
      // On a four-across floor, leave through the adjacent gap instead
      // of walking through another member's workstation to the center.
      final exitX = layout.fourAcross
          ? desk.center.dx +
                (desk.center.dx < aisle ? 1 : -1) * (desk.width / 2 + 24)
          : aisle;
      final path = Path()
        ..moveTo(desk.center.dx, y)
        ..lineTo(exitX, y)
        ..lineTo(exitX, room.bottom - 3)
        ..lineTo(door, room.bottom - 3)
        ..lineTo(door, seatY)
        ..lineTo(seatX, seatY);
      routes.add(path.computeMetrics().single);
    }

    return IgnorePointer(
      child: RepaintBoundary(
        child: AnimatedBuilder(
          animation: clock,
          builder: (context, _) {
            final t = clock.value;
            final speaker = meeting.speaker(t);
            final ms = t * meeting.duration;
            final sprites = <Widget>[];
            for (final (i, member) in delegates.indexed) {
              final p = meeting.progress(t, i);
              if (p == 0) continue;
              final route = routes[i];
              final point = route
                  .getTangentForOffset(route.length * p)!
                  .position;
              final seated = p == 1;
              final speaking = speaker == i;
              final size = pixel * (30 + 8 * (1 - p));
              final stride = const [1, 2, 3, 2][(ms ~/ 95) % 4];
              final bob = speaking
                  ? math.sin(ms / 96).abs() * pixel * 1.5
                  : 0.0;
              sprites.add(
                Positioned(
                  left: point.dx - size * 82 / 102,
                  top: point.dy - size / 2 - bob,
                  width: size * 164 / 102,
                  height: seated ? size * .7 + bob : size,
                  child: KeyedSubtree(
                    key: ValueKey('attendee-${member.tag}'),
                    child: ClipRect(
                      // Hide the seated legs behind the table or chair back.
                      child: OverflowBox(
                        alignment: Alignment.topCenter,
                        minHeight: size,
                        maxHeight: size,
                        child: officeFrame(member.role, seated ? 2 : stride),
                      ),
                    ),
                  ),
                ),
              );
              if (speaking) {
                sprites.add(
                  Positioned(
                    left: point.dx + size * .25,
                    top: point.dy - size * .54 - bob,
                    child: Icon(
                      Icons.volume_up_rounded,
                      size: math.max(16, pixel * 11),
                      color: const Color(0xff153d63),
                    ),
                  ),
                );
              }
            }
            return Stack(
              children: [
                ...sprites,
                if (speaker != null)
                  Positioned(
                    left: math.max(4, room.center.dx - 126),
                    width: math.min(252, width - 8),
                    top: room.top - 45,
                    height: 37,
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: _speech(
                          delegates[speaker].tag,
                          delegates[speaker].caption,
                        ),
                      ),
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _speech(String tag, String caption) {
    return Semantics(
      liveRegion: true,
      child: Container(
        key: ValueKey('speaker-$tag'),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: const Color(OfficePixels.white),
          border: Border.all(color: const Color(OfficePixels.slate), width: 2),
          borderRadius: BorderRadius.circular(5),
          boxShadow: const [
            BoxShadow(color: Color(OfficePixels.shadow), offset: Offset(2, 3)),
          ],
        ),
        child: Text(
          caption,
          style: const TextStyle(
            fontSize: 15,
            height: 1.1,
            fontWeight: FontWeight.w600,
            color: Color(OfficePixels.slate),
          ),
        ),
      ),
    );
  }
}
