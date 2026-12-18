import 'dart:math' as math;
import 'dart:ui' show PathMetric;

import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../theme/workbench_theme.dart' show themeColors;
import 'team_role.dart';

part 'team_common_areas.dart';
part 'team_meeting.dart';

extension TeamRoleLabel on TeamRole {
  String short(AppLocalizations l) => switch (this) {
    TeamRole.pm => 'PM',
    TeamRole.ba => 'BA',
    TeamRole.implementation => l.teamImpl,
    TeamRole.qa => 'QA',
  };

  String zone(AppLocalizations l) => switch (this) {
    TeamRole.pm => l.teamZonePM,
    TeamRole.ba => l.teamZoneBA,
    TeamRole.implementation => l.teamZoneDelivery,
    TeamRole.qa => l.teamZoneQA,
  };

  String title(AppLocalizations l) => switch (this) {
    TeamRole.pm => l.teamPM,
    TeamRole.ba => l.teamBA,
    TeamRole.implementation => l.teamDeveloper,
    TeamRole.qa => l.teamQA,
  };
}

// The directory, interactive desks and handoff paths share one floor plan.
// Two banks of desks flank the aisle. Only desk rows grow with headcount.
class TeamOfficeLayout {
  TeamOfficeLayout(
    double width,
    double scale,
    Map<TeamRole?, int> counts, {
    bool showStatus = false,
    double minHeight = 0,
  }) {
    final roles = counts.keys.toList();
    final largestGroup = counts.values.fold(0, math.max);
    // A short, wide window has space for a single row of full-size desks.
    fourAcross =
        minHeight > 0 &&
        minHeight < 640 * scale &&
        width >= math.max(1000 * scale, minHeight * 1.85) &&
        roles.length == 4 &&
        largestGroup == 1;
    final stack =
        roles.length == 1 ||
        (width < 500 * scale && (showStatus || largestGroup > 1));
    final columns = fourAcross ? 4 : (stack ? 1 : 2);
    final deskRows = (roles.length / columns).ceil();
    final floorWidth = width * .78;
    final aisle = math.min(56.0, width * .08);
    final signHeight = 13 * scale + 11;
    final nameHeight = (showStatus ? 32 : 19) * scale + 11;
    // Only the project office has its own viewport. The sample workbench
    // scrolls the whole dashboard, including the room and its directory.
    final bounded = minHeight > 0;
    final (rowGap, signGap, commonGap) = bounded
        ? (8.0, 4.0, 8.0)
        : (12.0, 5.0, 10.0);
    // The window sills end at y=70 in the 768 x 416 backdrop. Leave room
    // for the speaker caption even when the room is very narrow.
    var top = bounded
        ? math.max(47.0, 74.0 * math.min(width / 768, minHeight / 416))
        : (width * .124).clamp(40.0, 104.0) + 7;
    final wallScale = math.min(width / 768, top / 74);
    final rows = width < 420 * scale.clamp(1, 1.4)
        ? const [
            [TeamCommonArea.meetingRoom],
            [TeamCommonArea.pantry, TeamCommonArea.lounge],
          ]
        : const [TeamCommonArea.values];
    double units(List<TeamCommonArea> row) =>
        row.fold(0.0, (sum, area) => sum + area.width);
    // Budget for one line per role. Scale only the artwork, never the labels.
    // Extra members and larger text can still grow the scrollable floor.
    final commonPixel = bounded && !fourAcross ? 1.6 : 2.0;
    final captions =
        rows.length * (signHeight + commonGap) +
        deskRows * (signHeight + signGap + nameHeight + rowGap);
    final artwork =
        rows.length * TeamCommonArea.height * commonPixel + deskRows * 102;
    final artScale = bounded && columns > 1
        ? ((minHeight - top - captions) / artwork).clamp(.6, 1.0)
        : 1.0;
    final pixel = math.min(
      commonPixel * artScale,
      floorWidth / units(rows.last),
    );
    final deskLimit = bounded ? (164 * artScale).floorToDouble() : 174.0;
    // Keep small teams together. More desks can use the full width between
    // the plants before adding another line.
    final bank = math.min(
      (floorWidth - (columns - 1) * aisle) / columns,
      math.max(280.0, largestGroup * deskLimit),
    );
    for (final row in rows) {
      final gap = bounded && row.length > 1
          ? ((floorWidth - units(row) * pixel) / (row.length - 1)).clamp(
              0.0,
              fourAcross ? 80.0 : 36.0,
            )
          : 0.0;
      var left = (width - units(row) * pixel - gap * (row.length - 1)) / 2;
      final height = TeamCommonArea.height * pixel + signHeight;
      for (final area in row) {
        commonAreas[area] = Rect.fromLTWH(
          left,
          top,
          area.width * pixel,
          height,
        );
        left += area.width * pixel + gap;
      }
      top += height + commonGap;
    }
    for (var i = 0; i < roles.length; i += columns) {
      var bottom = top;
      final row = roles.skip(i).take(columns);
      final span = row.length == 1 ? floorWidth : bank;
      final margin = (width - span * row.length - aisle * (row.length - 1)) / 2;
      final across = math.max(1, (span / (91 * scale)).floor());
      final slots = math.min(
        across,
        math.max(1, row.map((r) => counts[r]!).reduce(math.max)),
      );
      final deskWidth = math.min(deskLimit, span / slots);
      final deskHeight = deskWidth * 102 / 164 + nameHeight;
      for (final (side, role) in row.indexed) {
        final count = counts[role]!;
        final left = margin + side * (bank + aisle);
        final perRow = math.min(across, count);
        signs[role] = Rect.fromLTWH(left, top, span, signHeight);
        final desks = seats[role] = [];
        for (var j = 0; j < count; j++) {
          final line = j ~/ perRow;
          final inLine = math.min(perRow, count - line * perRow);
          desks.add(
            Rect.fromLTWH(
              left + (span - inLine * deskWidth) / 2 + (j % perRow) * deskWidth,
              top + signHeight + signGap + line * (deskHeight + 6),
              deskWidth,
              deskHeight,
            ),
          );
        }
        bottom = math.max(
          bottom,
          desks.isEmpty
              ? top + signHeight + signGap + deskHeight
              : desks.last.bottom,
        );
      }
      top = bottom + rowGap;
    }
    if (top < minHeight && roles.isNotEmpty) {
      final gap = math.min(32.0, (minHeight - top) / (deskRows + 1));
      for (final (i, role) in roles.indexed) {
        final offset = Offset(0, gap * (1 + i ~/ columns));
        signs[role] = signs[role]!.shift(offset);
        seats[role] = [for (final rect in seats[role]!) rect.shift(offset)];
      }
    }
    size = Size(width, math.max(top, minHeight));
    // Extra desk rows extend the wood floor without stretching the windows.
    _backdropHeight = math.max(416.0, size.height / wallScale);
  }

