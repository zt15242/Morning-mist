import 'dart:io';

import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/kernel_event.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/l10n/l10n.dart';
import 'package:baocode/platform/data_dir.dart';
import 'package:baocode/team_runtime/office_scene.dart';
import 'package:baocode/team_runtime/project_team_view.dart';
import 'package:baocode/team_runtime/team_role.dart';
import 'package:baocode/workspace/preference_store.dart';
import 'package:baocode/workspace/session_tools.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _Kernel
    with KernelEventSource
    implements AgentKernel, RunsBackgroundTasks {
  _Kernel(this.descriptor, this.sessionId);

  @override
  final KernelDescriptor descriptor;
  @override
  String? sessionId;
  @override
  KernelHealth get health => KernelHealth.ready;
  @override
  Future<void> get stopped async {}
  @override
  void cancel() {}
  @override
  void stopTask(String taskId) => fail('unexpected stop');
  @override
  void moveToBackground(String toolUseId) => fail('unexpected move');
  @override
  void release() {}
  @override
  void dispose() => closeEvents();
  @override
  void prepare() => fail('office must not prepare a kernel');
  @override
  void restart() => fail('office must not restart a kernel');
  @override
  void send(KernelTurn turn) => fail('office must not send a message');
  @override
  void answer(String requestId, InteractionAnswer answer) =>
      fail('unexpected answer');
}

class _Catalog implements SessionCatalog {
  final ids = {
    '/one/app': ['a', 'b'],
    '/two/app': ['c'],
  };
  @override
  Future<List<ProjectRecord>> projects() async => [
    for (final path in ids.keys)
      ProjectRecord(path: path, sessions: await sessionsIn(path)),
  ];
  @override
  Future<List<SessionRecord>> sessionsIn(String cwd) async => [
    for (final id in ids[cwd]!)
      SessionRecord(
        id: id,
        cwd: cwd,
        title: 'QA manager',
        updatedAt: DateTime(2026),
      ),
  ];
  @override
  Future<void> delete(String id) => throw UnimplementedError();
}

