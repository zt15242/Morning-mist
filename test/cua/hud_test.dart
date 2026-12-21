import 'package:baocode/cua/cua_driver.dart';
import 'package:baocode/cua/hud_controller.dart';
import 'package:baocode/cua/hud_view.dart';
import 'package:baocode/kernel/mock/mock_kernels.dart';
import 'package:baocode/l10n/l10n.dart';
import 'package:baocode/settings/user_settings.dart';
import 'package:baocode/stash/stash_host.dart';
import 'package:baocode/window/app_windows.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../window/fake_window_host.dart';

class _Windows extends FakeWindowHost {
  _Windows(super.implicit);

  @override
  Future<int?> createHud() async {
    views[95] = FakeView(implicit, viewId: 95);
    log.add('createHud');
    return 95;
  }

  @override
  Future<void> showHud() async => log.add('showHud');
  @override
  Future<void> hideHud() async => log.add('hideHud');
  final drops = <Offset>[];
  int lastZoom = 100;
  bool nearBottom = false;
  @override
  Future<bool> layoutHud(
    bool expanded, {
    int zoom = 100,
    Offset? grab,
    bool save = false,
  }) async {
    lastZoom = zoom;
    log.add('expanded $expanded');
    if (save) drops.add(grab!);
    return expanded && nearBottom;
  }

  @override
  Future<void> setHudTransparency(int percent) async =>
      log.add('transparency $percent');
}

class _Settings extends UserSettings {
  _Settings() : super('unused');
  @override
  final values = <String, Object?>{
    CuaDriver.settingKey: true,
    CuaDriver.engineKey: 'openskydive',
    HudController.shortcutKey: 'alt+shift+k',
  };
  @override
  Future<void> update(String key, Object? value) async {
    values[key] = value;
    notifyListeners();
  }
}