  late final bool fourAcross;
  late final Size size;
  late final double _backdropHeight;
  final commonAreas = <TeamCommonArea, Rect>{};
  final signs = <TeamRole?, Rect>{};
  final seats = <TeamRole?, List<Rect>>{};
}

Widget officeSprite(TeamRole role) => Image.asset(
  'assets/team/${role.name}.png',
  filterQuality: FilterQuality.none,
  fit: BoxFit.contain,
  alignment: Alignment.bottomCenter,
  excludeFromSemantics: true,
);

// Extend the room with just the wood texture between the two rows of
// furniture. The wall and the edges of the room are drawn exactly once.
Widget _officeBackdrop(double height) {
  final room = Image.asset(
    'assets/team/office.png',
    filterQuality: FilterQuality.none,
    excludeFromSemantics: true,
    color: themeColors.dark ? const Color(0x33253449) : null,
    colorBlendMode: BlendMode.srcATop,
    fit: BoxFit.fill,
  );
  Widget strip(double y, double length, double sourceY, {bool wood = false}) =>
      Positioned(
        top: y,
        left: 0,
        right: 0,
        height: length,
        child: Stack(
          children: [
            Positioned(
              top: -sourceY,
              left: wood ? -168 : 0,
              width: wood ? 1104 : 768,
              height: 416,
              child: room,
            ),
          ],
        ),
      );
  return FittedBox(
    fit: BoxFit.fill,
    child: SizedBox(
      width: 768,
      height: height,
      child: Stack(
        children: [
          strip(0, 252, 0),
          for (var y = 252.0; y < height - 164; y += 112)
            strip(y, math.min(112, height - 164 - y), 252, wood: true),
          strip(height - 164, 164, 252),
        ],
      ),
    ),
  );
}

