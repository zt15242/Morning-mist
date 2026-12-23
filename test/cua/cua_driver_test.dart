import 'dart:io';

import 'package:baocode/cua/cua_driver.dart';
import 'package:baocode/cua/cua_driver_io.dart';
import 'package:baocode/cua/openskydive_browsers.dart';
import 'package:baocode/settings/pages/general_page.dart';
import 'package:baocode/settings/user_settings.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

class _Settings extends UserSettings {
  _Settings() : super('unused');

  @override
  final Map<String, Object?> values = {};

  @override
  Future<void> update(String key, Object? value) async {
    if (value == null) {
      values.remove(key);
    } else {
      values[key] = value;
    }
    notifyListeners();
  }
}

void main() {
  testWidgets('General persists the opt-in and selected engine separately', (
    tester,
  ) async {
    final settings = _Settings();
    final originalDiscover = CuaDriver.discover;
    addTearDown(() {
      CuaDriver.discover = originalDiscover;
      settings.dispose();
    });
    CuaDriver.discover = () => {
      for (final e in ComputerUseEngine.values) e: {'command': e.name},
    };
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: GeneralSettingsPage(settings: settings)),
      ),
    );
    await tester.pumpAndSettle();
    Future<void> tap(String label) async {
      await tester.ensureVisible(find.text(label));
      await tester.pumpAndSettle();
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
    }

    expect(settings.values, isEmpty);
    await tap('Computer Use');
    expect(settings[CuaDriver.settingKey], true);
    expect(settings[CuaDriver.engineKey], 'openskydive');
    const profile = 'Allow CUA to use signed-in browsers';
    expect(find.text(profile), findsNothing);
    await tap('CUA');
    expect(settings[CuaDriver.engineKey], 'cua');
    expect(settings[CuaDriver.existingProfileKey], isNull);
    await tap(profile);
    expect(settings[CuaDriver.existingProfileKey], true);
    await tap(profile);
    expect(settings[CuaDriver.existingProfileKey], isNull);
    await tap('Computer Use');
    expect(settings[CuaDriver.settingKey], isNull);
    expect(settings[CuaDriver.engineKey], 'cua');
    await tap('OpenSkydive');
    expect(settings[CuaDriver.engineKey], 'openskydive');
    expect(settings[CuaDriver.settingKey], isNull);
  });

  test('Computer Use is opt-in and never falls back across engines', () {
    final originalSettings = CuaDriver.settings;
    final originalDiscover = CuaDriver.discover;
    addTearDown(() {
      CuaDriver.settings = originalSettings;
      CuaDriver.discover = originalDiscover;
    });
    final settings = <String, Object?>{};
    CuaDriver.settings = () => settings;
    final installed = {
      for (final engine in ComputerUseEngine.values)
        engine: {'command': engine.name},
    };
    CuaDriver.discover = () => installed;
    expect(CuaDriver.servers, isEmpty);
    expect(
      CuaDriver.selected(settings, installed.keys),
      ComputerUseEngine.openskydive,
    );
    settings[CuaDriver.engineKey] = 'openskydive';
    expect(CuaDriver.servers, isEmpty);
    settings[CuaDriver.settingKey] = true;
    expect(CuaDriver.servers.keys, ['morning-mist-openskydive']);
    installed.remove(ComputerUseEngine.openskydive);
    expect(CuaDriver.servers, isEmpty);
    settings[CuaDriver.engineKey] = 'unknown';
    expect(CuaDriver.servers, isEmpty);
    settings.remove(CuaDriver.engineKey);
    expect(CuaDriver.servers.keys, ['morning-mist-cua']);
  });

  for (final mac in [true, false]) {
    final os = mac ? 'macos' : 'windows';
    test('$os grants existing profiles to CUA only on explicit opt-in', () {
      final originalSettings = CuaDriver.settings;
      final originalDiscover = CuaDriver.discover;
      addTearDown(() {
        CuaDriver.settings = originalSettings;
        CuaDriver.discover = originalDiscover;
      });
      final settings = <String, Object?>{
        CuaDriver.settingKey: true,
        CuaDriver.engineKey: 'cua',
      };
      final base = ['mcp', if (mac) '--direct'];
      final installed = {
        ComputerUseEngine.cua: {
          'command': 'cua-driver',
          'args': [...base],
        },
        ComputerUseEngine.openskydive: {
          'command': 'node',
          'args': ['entry'],
        },
      };
      CuaDriver.settings = () => settings;
      CuaDriver.discover = () => installed;
      Object? args() => (CuaDriver.servers.values.single as Map)['args'];
      expect(args(), base);
      settings[CuaDriver.existingProfileKey] = 'true';
      expect(args(), base);
      settings[CuaDriver.existingProfileKey] = true;
      expect(args(), [...base, '--grant', 'existing-profile']);
      expect(args(), [...base, '--grant', 'existing-profile']);
      settings[CuaDriver.engineKey] = 'openskydive';
      expect(args(), ['entry']);
      settings[CuaDriver.engineKey] = 'cua';
      settings.remove(CuaDriver.existingProfileKey);
      expect(args(), base);
    });

    test('$os requires the bundled node, entry point and native helper', () {
      final root = Directory.systemTemp.createTempSync('Morning Mist ');
      addTearDown(() => root.deleteSync(recursive: true));
      final dir = mac ? p.join(root.path, 'Contents', 'MacOS') : root.path;
      final helpers = p.join(root.path, 'Contents', 'Helpers');
      final runtime = mac
          ? p.join(root.path, 'Contents', 'Resources', 'openskydive')
          : p.join(root.path, 'openskydive');
      final node = mac
          ? p.join(helpers, 'openskydive-node')
          : p.join(runtime, 'node.exe');
      final entry = p.join(runtime, 'morning-mist.mjs');
      final helper = mac
          ? p.join(
              helpers,
              'OpenSkydiveNative.app',
              'Contents',
              'MacOS',
              'OSDNative',
            )
          : p.join(runtime, 'openskydive-native.exe');
      Map<String, Object?>? config([
        String version = 'Version 14.1 (Build 23B74)',
      ]) => openSkydiveConfig(executableDir: dir, os: os, version: version);
      for (final file in [node, entry, helper]) {
        expect(config(), isNull);
        File(file).createSync(recursive: true);
      }
      expect(config(), {
        'type': 'stdio',
        'command': node,
        'args': [
          '--no-addons',
          entry,
          '--browser-config',
          OpenSkydiveBrowsers.file.path,
        ],
      });
      if (mac) expect(config('Version 13.6 (Build 22G120)'), isNull);
    });
  }
}
