import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../platform/data_dir.dart';

/// Private to Morning Mist. Never reuse a standalone OpenSkydive grant.
abstract final class OpenSkydiveBrowsers {
  // The ids in OpenSkydive's src/executor/browsers.js.
  static const names = {
    'chrome': 'Google Chrome',
    'edge': 'Microsoft Edge',
    'firefox': 'Firefox',
    'safari': 'Safari',
    'arc': 'Arc',
    'brave': 'Brave Browser',
    'opera': 'Opera',
    'vivaldi': 'Vivaldi',
    'chromium': 'Chromium',
    'zen': 'Zen Browser',
  };

  static File get file =>
      File(p.join(DataDirectory.current.stateDir, 'openskydive-browsers.json'));

  static Set<String> read(File config) {
    try {
      final data = jsonDecode(config.readAsStringSync());
      if (data case {
        'mcpBrowserControl': true,
        'browserControlOff': List off,
      }) {
        return names.keys.toSet()..removeAll(off);
      }
    } on FileSystemException {
      // No choice yet.
    } on FormatException {
      // An unreadable grant cannot authorize input.
    }
    return {};
  }

  static Future<void> write(File config, Set<String> allowed) async {
    final enabled = names.keys.toSet().intersection(allowed);
    await config.parent.create(recursive: true);
    await writeFileAtomically(
      config,
      jsonEncode({
        'mcpBrowserControl': enabled.isNotEmpty,
        'browserControlOff': names.keys
            .where((id) => !enabled.contains(id))
            .toList(),
      }),
    );
  }
}
