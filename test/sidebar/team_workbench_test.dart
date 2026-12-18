import 'dart:io';

import 'package:bao_markdown/bao_markdown.dart' show MarkdownEditor;
import 'package:baocode/chat/chat_screen.dart';
import 'package:baocode/chat/side_panel/side_panel_controller.dart';
import 'package:baocode/chat/side_panel/side_panel_view.dart';
import 'package:baocode/customize/customization_store.dart';
import 'package:baocode/l10n/l10n.dart';
import 'package:baocode/main.dart';
import 'package:baocode/platform/data_dir.dart';
import 'package:baocode/settings/app_locale.dart';
import 'package:baocode/sidebar/sidebar.dart';
import 'package:baocode/stash/stash_controller.dart';
import 'package:baocode/stash/stash_disk.dart';
import 'package:baocode/stash/stash_host.dart';
import 'package:baocode/stash/stash_store.dart';
import 'package:baocode/stash/stash_view.dart';
import 'package:baocode/team_runtime/project_store.dart';
import 'package:baocode/team_runtime/project_team_view.dart';
import 'package:baocode/team_runtime/team_workbench.dart';
import 'package:baocode/workspace/islands.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory temp;
  late DataDirectory original;
  late File database;
  setUp(() {
    original = DataDirectory.current;
    temp = Directory.systemTemp.createTempSync('rebate-workbench-');
    DataDirectory.current = DataDirectory(temp.path);
    database = File('${DataDirectory.current.stateDir}/team/rebate-v1.db');
  });
  tearDown(() {
    DataDirectory.current = original;
    temp.deleteSync(recursive: true);
  });

  Future<void> tap(WidgetTester t, Finder f) async {
    await t.ensureVisible(f);
    await t.pump();
    await t.tap(f);
    await t.pump();
    await t.pump(const Duration(milliseconds: 350));
    expect(t.takeException(), isNull);
  }

  test(
    'a large role grows its own zone without overlapping adjacent desks',
    () {
      for (final width in [298.0, 680.0, 1100.0]) {
        final plan = TeamOfficeLayout(width, 1.5, {
          TeamRole.pm: 1,
          TeamRole.ba: 9,
          TeamRole.implementation: 2,
          TeamRole.qa: 3,
        });
        final analysts = plan.seats[TeamRole.ba]!;
        expect(analysts, hasLength(9));
        expect(analysts.last.top, greaterThan(analysts.first.top));
        expect(analysts.last.bottom, lessThan(plan.signs[TeamRole.qa]!.top));
        final bounds = Offset.zero & plan.size;
        final items = [
          ...plan.signs.values,
          ...plan.seats.values.expand((v) => v),
        ];
        for (final (i, item) in items.indexed) {
          expect(bounds.contains(item.topLeft), isTrue);
          expect(bounds.contains(item.bottomRight), isTrue);
          expect(items.skip(i + 1).any(item.deflate(.01).overlaps), isFalse);
        }
      }
    },
  );

  test('commons reflow above all 30 desks without changing the seat plan', () {
    for (final (width, scale) in [(298.0, 1.5), (420.0, 1.0), (725.0, 1.0)]) {
      final plan = TeamOfficeLayout(width, scale, {
        TeamRole.pm: 2,
        TeamRole.ba: 6,
        TeamRole.implementation: 14,
        TeamRole.qa: 8,
      });
      final rooms = plan.commonAreas;
      expect(rooms.keys, unorderedEquals(TeamCommonArea.values));
      final seats = plan.seats.values.expand((group) => group);
      expect(seats, hasLength(30));
      final meeting = rooms[TeamCommonArea.meetingRoom]!;
      final pantry = rooms[TeamCommonArea.pantry]!;
      if (width == 298) {
        expect(meeting.bottom, lessThan(pantry.top));
      } else {
        expect(meeting.top, pantry.top);
      }
      for (final room in rooms.values) {
        expect(room.left, greaterThanOrEqualTo(0));
        expect(room.right, lessThanOrEqualTo(width));
        expect(room.bottom, lessThan(plan.signs[TeamRole.pm]!.top));
        expect(rooms.values.where(room.deflate(.01).overlaps), hasLength(1));
        expect(seats.any(room.overlaps), isFalse);
      }
    }
  });

  Future<void> meetingOffice(
    WidgetTester t, {
    bool reduced = false,
    double width = 1440,
  }) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = Size(width, 1000);
    await t.pumpWidget(
      MaterialApp(
        locale: const Locale('zh'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: MediaQuery(
          data: MediaQueryData(
            size: t.view.physicalSize,
            disableAnimations: reduced,
          ),
          child: Scaffold(body: TeamWorkbench(onClose: () {})),
        ),
      ),
    );
  }

  Finder tag(String name) => find.byKey(ValueKey(name));
  final room = tag('meeting-room');
  final play = find.byTooltip('播放开会动画');
  final stop = find.byTooltip('停止开会动画');

  testWidgets(
    'meeting delegates leave their own desks, speak in turn and return',
    (t) async {
      addTearDown(t.view.reset);
      await meetingOffice(t);
      await t.pumpAndSettle();
      expect(play, findsOneWidget);
      Focus.of(t.element(find.text('会议室'))).requestFocus();
      await t.pump();
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      await t.pump();
      await t.pump(const Duration(milliseconds: 100));
      expect(stop, findsOneWidget);
      expect(tag('away-pm'), findsOneWidget);
      expect(tag('away-ba'), findsNothing);
      final start = t.getCenter(tag('attendee-pm'));
      await t.pump(const Duration(milliseconds: 200));
      expect(t.getCenter(tag('attendee-pm')).dx, greaterThan(start.dx));
      await t.pump(const Duration(milliseconds: 2800));
      final table = t.getRect(room);
      final people = TeamRole.values.map((r) => r.name);
      final seats = <Offset>{};
      for (final id in people) {
        expect(tag('away-$id'), findsOneWidget);
        final pos = t.getCenter(tag('attendee-$id'));
        expect(table.contains(pos), isTrue);
        seats.add(pos);
      }
      expect(seats, hasLength(4));
      for (final id in people) {
        expect(tag('speaker-$id'), findsOneWidget);
        await t.pump(const Duration(milliseconds: 1300));
        expect(tag('speaker-$id'), findsNothing);
      }
      await t.pump(const Duration(milliseconds: 1800));
      expect(tag('away-qa'), findsNothing);
      expect(tag('away-pm'), findsOneWidget);
      await t.pumpAndSettle();
      for (final id in people) {
        expect(tag('away-$id'), findsNothing);
        expect(tag('attendee-$id'), findsNothing);
      }
      expect(play, findsOneWidget);
      expect(find.text('0 次模拟请求'), findsOneWidget);
      await tap(t, room);
      await tap(t, room);
      expect(play, findsOneWidget);
      expect(tag('away-pm'), findsNothing);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'sample floors keep nondelegates seated and cancel meetings on navigation',
    (t) async {
      addTearDown(t.view.reset);
      await meetingOffice(t);
      await t.pumpAndSettle();
      await tap(t, tag('floor-2'));
      await tap(t, room);
      await t.pump(const Duration(seconds: 3));
      for (final id in ['p1', 'p2', 'p4', 'p6']) {
        expect(tag('away-$id'), findsOneWidget);
        expect(
          t.getRect(room).contains(t.getCenter(tag('attendee-$id'))),
          isTrue,
        );
      }
      for (final id in ['p3', 'p5', 'p7']) {
        expect(tag('away-$id'), findsNothing);
        expect(tag('attendee-$id'), findsNothing);
      }
      await tap(t, tag('desk-p7'));
      expect(find.text('苏禾 · 测试工程师'), findsWidgets);
      expect(stop, findsOneWidget);
      await tap(t, tag('floor-3'));
      expect(play, findsOneWidget);
      expect(tag('attendee-p1'), findsNothing);
      await tap(t, room);
      await t.pump(const Duration(milliseconds: 2300));
      for (final id in ['i1', 'i2', 'i3']) {
        expect(tag('away-$id'), findsOneWidget);
      }
      await tap(t, find.text('列表'));
      expect(room, findsNothing);
      await tap(t, find.text('工位'));
      expect(play, findsOneWidget);
      expect(tag('away-i1'), findsNothing);
      await meetingOffice(t, width: 360);
      await t.pumpAndSettle();
      await tap(t, tag('floor-2'));
      await tap(t, room);
      await t.pump(const Duration(seconds: 3));
      expect(tag('away-p3'), findsOneWidget);
      expect(tag('away-p4'), findsNothing);
      await t.pumpWidget(const SizedBox.shrink());
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
    },
  );

  testWidgets('meeting yields to committed work, replay and reduced motion', (
    t,
  ) async {
    addTearDown(t.view.reset);
    await meetingOffice(t);
    await t.pumpAndSettle();
    await tap(t, find.byKey(const ValueKey(RebateAction.propose)));
    await tap(t, room);
    await tap(t, find.byKey(const ValueKey(RebateAction.activate)));
    expect(tag('walking-pm'), findsOneWidget);
    expect(tag('attendee-pm'), findsNothing);
    await tap(t, room);
    expect(tag('walking-pm'), findsNothing);
    expect(tag('attendee-pm'), findsOneWidget);
    await tap(t, find.byTooltip('重播交接动画'));
    expect(tag('walking-pm'), findsOneWidget);
    expect(tag('attendee-pm'), findsNothing);
    await tap(t, room);
    await meetingOffice(t, reduced: true);
    expect(play, findsNothing);
    expect(stop, findsNothing);
    expect(find.text('会议室'), findsOneWidget);
    expect(tag('away-pm'), findsNothing);
    await meetingOffice(t);
    expect(play, findsOneWidget);
    expect(find.byKey(const ValueKey(RebateAction.decide)), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'floor changes stop handoffs, isolate sample rosters and preserve progress',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1440, 900);
      addTearDown(t.view.reset);
      await t.pumpWidget(
        MaterialApp(
          locale: const Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: TeamWorkbench(onClose: () {})),
        ),
      );
      await t.pumpAndSettle();
      Finder key(String name) => find.byKey(ValueKey(name));
      const rooms = ['会议室', '茶水间', '休息区'];
      for (final room in rooms) {
        expect(find.bySemanticsLabel(room), findsOneWidget);
        expect(find.text(room), findsOneWidget);
      }
      expect(key('floor-4'), findsNothing);
      expect(find.text('项目管理 · 1 人'), findsOneWidget);
      expect(find.text('需求分析 · 1 人'), findsOneWidget);
      expect(find.text('实施交付 · 1 人'), findsOneWidget);
      expect(find.text('质量测试 · 1 人'), findsOneWidget);
      final decide = find.byKey(const ValueKey(RebateAction.decide));
      for (final a in [RebateAction.propose, RebateAction.activate]) {
        await tap(t, find.byKey(ValueKey(a)));
      }
      expect(key('walking-pm'), findsOneWidget);
      expect(decide, findsOneWidget);
      final requests = t.widget<Text>(find.textContaining('次模拟请求')).data!;
      expect(
        t.getTopLeft(key('floor-3')).dy,
        lessThan(t.getTopLeft(key('floor-2')).dy),
      );
      await tap(t, key('floor-2'));
      expect(key('walking-pm'), findsNothing);
      expect(decide, findsNothing);
      expect(find.textContaining('次模拟请求'), findsNothing);
      expect(find.text('交付物与证据'), findsNothing);
      expect(find.text('协作动态'), findsNothing);
      expect(find.byTooltip('重播交接动画'), findsNothing);
      expect(find.textContaining('本地示例'), findsOneWidget);
      expect(find.text('项目成员 · 7 人'), findsOneWidget);
      expect(find.text('2F  客户门户'), findsNWidgets(2));
      expect(find.text('需求分析 · 2 人'), findsOneWidget);
      expect(find.text('实施交付 · 2 人'), findsOneWidget);
      expect(find.text('质量测试 · 2 人'), findsOneWidget);
      for (var i = 1; i <= 7; i++) {
        expect(key('desk-p$i').hitTestable(), findsOneWidget);
        expect(key('roster-p$i'), findsOneWidget);
      }
      expect(t.getCenter(key('desk-p2')).dy, t.getCenter(key('desk-p5')).dy);
      expect(
        t.getCenter(key('desk-p2')).dx,
        lessThan(t.getCenter(key('desk-p5')).dx),
      );
      for (final (id, name) in [('p3', '方宁'), ('p4', '陆晨')]) {
        await tap(t, key('desk-$id'));
        expect(t.widget<Text>(key('member-detail')).data, '$name · 实施顾问');
      }
      await tap(t, find.text('列表'));
      for (final room in rooms) {
        expect(find.text(room), findsNothing);
      }
      expect(t.widget<Text>(key('member-detail')).data, '陆晨 · 实施顾问');
      await tap(t, key('roster-p7'));
      expect(key('desk-p4'), findsOneWidget);
      expect(key('desk-p5'), findsOneWidget);
      expect(t.widget<Text>(key('member-detail')).data, '苏禾 · 测试工程师');
      await tap(t, key('floor-3'));
      expect(find.text('3F  库存看板'), findsNWidgets(2));
      expect(find.text('项目成员 · 3 人'), findsOneWidget);
      expect(find.textContaining('需求分析'), findsNothing);
      expect(key('member-detail'), findsNothing);
      expect(find.textContaining('苏禾'), findsNothing);
      await tap(t, find.text('工位'));
      await tap(t, key('floor-1'));
      expect(key('walking-pm'), findsNothing);
      expect(find.text(requests), findsOneWidget);
      expect(decide, findsOneWidget);
      await tap(t, find.byTooltip('重播交接动画'));
      expect(key('walking-pm'), findsOneWidget);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'search reaches a second floor by name and project at scaled narrow and desktop widths',
    (t) async {
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      for (final width in [360.0, 980.0, 1440.0]) {
        t.view.physicalSize = Size(width, 840);
        await t.pumpWidget(
          MaterialApp(
            locale: const Locale('en'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: MediaQuery(
              data: MediaQueryData(
                size: t.view.physicalSize,
                textScaler: TextScaler.linear(width < 400 ? 1.5 : 1),
              ),
              child: Scaffold(body: TeamWorkbench(onClose: () {})),
            ),
          ),
        );
        await t.pumpAndSettle();
        final search = find.byTooltip('Find a project, member or role');
        await tap(t, search);
        final field = find.byType(TextField);
        await t.enterText(field, 'missing');
        await t.pump();
        expect(find.text('No matching projects or members'), findsOneWidget);
        await t.enterText(field, 'API INTEGRATION');
        await t.pump();
        expect(tag('match-p3'), findsNothing);
        await tap(t, tag('match-p4'));
        expect(tag('desk-p4').hitTestable(), findsOneWidget);
        expect(find.text('API integration engineer'), findsOneWidget);
        expect(find.textContaining('duplicate requests'), findsOneWidget);
        expect(find.text('Hand off to'), findsOneWidget);
        expect(find.text('He Su'), findsNWidgets(2));
        await tap(t, search);
        await t.enterText(field, 'yuan XU');
        await t.pump();
        await tap(t, find.byKey(const ValueKey('match-p6')));
        expect(
          t.widget<Text>(find.byKey(const ValueKey('member-detail'))).data,
          'Yuan Xu · QA engineer',
        );
        expect(
          find.byKey(const ValueKey('desk-p6')).hitTestable(),
          findsOneWidget,
        );
        expect(find.text('Testing · 2 members'), findsOneWidget);
        for (final room in ['Meeting room', 'Pantry', 'Lounge']) {
          expect(find.text(room), findsOneWidget);
        }
        for (var i = 1; i <= 7; i++) {
          expect(find.byKey(ValueKey('desk-p$i')), findsOneWidget);
        }
        await tap(t, search);
        await t.enterText(field, 'inventory');
        await t.pump();
        await tap(t, find.byKey(const ValueKey('floor-3')));
        expect(find.byKey(const ValueKey('desk-i1')), findsOneWidget);
        expect(find.byKey(const ValueKey('member-detail')), findsNothing);
        await tap(t, search);
        await t.enterText(field, 'requirements');
        await t.pump();
        await tap(t, find.byKey(const ValueKey('match-p5')));
        expect(
          find.byKey(const ValueKey('desk-p5')).hitTestable(),
          findsOneWidget,
        );
        expect(
          t.widget<Text>(find.byKey(const ValueKey('member-detail'))).data,
          'Qing Shen · Business analyst',
        );
        await tap(t, find.text('List'));
        expect(find.text('Requirements · 2 members'), findsOneWidget);
        await tap(t, find.text('Desks'));
        await t.pumpWidget(const SizedBox.shrink());
      }
    },
  );

  testWidgets(
    'specialties identify distinct owners and local handoffs on every floor',
    (t) async {
      addTearDown(t.view.reset);
      await meetingOffice(t);
      await t.pumpAndSettle();
      for (final (role, title, recipient) in [
        (TeamRole.pm, '返利项目经理', 'BA'),
        (TeamRole.ba, '返利规则分析师', '实施 · QA'),
        (TeamRole.implementation, '返利核算实施顾问', 'QA'),
        (TeamRole.qa, '返利独立复核员', 'PM'),
      ]) {
        await tap(t, find.byKey(ValueKey(role)));
        expect(find.text(title), findsOneWidget);
        expect(find.text(recipient), findsWidgets);
      }
      expect(find.text('0 次模拟请求'), findsOneWidget);
      await tap(t, find.byTooltip('搜索项目、成员或岗位'));
      await t.enterText(find.byType(TextField), '接口集成');
      await t.pump();
      expect(tag('match-p3'), findsNothing);
      await tap(t, tag('match-p4'));
      expect(find.text('陆晨 · 实施顾问'), findsOneWidget);
      expect(find.textContaining('失败重试'), findsOneWidget);
      expect(find.text('接口字段映射表、联调记录'), findsNWidgets(2));
      await tap(t, find.text('列表'));
      for (final (id, title, duty, recipient) in [
        ('p1', '门户项目经理', '提交用户审批', '陈航 · 沈晴'),
        ('p2', '业务流程分析师', '补充资料', '方宁 · 徐远'),
        ('p5', '数据权限分析师', '可编辑的字段', '方宁 · 陆晨 · 苏禾'),
        ('p3', '门户配置顾问', '字段可见性', '徐远'),
        ('p4', '接口集成工程师', '状态同步', '苏禾'),
        ('p6', '业务验收测试工程师', '独立验证工单提交', '林悦'),
        ('p7', '集成与权限测试工程师', '数据隔离', '林悦'),
        ('i1', '库存看板项目经理', '可用库存口径', '江川 · 宋雨'),
        ('i2', '库存看板实施顾问', '按仓库汇总', '宋雨'),
        ('i3', '库存对账测试工程师', '库存台账', '周岚'),
      ]) {
        if (id == 'i1') await tap(t, tag('floor-3'));
        expect(
          find.descendant(
            of: tag('roster-$id'),
            matching: find.textContaining(title),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(of: tag('desk-$id'), matching: find.text(title)),
          findsOneWidget,
        );
        await tap(t, tag('roster-$id'));
        expect(find.textContaining(duty), findsOneWidget);
        expect(find.text(recipient), findsWidgets);
        expect(find.text('交接给'), findsOneWidget);
      }
      await t.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'desktop office shows four zones and opens real seats without changing drafts',
    (t) async {
      t.view.physicalSize = const Size(1440, 900);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final workspace = Workspace.mock();
      final originalThread = workspace.current!;
      originalThread.session.draft.save(
        'not sent',
        const TextSelection.collapsed(offset: 8),
        [],
      );
      final previous = StashController.current;
      final stash = StashController.current = StashController(
        store: StashStore(MemoryStashDisk()),
        workspace: workspace,
        host: StashHost(channel: const MethodChannel('test/team-stash')),
      );
      addTearDown(() {
        StashController.current = previous;
        stash.dispose();
      });
      await t.pumpWidget(
        BaoCodeApp(
          workspace: workspace,
          customizations: CustomizationStore(
            homeDir: temp.path,
            configDir: temp.path,
          ),
          appLocale: AppLocale(storage: MemoryLocaleStorage('zh-cn')),
        ),
      );
      await t.pump(const Duration(milliseconds: 400));
      Finder menu(String name) =>
          find.descendant(of: find.byType(Sidebar), matching: find.text(name));
      final shortcut = find.byKey(const ValueKey('open-team-panel'));
      final team = find.byKey(const ValueKey(SidePanelSection.team));
      final office = find.byType(ProjectTeamView);
      final panel = find.byType(AgentSidePanelView);
      final chat = find.byType(ChatScreen);
      final editor = find.byType(MarkdownEditor);
      final originalEditor = t.element(editor);
      void checkSplit() {
        expect(find.descendant(of: panel, matching: office), findsOneWidget);
        expect(
          t.getRect(chat).right,
          lessThanOrEqualTo(t.getRect(office).left),
        );
        expect(t.widget<IslandTab>(team).active, isTrue);
        expect(
          t.widget<ChatScreen>(chat).session,
          same(workspace.current!.session),
        );
        expect(shortcut, findsNothing);
      }

      expect(menu('AI 团队'), findsNothing);
      expect(t.getCenter(shortcut).dy, lessThan(90));
      expect(database.existsSync(), isFalse);
      await tap(t, shortcut);
      checkSplit();
      expect(t.element(editor), same(originalEditor));
      expect(t.widget<MarkdownEditor>(editor).controller.text, 'not sent');
      expect(find.byType(Dialog), findsNothing);
      final state = t.element(office);
      for (final width in [680.0, 990.0, 1440.0]) {
        t.view.physicalSize = Size(width, 780);
        await t.pump();
        await t.pump(const Duration(milliseconds: 350));
        await t.pump();
        expect(t.takeException(), isNull);
        expect(t.element(office), same(state));
        checkSplit();
      }
      final sash = find.byKey(const ValueKey('side-panel-sash'));
      await t.drag(sash, const Offset(500, 0));
      await t.pump();
      expect(t.getSize(panel).width, AgentSidePanel.minWidth);
      checkSplit();
      await t.drag(sash, const Offset(-360, 0));
      await t.pump();
      expect(t.getSize(panel).width, greaterThan(500));
      checkSplit();
      Finder inTeam(Finder matching) =>
          find.descendant(of: find.byType(ProjectTeamView), matching: matching);
      expect(inTeam(find.text(originalThread.project.root)), findsOneWidget);
      expect(inTeam(find.text(originalThread.title)), findsNothing);
      expect(inTeam(find.text('会议室')), findsOneWidget);
      expect(
        inTeam(find.byKey(const ValueKey('zone-unassigned'))),
        findsNothing,
      );
      expect(inTeam(find.byKey(const ValueKey('meeting-room'))), findsNothing);
      expect(find.byType(TeamWorkbench), findsNothing);
      expect(find.textContaining('季度返利'), findsNothing);
      expect(find.textContaining('模拟请求'), findsNothing);
      expect(find.byTooltip('团队 · 季度返利'), findsNothing);
      expect(database.existsSync(), isFalse);
      await tap(t, menu('Stash'));
      expect(find.byType(StashView), findsOneWidget);
      expect(find.byType(ProjectTeamView), findsNothing);
      await tap(t, menu(originalThread.title));
      checkSplit();
      await tap(t, find.byKey(const ValueKey(SidePanelSection.changes)));
      expect(office, findsNothing);
      expect(t.widget<MarkdownEditor>(editor).controller.text, 'not sent');
      await tap(t, team);
      checkSplit();
      await tap(t, find.byType(SidePanelToggle));
      expect(office, findsNothing);
      await tap(t, shortcut);
      checkSplit();
      expect(inTeam(find.byType(ListTile)), findsNothing);
      expect(inTeam(find.byType(OutlinedButton)), findsNothing);
      expect(inTeam(find.text('自动派活')), findsNothing);
      final other = workspace.threads.firstWhere(
        (thread) =>
            thread != originalThread &&
            thread.project == originalThread.project,
      );
      workspace.assignTeamRole(originalThread, TeamRole.qa);
      workspace.assignTeamRole(other, TeamRole.ba);
      await t.pump();
      expect(inTeam(find.byKey(const ValueKey('zone-qa'))), findsOneWidget);
      await tap(t, inTeam(find.byKey(ValueKey(('desk', other)))));
      expect(workspace.current, same(other));
      checkSplit();
      expect(t.widget<MarkdownEditor>(editor).controller.text, isEmpty);
      await tap(t, inTeam(find.byKey(ValueKey(('desk', originalThread)))));
      expect(workspace.current, same(originalThread));
      checkSplit();
      expect(originalThread.session.draft.content, 'not sent');
      expect(t.widget<MarkdownEditor>(editor).controller.text, 'not sent');
      await tap(t, menu('新对话'));
      expect(office, findsNothing);
      expect(workspace.current!.project, same(originalThread.project));
      await tap(t, team);
      checkSplit();
      expect(database.existsSync(), isFalse);
      await t.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets('explicit office sample restores signed evidence', (t) async {
    addTearDown(t.view.reset);
    await meetingOffice(t);
    await t.pumpAndSettle();
    Future<void> act(RebateAction a) => tap(t, find.byKey(ValueKey(a)));
    await act(RebateAction.propose);
    await act(RebateAction.activate);
    expect(find.textContaining('3,600 元'), findsOneWidget);
    await act(RebateAction.decide);
    await act(RebateAction.review);
    expect(find.text('0.02 元'), findsOneWidget);
    expect(find.text('0.01 元'), findsOneWidget);
    await tap(t, find.text('核对退回依据'));
    expect(find.textContaining('evidence · F-01'), findsOneWidget);
    await act(RebateAction.takeOver);
    await act(RebateAction.handBack);
    await act(RebateAction.repair);
    expect(find.text('按原封存值复测'), findsOneWidget);
    await act(RebateAction.review);
    await act(RebateAction.summarize);
    final sign = find.byKey(const ValueKey(RebateAction.sign));
    expect(t.widget<FilledButton>(sign).onPressed, isNull);
    final reason = find.descendant(
      of: find.byType(TeamWorkbench),
      matching: find.byType(TextField),
    );
    await t.ensureVisible(reason);
    await t.enterText(reason, '确认同季样例');
    await t.pump();
    await act(RebateAction.sign);
    await t.pumpWidget(const SizedBox.shrink());
    await meetingOffice(t);
    await t.pumpAndSettle();
    expect(find.text('8 次模拟请求'), findsOneWidget);
    expect(find.text('已签收'), findsOneWidget);
    expect(find.textContaining('确认同季样例'), findsWidgets);
    await t.pumpWidget(const SizedBox.shrink());
    final reopened = RebateRuntime.open(database);
    expect(reopened.snapshot().readOnly, isFalse);
    expect(reopened.snapshot().action, RebateAction.signed);
    reopened.close();
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets(
    'desks follow committed work, replay and interruption stay local',
    (t) async {
      t.view.physicalSize = const Size(1280, 880);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      Future<void> render({bool reduced = false}) => t.pumpWidget(
        MaterialApp(
          locale: const Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: MediaQuery(
            data: MediaQueryData(
              size: t.view.physicalSize,
              disableAnimations: reduced,
            ),
            child: Scaffold(body: TeamWorkbench(onClose: () {})),
          ),
        ),
      );
      Future<void> act(RebateAction action) =>
          tap(t, find.byKey(ValueKey(action)));
      Finder walking(TeamRole role) =>
          find.byKey(ValueKey('walking-${role.name}'));
      final replay = find.byTooltip('重播交接动画');
      await render();
      await t.pumpAndSettle();
      expect(replay, findsNothing);
      await act(RebateAction.propose);
      await act(RebateAction.activate);
      expect(walking(TeamRole.pm), findsOneWidget);
      final before = t.getCenter(walking(TeamRole.pm));
      await t.pump(const Duration(milliseconds: 200));
      expect(t.getCenter(walking(TeamRole.pm)).dx, greaterThan(before.dx));
      await act(RebateAction.decide);
      expect(walking(TeamRole.pm), findsNothing);
      expect(walking(TeamRole.ba), findsOneWidget);
      await t.pump(const Duration(milliseconds: 2200));
      expect(walking(TeamRole.implementation), findsOneWidget);
      await t.pumpAndSettle();
      await act(RebateAction.review);
      expect(walking(TeamRole.qa), findsOneWidget);
      final start = t.getCenter(walking(TeamRole.qa));
      await t.pump(const Duration(milliseconds: 200));
      expect(t.getCenter(walking(TeamRole.qa)).dx, lessThan(start.dx));
      await tap(t, find.byKey(const ValueKey(TeamRole.implementation)));
      expect(find.textContaining('实施顾问 ·'), findsOneWidget);
      await t.pumpAndSettle();
      expect(walking(TeamRole.qa), findsNothing);
      await tap(t, replay);
      expect(walking(TeamRole.qa), findsOneWidget);
      await tap(t, find.text('列表'));
      expect(walking(TeamRole.qa), findsNothing);
      await tap(t, find.text('工位'));
      expect(walking(TeamRole.qa), findsNothing);
      await tap(t, replay);
      await render(reduced: true);
      expect(walking(TeamRole.qa), findsNothing);
      expect(replay, findsNothing);
      expect(find.text('5 次模拟请求'), findsOneWidget);
      await act(RebateAction.takeOver);
      await act(RebateAction.handBack);
      await act(RebateAction.repair);
      expect(walking(TeamRole.implementation), findsNothing);
      await render();
      await act(RebateAction.review);
      expect(walking(TeamRole.qa), findsOneWidget);
      await t.pumpWidget(const SizedBox.shrink());
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'manual deferral and a bounded extra round require separate reasons',
    (t) async {
      t.view.physicalSize = const Size(1040, 700);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final seed = RebateRuntime.open(
        database,
        failedRepairs: 2,
        canPause: false,
      );
      for (var i = 0; i < 3; i++) {
        await seed.apply(seed.snapshot());
      }
      seed.close();
      await t.pumpWidget(
        MaterialApp(
          locale: const Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: TeamWorkbench(onClose: () {})),
        ),
      );
      await t.pumpAndSettle();
      Future<void> act(RebateAction a) => tap(t, find.byKey(ValueKey(a)));
      Future<void> approve(RebateAction a, String reason) async {
        expect(
          t.widget<FilledButton>(find.byKey(ValueKey(a))).onPressed,
          isNull,
        );
        final field = find.byType(TextField);
        await t.ensureVisible(field);
        await t.enterText(field, reason);
        await t.pump();
        await act(a);
      }

      await approve(RebateAction.defer, '另行跟进跨季字段');
      await act(RebateAction.review);
      await act(RebateAction.takeOver);
      await act(RebateAction.handBack);
      for (var i = 0; i < 2; i++) {
        await act(RebateAction.repair);
        await act(RebateAction.review);
      }
      expect(find.text('9 次模拟请求'), findsOneWidget);
      await approve(RebateAction.grant, '核对舍入方式');
      expect(find.text('9 次模拟请求'), findsOneWidget);
      expect(find.textContaining('复测失败 2/3'), findsOneWidget);
      await act(RebateAction.repair);
      await act(RebateAction.review);
      expect(
        find.byKey(const ValueKey(RebateAction.summarize)),
        findsOneWidget,
      );
      await t.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'narrow, wide and scaled read-only desktop never dispatch or displace the writer',
    (t) async {
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final writer = RebateRuntime.open(database, canPause: false);
      addTearDown(writer.close);
      for (var i = 0; i < 3; i++) {
        await writer.apply(writer.snapshot());
      }
      final seq = writer.snapshot().sequence;
      for (final width in [1060.0, 360.0, 620.0, 1440.0]) {
        t.view.physicalSize = Size(width, 560);
        await t.pumpWidget(
          MaterialApp(
            locale: const Locale('en'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: MediaQuery(
              data: MediaQueryData(
                size: t.view.physicalSize,
                textScaler: TextScaler.linear(width < 700 ? 1.5 : 1),
              ),
              child: Scaffold(body: TeamWorkbench(onClose: () {})),
            ),
          ),
        );
        await t.pumpAndSettle();
        expect(t.takeException(), isNull);
        expect(find.textContaining('read-only'), findsOneWidget);
        expect(find.byKey(const ValueKey(RebateAction.defer)), findsNothing);
        await tap(t, find.text('List'));
        await tap(t, find.text('Desks'));
      }
      await t.pumpWidget(const SizedBox.shrink());
      expect(writer.snapshot().sequence, seq);
    },
  );
}