void main() {
  late _Windows platform;
  late AppWindows windows;
  late HudController hud;
  late _Settings settings;
  late Workspace workspace;
  late List<String> shortcuts;
  const channel = MethodChannel('test/openskydive');
  final l = englishLocalizations;

  Future<void> setup(WidgetTester tester, {String project = '/test'}) async {
    shortcuts = [];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      if (call.method == 'setHudHotkey') {
        shortcuts.add(call.arguments as String);
      }
      return call.arguments != 'alt+f4';
    });
    final originalSettings = CuaDriver.settings;
    final originalDiscover = CuaDriver.discover;
    settings = _Settings();
    CuaDriver.settings = () => settings.values;
    CuaDriver.discover = () => {
      for (final e in ComputerUseEngine.values) e: {'command': e.name},
    };
    workspace = Workspace(
      projects: [Project.at(project)],
      kernels: MockKernels.all,
    );
    workspace.create(project: workspace.projects.first);
    platform = _Windows(tester.view);
    windows = AppWindows(
      host: platform,
      workspace: workspace,
      l10n: () => l,
      nextFrame: () async {},
    );
    await windows.start();
    hud = HudController(windows, settings, host: StashHost(channel: channel));
    addTearDown(() {
      hud.dispose();
      windows.dispose();
      workspace.dispose();
      settings.dispose();
      CuaDriver.settings = originalSettings;
      CuaDriver.discover = originalDiscover;
    });
    await tester.pump();
  }

  testWidgets(
    'global key toggles a single panel and releases on engine change',
    (tester) async {
      await setup(tester);
      expect(shortcuts, ['alt+shift+k']);
      hud.host.onHudPressed!();
      await tester.pump();
      expect(hud.visible, isTrue);
      expect(windows.stash, isNull);
      expect(windows.hud?.shown, isTrue);
      windows.windowCloseRequested(95);
      await tester.pump();
      expect(hud.visible, isFalse);
      await hud.show();
      expect(platform.log.where((m) => m == 'createHud'), hasLength(1));
      await settings.update(HudController.shortcutKey, 'alt+f4');
      await tester.pump();
      expect(hud.taken, isFalse);
      await settings.update(CuaDriver.engineKey, 'cua');
      await tester.pump();
      expect(hud.visible, isFalse);
      expect(shortcuts.last, '');
      expect(hud.send('no', l), isFalse);
    },
  );

  testWidgets('zoom keeps the drag anchor in screen units', (tester) async {
    await setup(tester);
    await hud.show();
    hud.setZoom(200);
    await tester.pump();
    expect(platform.lastZoom, 160);
    hud.setZoom(40);
    await tester.pump();
    expect(platform.lastZoom, 70);
    await tester.pumpWidget(
      MaterialApp(
        home: Center(
          child: SizedBox(
            width: 392,
            height: 53,
            child: HudView(controller: hud, viewId: 95),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.drag(
      find.byIcon(Icons.drag_indicator_rounded),
      const Offset(52, 10),
    );
    expect(platform.drops.single.dx, closeTo(17.5, 0.1));
    expect(platform.drops.single.dy, closeTo(26.5, 0.1));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'button hints stay inside the real HUD overlay at every zoom',
    (tester) async {
      await setup(tester);
      await hud.show();
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      for (final size in const [Size(560, 76), Size(392, 53), Size(896, 122)]) {
        tester.view.physicalSize = size;
        await tester.pumpWidget(
          MaterialApp(home: HudView(controller: hud, viewId: 95)),
        );
        await tester.pump();
        for (final icon in [
          Icons.tune_rounded,
          Icons.opacity_rounded,
          Icons.mic_none_rounded,
          Icons.arrow_upward_rounded,
          Icons.close_rounded,
        ]) {
          final button = find.byIcon(icon);
          final target = tester.getCenter(button);
          final hint = tester
              .widget<Tooltip>(
                find.ancestor(of: button, matching: find.byType(Tooltip)),
              )
              .message!;
          await mouse.moveTo(target);
          await tester.pump(const Duration(seconds: 1));
          await tester.pumpAndSettle();
          final rect = tester.getRect(find.text(hint, findRichText: true));
          expect(rect.top, greaterThanOrEqualTo(2), reason: hint);
          expect(rect.bottom, lessThanOrEqualTo(size.height - 2), reason: hint);
          expect(rect.left, greaterThanOrEqualTo(10), reason: hint);
          expect(rect.right, lessThanOrEqualTo(size.width - 10), reason: hint);
          expect(rect.contains(target), isFalse, reason: hint);
          await mouse.moveTo(Offset.zero);
          await tester.pumpAndSettle();
        }
      }
      await tester.pumpWidget(const SizedBox());
    },
    variant: TargetPlatformVariant({
      TargetPlatform.macOS,
      TargetPlatform.windows,
    }),
  );

  testWidgets('command bar cannot send to a remote project', (tester) async {
    await setup(tester, project: 'ssh://host/home/code');
    await hud.show();
    expect(hud.send('click', l), isFalse);
    expect(hud.status(l), l.hudLocal);
    expect(hud.session, isNull);
  });

  testWidgets(
    'grip and title remember arbitrary grab offsets without moving on text selection',
    (tester) async {
      await setup(tester);
      await hud.show();
      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: SizedBox(
              width: 560,
              height: 76,
              child: HudView(controller: hud, viewId: 95),
            ),
          ),
        ),
      );
      await tester.pump();
      const delta = Offset(40, 12);
      await tester.drag(find.byIcon(Icons.drag_indicator_rounded), delta);
      await tester.drag(find.textContaining('OpenSkydive'), delta);
      expect(platform.drops, hasLength(2));
      expect(platform.drops.first, const Offset(25, 38));
      expect(platform.drops.last.dx, greaterThan(50));
      final field = find.byType(TextField);
      await tester.enterText(field, 'Keep this draft');
      await tester.drag(field, delta);
      await tester.drag(find.byIcon(Icons.mic_none_rounded), delta);
      expect(platform.drops, hasLength(2));
      await tester.tap(find.byIcon(Icons.opacity_rounded));
      await tester.pump();
      await tester.tap(find.byType(Slider));
      await tester.pumpAndSettle();
      expect(settings[HudController.transparencyKey], 40);
      expect(platform.log, contains('transparency 40'));
      await tester.tap(find.byIcon(Icons.check_rounded));
      await tester.pumpAndSettle();
      expect(find.text('Keep this draft'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.macOS,
      TargetPlatform.windows,
    }),
  );

  testWidgets('transparency is bounded and applied before showing the HUD', (
    tester,
  ) async {
    await setup(tester);
    await settings.update(HudController.transparencyKey, 100);
    await hud.show();
    expect(platform.log, containsAllInOrder(['transparency 80', 'showHud']));
    await settings.update(HudController.transparencyKey, -5);
    expect(platform.log, contains('transparency 0'));
    hud.hide();
    await settings.update(HudController.transparencyKey, 35);
    await hud.show();
    expect(
      platform.log,
      containsAllInOrder(['hideHud', 'transparency 35', 'showHud']),
    );
  });

  testWidgets(
    'results can open upward while the input stays at its drop point',
    (tester) async {
      await setup(tester, project: 'ssh://host/home/code');
      platform.nearBottom = true;
      await hud.show();
      await tester.pump();
      expect(hud.resultAbove, isTrue);
      platform.nearBottom = false;
      await hud.layout(grab: const Offset(16, 13), save: true);
      expect(hud.resultAbove, isFalse);
      expect(platform.drops.single, const Offset(16, 13));
    },
  );

  testWidgets(
    'dictation stays editable and Esc hides without losing the draft',
    (tester) async {
      await setup(tester);
      await hud.show();
      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: SizedBox(
              width: 560,
              height: 76,
              child: HudView(controller: hud, viewId: 95),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.tap(find.byIcon(Icons.mic_none_rounded));
      await tester.pump();
      hud.host.onHudSpeech!('calculator', 'done');
      await tester.pump();
      expect(find.text('calculator'), findsOneWidget);
      expect(hud.session, isNull);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(hud.visible, isFalse);
      await hud.show();
      await tester.pump();
      expect(find.text('calculator'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets(
    'HUD turns stay in one separate chat across hide, stop and follow-up',
    (tester) async {
      await setup(tester);
      final original = workspace.current;
      await hud.show();
      expect(hud.send('   ', l), isFalse);
      expect(hud.send('calculate', l), isTrue);
      await tester.pump();
      final chat = hud.session!;
      expect(workspace.current, same(original));
      expect(chat, isNot(same(original!.session)));
      expect(hud.busy, isTrue);
      expect(hud.send('duplicate', l), isFalse);
      hud.hide();
      expect(hud.busy, isTrue);
      await hud.show();
      expect(hud.session, same(chat));
      hud.host.onHudStop!();
      await tester.pump(const Duration(seconds: 1));
      expect(hud.busy, isFalse);
      expect(hud.send('continue', l), isTrue);
      expect(hud.session, same(chat));
      await tester.pump();
      hud.stop();
      await tester.pump(const Duration(seconds: 2));
      hud.newTask();
      expect(hud.session, isNull);
      expect(
        platform.log,
        containsAllInOrder(['expanded true', 'expanded false']),
      );
      await tester.pump(const Duration(seconds: 30));
    },
  );
}