class OfficeScene<T> extends StatelessWidget {
  const OfficeScene({
    super.key,
    required this.zones,
    required this.layout,
    required this.desk,
    this.standbyDesk,
    this.activeChats = const [],
    this.miniature = false,
    this.onMeeting,
    this.meeting = false,
    this.overlay,
  });
  final Map<TeamRole?, List<T>> zones;
  // Extra seats after the PM desks, outside the role's member count.
  final List<T> activeChats;
  final TeamOfficeLayout layout;
  final Widget Function(T) desk;
  // Only for layouts reserving a seat for each empty role.
  final Widget Function(TeamRole)? standbyDesk;
  final bool miniature, meeting;
  final VoidCallback? onMeeting;
  final Widget? overlay;

  @override
  Widget build(BuildContext context) => SizedBox.fromSize(
    size: layout.size,
    child: Stack(
      fit: StackFit.expand,
      children: [
        _officeBackdrop(layout._backdropHeight),
        for (final entry in layout.commonAreas.entries)
          Positioned.fromRect(
            rect: entry.value,
            child: _CommonArea(
              entry.key,
              miniature: miniature,
              playing: meeting,
              onMeeting: entry.key == TeamCommonArea.meetingRoom
                  ? onMeeting
                  : null,
            ),
          ),
        for (final group in zones.entries) ...[
          if (!miniature)
            Positioned.fromRect(
              rect: layout.signs[group.key]!,
              child: Center(
                child: _zoneSign(
                  context.l10n,
                  group.key,
                  group.value.isEmpty && standbyDesk != null
                      ? null
                      : group.value.length,
                ),
              ),
            ),
          if (group.value.isEmpty && group.key != null && standbyDesk != null)
            Positioned.fromRect(
              rect: layout.seats[group.key]!.first,
              child: standbyDesk!(group.key!),
            ),
          for (final (i, member) in group.value.indexed)
            Positioned.fromRect(
              key: ObjectKey(member),
              rect: layout.seats[group.key]![i],
              child: desk(member),
            ),
          if (group.key == TeamRole.pm)
            for (final (i, chat) in activeChats.indexed)
              Positioned.fromRect(
                key: ObjectKey(chat),
                rect: layout
                    .seats[group.key]![math.max(1, group.value.length) + i],
                child: desk(chat),
              ),
        ],
        ?overlay,
      ],
    ),
  );
}

Widget _zoneSign(AppLocalizations l, TeamRole? role, int? count) {
  final title = role?.zone(l) ?? l.teamUnassigned;
  final color = switch (role) {
    TeamRole.pm => const Color(0xff435a77),
    TeamRole.ba => const Color(0xff865035),
    TeamRole.implementation => const Color(0xff336455),
    TeamRole.qa => const Color(0xff66507b),
    null => const Color(0xff515960),
  };
  return FittedBox(
    fit: BoxFit.scaleDown,
    child: Container(
      key: ValueKey('zone-${role?.name ?? 'unassigned'}'),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: color,
        border: Border.all(color: const Color(0xff553d32)),
        boxShadow: const [
          BoxShadow(color: Color(0x664f321f), offset: Offset(0, 2)),
        ],
      ),
      child: Text(
        count == null ? title : '$title · ${l.teamCount(count)}',
        style: const TextStyle(
          fontSize: 13,
          height: 1,
          fontWeight: FontWeight.w600,
          color: Color(0xfffff9e9),
        ),
      ),
    ),
  );
}
