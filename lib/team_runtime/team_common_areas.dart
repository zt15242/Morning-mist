part of 'office_scene.dart';

// Pixel dimensions of the furniture, excluding the localized caption.
enum TeamCommonArea {
  meetingRoom(104),
  pantry(80),
  lounge(104);

  const TeamCommonArea(this.width);
  final double width;
  static const height = 54.0;

  String title(AppLocalizations l) => switch (this) {
    meetingRoom => l.teamMeetingRoom,
    pantry => l.teamPantry,
    lounge => l.teamLounge,
  };
}

class _CommonArea extends StatelessWidget {
  const _CommonArea(
    this.area, {
    required this.miniature,
    this.onMeeting,
    this.playing = false,
  });
  final TeamCommonArea area;
  final bool miniature, playing;
  final VoidCallback? onMeeting;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final title = area.title(l);
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AspectRatio(
          aspectRatio: area.width / TeamCommonArea.height,
          child: CustomPaint(painter: _Furniture(area)),
        ),
        if (!miniature)
          Expanded(
            child: Center(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (onMeeting != null) ...[
                      Icon(
                        playing ? Icons.stop_circle : Icons.play_circle,
                        size: 18,
                        color: const Color(OfficePixels.pine),
                      ),
                      const SizedBox(width: 4),
                    ],
                    Text(
                      title,
                      style: const TextStyle(
                        fontSize: 13,
                        height: 1,
                        color: Color(0xff493525),
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
    if (onMeeting == null) {
      return Semantics(
        container: !miniature,
        image: !miniature,
        child: content,
      );
    }
    final action = playing ? l.teamStopMeeting : l.teamPlayMeeting;
    return Tooltip(
      message: action,
      excludeFromSemantics: true,
      child: Semantics(
        container: true,
        button: true,
        hint: action,
        child: TextButton(
          key: const ValueKey('meeting-room'),
          onPressed: onMeeting,
          style: TextButton.styleFrom(
            foregroundColor: const Color(OfficePixels.pine),
            padding: EdgeInsets.zero,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(5),
            ),
          ),
          child: content,
        ),
      ),
    );
  }
}

class _Furniture extends CustomPainter {
  const _Furniture(this.area);
  final TeamCommonArea area;

  @override
  void paint(Canvas canvas, Size size) {
    final pixel = size.width / area.width;
    canvas.save();
    canvas.scale(pixel);
    final art = OfficePixels(canvas);
    switch (area) {
      case TeamCommonArea.meetingRoom:
        art.meetingRoom();
      case TeamCommonArea.pantry:
        art.pantry();
      case TeamCommonArea.lounge:
        art.lounge();
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_Furniture oldDelegate) => area != oldDelegate.area;
}

// Use a shared pixel grid and palette for all three scenes. The floorboards
// and sunlight of the office backdrop show through between pieces.
class OfficePixels {
  OfficePixels(this.canvas);
  final Canvas canvas;
  final brush = Paint()..isAntiAlias = false;
  static const ink = 0xff5e4439, wood = 0xffb77850, oak = 0xffe6ad70;
  static const cream = 0xffffe6ad, white = 0xfffff9e9, shadow = 0x40593328;
  static const slate = 0xff38485a, blue = 0xff688da2, sky = 0xffb8dae0;
  static const pine = 0xff30594c, leaf = 0xff65935b, lime = 0xffa5bf66;
  static const coral = 0xffdc724f, gold = 0xffffc451;

  void block(double x, double y, double w, double h, int color) =>
      canvas.drawRect(Rect.fromLTWH(x, y, w, h), brush..color = Color(color));

  void box(double x, double y, double w, double h, int fill, [int edge = ink]) {
    block(x, y, w, h, edge);
    block(x + 1, y + 1, w - 2, h - 2, fill);
  }

  void cup(double x, double y, int color) {
    block(x, y + 4, 7, 1, shadow);
    box(x + 4, y + 1, 4, 3, cream);
    box(x, y, 6, 5, color);
    block(x + 1, y + 1, 4, 1, white);
  }

  void rug(int border, int fill) {
    block(7, 24, 90, 29, shadow);
    block(8, 23, 88, 29, border);
    block(10, 25, 84, 25, cream);
    block(11, 26, 82, 23, fill);
    for (var y = 24.0; y < 52; y += 3) {
      block(6, y, 2, 1, border);
      block(96, y, 2, 1, border);
    }
  }

  void meetingRoom() {
    rug(0xff718f98, 0xffa8c5c3);
    // Whiteboard on a wheeled stand, with a small branching diagram.
    for (final x in [33.0, 69.0]) {
      block(x, 17, 2, 9, slate);
      block(x - 2, 25, 6, 2, slate);
    }
    box(28, 1, 48, 19, sky, slate);
    block(30, 3, 44, 15, white);
    block(39, 9, 10, 1, blue);
    block(44, 6, 1, 8, blue);
    block(44, 6, 5, 1, blue);
    block(44, 13, 5, 1, blue);
    block(34, 8, 6, 4, coral);
    block(48, 5, 7, 3, leaf);
    block(48, 12, 7, 3, blue);
    block(60, 5, 5, 5, gold);
    block(67, 6, 4, 4, 0xff81bcaa);
    block(60, 17, 5, 1, coral);
    block(66, 17, 4, 1, blue);
    block(27, 19, 50, 1, slate);

    void chair(double x, double y) {
      block(x - 1, y + 10, 15, 2, shadow);
      block(x + 2, y + 7, 2, 4, slate);
      block(x + 9, y + 7, 2, 4, slate);
      box(x, y + 1, 13, 8, blue, slate);
      block(x + 1, y, 11, 1, slate);
      block(x + 2, y + 1, 9, 1, sky);
      block(x + 1, y + 7, 11, 1, 0xff49647c);
    }

    for (final x in [22.0, 46.0, 70.0]) {
      chair(x, 21);
    }
    block(15, 39, 74, 7, shadow);
    for (final x in [17.0, 83.0]) {
      box(x, 37, 4, 8, wood);
    }
    box(13, 27, 78, 14, wood);
    block(14, 28, 76, 10, oak);
    block(14, 28, 76, 1, cream);
    block(14, 37, 76, 1, cream);
    block(24, 31, 8, 5, white);
    block(25, 32, 5, 1, blue);
    block(25, 34, 3, 1, sky);
    block(48, 32, 8, 3, slate);
    block(50, 32, 4, 1, sky);
    cup(73, 30, white);
    for (final x in [22.0, 46.0, 70.0]) {
      chair(x, 39);
    }
  }

  void pantry() {
    // A tiled splashback and floating shelf behind the coffee bar.
    block(8, 42, 64, 4, shadow);
    box(11, 9, 58, 34, wood);
    block(12, 10, 56, 18, 0xffb0c2ac);
    for (var x = 13.0; x < 68; x += 7) {
      for (var y = 11.0; y < 27; y += 5) {
        block(x, y, 6, 4, 0xffe4e8cf);
      }
    }
    for (final x in [16.0, 24.0]) {
      box(x, 3, 6, 7, x == 16 ? oak : coral);
      block(x, 4, 6, 1, ink);
      block(x + 2, 6, 2, 2, white);
    }
    cup(44, 5, sky);
    cup(55, 5, white);
    box(9, 9, 62, 3, oak);
    for (final x in [13.0, 31.0, 49.0]) {
      box(x, 30, 18, 12, oak, wood);
      block(x + 1, 31, 16, 1, cream);
      block(x + 7, 33, 4, 1, ink);
    }
    box(7, 26, 66, 5, wood);
    block(8, 27, 64, 2, cream);
    // Espresso machine, drip tray, two cups and a carafe.
    box(16, 14, 21, 14, blue, slate);
    block(17, 15, 19, 3, sky);
    block(18, 16, 2, 1, coral);
    block(21, 16, 2, 1, leaf);
    block(29, 16, 5, 1, slate);
    block(19, 18, 15, 9, slate);
    block(24, 18, 5, 2, blue);
    block(26, 20, 1, 2, sky);
    cup(24, 22, white);
    cup(41, 23, coral);
    cup(50, 23, sky);
    box(60, 18, 6, 10, white);
    block(60, 19, 6, 2, wood);
    block(61, 22, 4, 4, oak);
    for (final x in [20.0, 47.0]) {
      block(x - 1, 49, 16, 2, shadow);
      block(x + 2, 40, 2, 10, ink);
      block(x + 9, 40, 2, 10, ink);
      block(x + 4, 46, 5, 1, wood);
      box(x, 38, 13, 5, coral);
      block(x + 1, 39, 11, 1, cream);
    }
  }

  void lounge() {
    rug(0xffbb7151, 0xffdf986e);
    // Brass floor lamp.
    block(13, 13, 2, 20, ink);
    block(9, 32, 10, 2, ink);
    box(8, 5, 12, 6, cream);
    box(6, 10, 16, 6, gold);
    block(9, 9, 10, 4, cream);
    block(12, 16, 4, 2, white);
    // Upholstery, split cushions and contrasting pillows.
    block(21, 32, 60, 6, shadow);
    for (final x in [25.0, 73.0]) {
      block(x, 32, 4, 4, ink);
    }
    box(24, 9, 54, 24, 0xff427967, pine);
    for (final x in [26.0, 51.0]) {
      box(x, 10, 25, 15, 0xff70aa90, pine);
      block(x + 1, 11, 23, 2, 0xff9ac9a1);
      box(x, 23, 25, 7, 0xff8ab99b, pine);
      block(x + 1, 24, 23, 1, 0xffbdd6a2);
    }
    for (final x in [20.0, 75.0]) {
      box(x, 19, 7, 15, 0xff528b78, pine);
      block(x + 1, 20, 5, 3, 0xff9ac9a1);
    }
    box(29, 16, 10, 9, gold, wood);
    block(30, 17, 8, 1, cream);
    box(63, 16, 10, 9, coral, ink);
    block(65, 18, 6, 1, cream);
    // Low table with a book and a drink.
    block(33, 44, 36, 4, shadow);
    block(36, 42, 3, 5, ink);
    block(63, 42, 3, 5, ink);
    box(32, 35, 38, 9, wood);
    block(33, 36, 36, 5, cream);
    block(38, 36, 10, 5, blue);
    block(39, 39, 9, 1, white);
    cup(57, 34, white);
    // Broad leaves and a ceramic pot.
    block(83, 33, 16, 2, shadow);
    block(90, 5, 2, 19, pine);
    for (final (x, y) in [(82.0, 9.0), (92.0, 3.0), (94.0, 14.0)]) {
      block(x, y, 7, 7, pine);
      block(x + 1, y, 5, 5, leaf);
      block(x + 1, y - 1, 4, 2, lime);
      block(x < 90 ? 87 : 91, y + 6, 5, 3, pine);
    }
    box(86, 24, 10, 10, white);
    block(93, 25, 2, 8, oak);
    box(84, 22, 14, 5, cream);
  }
}