void main() {
  late DataDirectory original;
  late Directory temp;
  late _Catalog catalog;
  late MemoryPreferenceStore preferences, drafts;
  late KernelDescriptor descriptor;
  late List<_Kernel> opened;
  setUp(() {
    original = DataDirectory.current;
    temp = Directory.systemTemp.createTempSync('project-team-');
    DataDirectory.current = DataDirectory(temp.path);
    catalog = _Catalog();
    preferences = MemoryPreferenceStore();
    drafts = MemoryPreferenceStore();
    opened = [];
    descriptor = KernelDescriptor(
      id: 'test',
      label: 'Local',
      icon: Icons.chat,
      description: '',
      catalog: catalog,
      create: (context) {
        final kernel = _Kernel(descriptor, context.resume?.id);
        opened.add(kernel);
        return kernel;
      },
    );
  });
  tearDown(() {
    final sample = File('${DataDirectory.current.stateDir}/team/rebate-v1.db');
    DataDirectory.current = original;
    expect(sample.existsSync(), isFalse);
    temp.deleteSync(recursive: true);
  });

  Future<Workspace> load() async {
    final workspace = Workspace(
      kernels: [descriptor],
      preferences: preferences,
      drafts: drafts,
    );
    await workspace.load();
    return workspace;
  }

  Future<void> show(
    WidgetTester t,
    Workspace w, {
    bool reduced = false,
    double scale = 1,
    bool chinese = false,
    ValueChanged<AgentThread>? open,
  }) async {
    await t.pumpWidget(
      MaterialApp(
        locale: chinese ? const Locale('zh') : const Locale('en'),
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: MediaQuery(
          data: MediaQueryData(
            disableAnimations: reduced,
            textScaler: TextScaler.linear(scale),
          ),
          child: Scaffold(
            body: ListenableBuilder(
              listenable: w,
              builder: (context, _) => ProjectTeamView(
                workspace: w,
                thread: w.current!,
                onOpenAgent: open ?? (_) {},
              ),
            ),
          ),
        ),
      ),
    );
    await t.pump();
  }

  Finder desk(AgentThread agent) => find.byKey(ValueKey(('desk', agent)));
  Finder standby(TeamRole role) => find.byKey(ValueKey('standby-${role.name}'));
  Finder sprite(TeamRole role) =>
      find.image(AssetImage('assets/team/${role.name}.png'));
  Future<void> tap(WidgetTester t, Finder target) async {
    await t.ensureVisible(target);
    await t.pump();
    await t.tap(target);
    await t.pumpAndSettle();
  }

  final l = englishLocalizations;

  for (final (width, zh) in [(280.0, true), (375.0, false)]) {
    testWidgets(
      'empty board switches by keyboard without opening chats at $width',
      (t) async {
        t.view.physicalSize = Size(width, 740);
        t.view.devicePixelRatio = 1;
        addTearDown(t.view.reset);
        final w = await load();
        final current = w.current!;
        final before = opened.toList();
        final threads = w.threads.toList();
        await show(
          t,
          w,
          reduced: true,
          scale: 2,
          chinese: zh,
          open: (_) => fail('unexpected navigation'),
        );
        await t.pumpAndSettle();
        final board = find.byKey(const ValueKey('team-board'));
        final office = find.byKey(const ValueKey('team-office'));
        final refresh = find.byKey(const ValueKey('team-refresh'));
        expect(standby(TeamRole.pm), findsOneWidget);
        expect(refresh, findsNothing);
        for (final tab in [board, office]) {
          expect(t.getSize(tab).height, greaterThanOrEqualTo(44));
          expect(tab.hitTestable(), findsOneWidget);
        }
        Focus.of(t.element(find.text(zh ? '进度看板' : 'Progress'))).requestFocus();
        await t.pump();
        await t.sendKeyEvent(LogicalKeyboardKey.enter);
        await t.pumpAndSettle();
        final empty = find.text(zh ? '暂无可核实的工单' : 'No verified work orders');
        expect(empty, findsOneWidget);
        expect(standby(TeamRole.pm), findsNothing);
        expect(find.byKey(const ValueKey('open-M01')), findsNothing);
        expect(find.byType(CircularProgressIndicator), findsNothing);
        await tap(t, refresh);
        expect(empty, findsOneWidget);
        await tap(t, office);
        expect(standby(TeamRole.pm), findsOneWidget);
        expect(w.current, same(current));
        expect(w.threads, orderedEquals(threads));
        expect(opened, orderedEquals(before));
        expect(t.takeException(), isNull);
        await t.pumpWidget(const SizedBox());
        w.dispose();
      },
    );
  }

  testWidgets(
    'board explains missing permission and offers no history action',
    (t) async {
      final previous = SessionToolsSetting.current;
      addTearDown(() => SessionToolsSetting.current = previous);
      SessionToolsSetting.current = () => false;
      final w = await load();
      final before = opened.toList();
      await show(t, w);
      await tap(t, find.byKey(const ValueKey('team-board')));
      expect(
        find.textContaining('Enable session tools in Settings'),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('team-refresh')), findsNothing);
      expect(find.byKey(const ValueKey('open-M01')), findsNothing);
      expect(opened, orderedEquals(before));
      await t.pumpWidget(const SizedBox());
      w.dispose();
    },
  );

  for (final size in [const Size(1350, 580), const Size(1024, 800)]) {
    testWidgets('desktop fits the four desks below the commons at $size', (
      t,
    ) async {
      t.view.physicalSize = size;
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final w = await load();
      final pm = w.current!;
      w.assignTeamRole(pm, TeamRole.pm);
      await show(t, w);
      final viewport = t.getRect(find.byType(SingleChildScrollView));
      final seats = [
        t.getRect(desk(pm)),
        for (final role in TeamRole.values.skip(1)) t.getRect(standby(role)),
      ];
      for (final (i, role) in TeamRole.values.indexed) {
        final sign = t.getRect(find.byKey(ValueKey('zone-${role.name}')));
        expect(sign.bottom, lessThan(seats[i].top));
        expect(t.getSize(sprite(role)).height, greaterThan(55));
        expect(viewport.contains(seats[i].bottomRight), isTrue);
      }
      final [manager, analyst, developer, qa] = seats;
      expect(manager.top, analyst.top);
      expect(developer.top, qa.top);
      expect(manager.right, lessThan(analyst.left));
      expect(analyst.left - manager.right, lessThan(viewport.width / 4));
      if (size.width == 1350) {
        expect(manager.top, developer.top);
        expect(analyst.right, lessThan(developer.left));
        expect(developer.right, lessThan(qa.left));
        expect(manager.width, greaterThan(145));
      } else {
        expect(manager.left, developer.left);
        expect(analyst.left, qa.left);
        expect(manager.bottom, lessThan(developer.top));
      }
      final scene = t.widget<OfficeScene<AgentThread>>(
        find.byType(OfficeScene<AgentThread>),
      );
      final rooms = scene.layout.commonAreas;
      expect(scene.layout.size, viewport.size);
      expect(rooms.values.map((r) => r.top).toSet(), hasLength(1));
      expect(rooms.values.first.top, lessThan(viewport.height / 5));
      expect(
        rooms.values.first.bottom,
        lessThan(scene.layout.signs[TeamRole.pm]!.top),
      );
      expect(
        rooms[TeamCommonArea.pantry]!.center.dx,
        closeTo(viewport.width / 2, 1),
      );
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
      w.dispose();
    });
  }

  testWidgets(
    'each empty role has one read-only pixel desk, replaced by real seats per project',
    (t) async {
      t.view.physicalSize = const Size(1280, 880);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final w = await load();
      final a = w.threads.singleWhere((t) => t.id == 'a');
      final b = w.threads.singleWhere((t) => t.id == 'b');
      final c = w.threads.singleWhere((t) => t.id == 'c');
      final current = w.create(project: a.project);
      AgentThread? tapped;
      final threadsBefore = w.threads.toList();
      final openedBefore = opened.toList();
      await show(t, w, open: (thread) => tapped = thread);
      final frames = <Rect>[];
      for (final role in TeamRole.values) {
        final seat = standby(role);
        expect(find.text(role.zone(l)), findsOneWidget);
        expect(
          find.descendant(of: seat, matching: find.text(role.short(l))),
          findsOneWidget,
        );
        expect(
          find.descendant(of: seat, matching: find.text(l.teamUnassigned)),
          findsOneWidget,
        );
        expect(
          find.descendant(of: seat, matching: sprite(role)),
          findsOneWidget,
        );
        final image = t.getRect(sprite(role));
        expect(image.isEmpty, isFalse);
        expect(t.getRect(seat).contains(image.center), isTrue);
        expect(frames.any(t.getRect(seat).overlaps), isFalse);
        frames.add(t.getRect(seat));
        await tap(t, seat);
      }
      expect(tapped, isNull);
      expect(w.threads, orderedEquals(threadsBefore));
      expect(opened, orderedEquals(openedBefore));
      expect(find.text(l.teamIdle), findsNothing);
      expect(find.text(l.sidebarRunning), findsNothing);
      expect(find.textContaining(l.teamCount(0)), findsNothing);
      expect(find.byType(ListTile), findsNothing);
      expect(find.byType(OutlinedButton), findsNothing);
      expect(find.byKey(const ValueKey('zone-unassigned')), findsNothing);
      expect(desk(a), findsNothing);
      expect(desk(current), findsNothing);
      expect(desk(c), findsNothing);
      final baSeat = t.getRect(standby(TeamRole.ba));
      w.assignTeamRole(a, TeamRole.ba);
      await t.pump();
      expect(standby(TeamRole.ba), findsNothing);
      expect(t.getRect(desk(a)), baSeat);
      expect(sprite(TeamRole.ba), findsOneWidget);
      expect(find.text(l.teamIdle), findsOneWidget);
      expect(find.text(l.teamUnassigned), findsNWidgets(3));
      w.assignTeamRole(b, TeamRole.ba);
      await t.pump();
      expect(find.text('${l.teamZoneBA} · ${l.teamCount(2)}'), findsOneWidget);
      expect(sprite(TeamRole.ba), findsNWidgets(2));
      expect(t.getRect(desk(a)).overlaps(t.getRect(desk(b))), isFalse);
      await tap(t, desk(b));
      expect(tapped, same(b));
      w.assignTeamRole(a, TeamRole.pm);
      w.assignTeamRole(b, null);
      expect(w.teamRole(a), TeamRole.pm);
      expect(w.teamRole(b), isNull);
      w.rename(a, 'Renamed');
      w.renameProject(a.project, 'New label');
      await t.pump();
      expect(find.text('New label'), findsOneWidget);
      expect(standby(TeamRole.ba), findsOneWidget);
      expect(standby(TeamRole.pm), findsNothing);
      expect(
        find.descendant(of: desk(a), matching: find.text('PM 1')),
        findsOneWidget,
      );
      expect(find.text('Renamed'), findsNothing);
      expect(desk(b), findsNothing);
      await tap(t, find.byTooltip(l.teamFloors));
      await tap(t, find.text(c.project.root));
      expect(w.current, same(current));
      expect(find.text(l.teamUnassigned), findsNWidgets(4));
      tapped = null;
      await tap(t, standby(TeamRole.pm));
      expect(tapped, isNull);
      expect(desk(a), findsNothing);
      expect(desk(c), findsNothing);
      expect(opened.where((k) => k.sessionId != null), isEmpty);
      expect(w.teamRole(c), isNull);
      expect(find.byKey(const ValueKey('zone-qa')), findsOneWidget);
      w.teamDispatch.setEnabled(a.project, false);
      w.teamDispatch.setEnabled(c.project, true);
      expect(current.session.draft.content, isNull);
      await t.pumpWidget(const SizedBox());
      w.dispose();
      catalog.ids['/one/app'] = ['b', 'a'];
      final restored = await load();
      expect(restored.teamDispatch.enabled(a.project), isFalse);
      expect(restored.teamDispatch.enabled(c.project), isTrue);
      expect(
        restored.teamRole(restored.threads.singleWhere((t) => t.id == 'a')),
        TeamRole.pm,
      );
      expect(
        restored.teamRole(restored.threads.singleWhere((t) => t.id == 'b')),
        isNull,
      );
      restored.dispose();
    },
  );

  testWidgets(
    'already running chats follow the floor, excluding children and history',
    (t) async {
      final w = await load();
      final a = w.threads.singleWhere((thread) => thread.id == 'a');
      final b = w.threads.singleWhere((thread) => thread.id == 'b');
      final c = w.threads.singleWhere((thread) => thread.id == 'c');
      final child = w.create(project: a.project);
      w.attachChild(child, a);
      w.select(a);
      _Kernel start(AgentThread thread) {
        thread.session;
        final k = opened.singleWhere((k) => k.sessionId == thread.id);
        k.emit(TurnStarted(k.nextSeq, 'work'));
        return k;
      }

      final first = start(a);
      start(child);
      start(c);
      final before = opened.toList();
      await show(t, w, reduced: true, scale: 1.5);
      expect(desk(a), findsOneWidget);
      expect(desk(b), findsNothing);
      expect(desk(c), findsNothing);
      expect(desk(child), findsNothing);
      expect(find.text(l.quotaBarThisChat), findsOneWidget);
      expect(find.text(l.sidebarRunning), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      w.select(child);
      await t.pump();
      expect(desk(a), findsOneWidget);
      expect(desk(child), findsNothing);
      expect(find.text(l.quotaBarThisChat), findsNothing);
      expect(find.text('${l.chatConversation} 1'), findsOneWidget);
      w.select(c);
      await t.pump();
      expect(desk(a), findsNothing);
      expect(desk(c), findsOneWidget);
      first.emit(
        InteractionRequested(
          first.nextSeq,
          const QuestionRequest(id: 'q', title: 'Review', questions: []),
        ),
      );
      await t.pump();
      expect(find.text(l.sidebarNeedsInput), findsNothing);
      await tap(t, find.byTooltip(l.teamFloors));
      await tap(t, find.text(a.project.root));
      expect(desk(c), findsNothing);
      expect(desk(a), findsOneWidget);
      expect(find.text(l.sidebarNeedsInput), findsOneWidget);
      first.emit(InteractionResolved(first.nextSeq, 'q'));
      await t.pump();
      expect(find.text(l.sidebarRunning), findsOneWidget);
      first.emit(TurnEnded(first.nextSeq, 'work'));
      await t.pump();
      expect(desk(a), findsNothing);
      first.emit(
        TasksReported(first.nextSeq, [
          KernelTask(
            id: 'job',
            description: 'background',
            kind: KernelTaskKind.command,
            status: CommandStatus.running,
            startedAt: DateTime.now(),
          ),
        ]),
      );
      await t.pump();
      expect(desk(a), findsOneWidget);
      expect(find.text(l.sidebarRunning), findsOneWidget);
      first.emit(TasksReported(first.nextSeq, const []));
      await t.pump();
      expect(desk(a), findsNothing);
      expect(b.isOpen, isFalse);
      expect(opened, orderedEquals(before));
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
      w.dispose();
    },
  );

  testWidgets(
    'real kernel events refresh desks and reduced motion keeps labels on narrow screens',
    (t) async {
      t.view.physicalSize = const Size(375, 780);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final w = await load();
      final agent = w.threads.firstWhere(
        (e) => e.id != null && e.project == w.current!.project,
      );
      w.assignTeamRole(agent, TeamRole.qa);
      agent.session;
      final kernel = opened.last;
      await show(t, w);
      final pm = t.getRect(standby(TeamRole.pm));
      final ba = t.getRect(standby(TeamRole.ba));
      expect(pm.center.dx, ba.center.dx);
      expect(pm.bottom, lessThan(ba.top));
      expect(t.getRect(desk(agent)).bottom, greaterThan(780));
      void status(String text) => expect(
        find.descendant(of: desk(agent), matching: find.text(text)),
        findsOneWidget,
      );
      status(l.teamIdle);
      kernel.emit(TurnStarted(kernel.nextSeq, 'work'));
      await t.pump();
      status(l.sidebarRunning);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      await show(t, w, reduced: true, scale: 1.8);
      status(l.sidebarRunning);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      kernel.emit(
        InteractionRequested(
          kernel.nextSeq,
          const QuestionRequest(id: 'q', title: 'Review', questions: []),
        ),
      );
      await t.pump();
      status(l.sidebarNeedsInput);
      kernel.emit(InteractionResolved(kernel.nextSeq, 'q'));
      kernel.emit(TurnEnded(kernel.nextSeq, 'work'));
      await t.pump();
      status(l.sidebarUnread);
      kernel.emit(
        TasksReported(kernel.nextSeq, [
          KernelTask(
            id: 'task',
            description: 'background',
            kind: KernelTaskKind.command,
            status: CommandStatus.running,
            startedAt: DateTime.now(),
          ),
        ]),
      );
      await t.pump();
      status(l.sidebarRunning);
      await t.ensureVisible(desk(agent));
      await t.pumpAndSettle();
      expect(desk(agent).hitTestable(), findsOneWidget);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
      w.dispose();
    },
  );

  testWidgets(
    'a protected draft carries the role across restarts and its first real id, never into another project',
    (t) async {
      var w = await load();
      final path = w.current!.project.path;
      await show(t, w);
      w.assignTeamRole(w.current!, TeamRole.implementation);
      w.current!.session.draft.save(
        'private',
        const TextSelection.collapsed(offset: 0),
        [],
      );
      expect(w.teamRole(w.current!), TeamRole.implementation);
      await t.pumpWidget(const SizedBox());
      w.dispose();
      w = await load();
      final agent = w.current!;
      expect(agent.project.path, path);
      expect(w.teamRole(agent), TeamRole.implementation);
      await show(t, w);
      expect(find.byType(OutlinedButton), findsNothing);
      expect(agent.session.draft.content, 'private');
      expect(w.teamRole(agent), TeamRole.implementation);
      agent.session.draft.save(
        '',
        const TextSelection.collapsed(offset: 0),
        [],
      );
      await t.pump();
      expect(agent.session.draft.content, '');
      expect(w.teamRole(agent), TeamRole.implementation);
      await t.pumpWidget(const SizedBox());
      final kernel = opened.last;
      kernel.sessionId = 'real';
      kernel.emitInfoChanged();
      w.dispose();
      catalog.ids[path]!.add('real');
      w = await load();
      expect(
        w.teamRole(w.threads.singleWhere((t) => t.id == 'real')),
        TeamRole.implementation,
      );
      expect(w.teamRole(w.create(project: w.current!.project)), isNull);
      w.dispose();
      catalog.ids[path]!.remove('real');
      catalog.ids.entries.firstWhere((e) => e.key != path).value.add('real');
      w = await load();
      expect(w.teamRole(w.threads.singleWhere((t) => t.id == 'real')), isNull);
      w.dispose();
    },
  );
}
