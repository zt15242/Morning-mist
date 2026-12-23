import 'dart:io';

import 'package:path/path.dart' as p;

import 'openskydive_browsers.dart';

Map<String, Object?>? bundledCuaDriver() {
  final executableDir = p.dirname(Platform.resolvedExecutable);
  final command = switch (Platform.operatingSystem) {
    'macos' => p.normalize(
      p.join(
        executableDir,
        '..',
        'Helpers',
        'CuaDriver.app',
        'Contents',
        'MacOS',
        'cua-driver',
      ),
    ),
    'windows' => p.join(executableDir, 'cua-driver', 'cua-driver.exe'),
    _ => null,
  };
  if (command == null || !File(command).existsSync()) return null;
  return {
    'type': 'stdio',
    'command': command,
    'args': ['mcp', if (Platform.isMacOS) '--direct'],
  };
}

Map<String, Object?>? bundledOpenSkydive() => openSkydiveConfig(
  executableDir: p.dirname(Platform.resolvedExecutable),
  os: Platform.operatingSystem,
  version: Platform.operatingSystemVersion,
);

Map<String, Object?>? openSkydiveConfig({
  required String executableDir,
  required String os,
  required String version,
}) {
  final mac = os == 'macos';
  if (!mac && os != 'windows') return null;
  if (mac) {
    final major = RegExp(r'Version (\d+)').firstMatch(version)?[1];
    if (major != null && int.parse(major) < 14) return null;
  }
  final contents = p.dirname(executableDir);
  final root = mac
      ? p.join(contents, 'Resources', 'openskydive')
      : p.join(executableDir, 'openskydive');
  final node = mac
      ? p.join(contents, 'Helpers', 'openskydive-node')
      : p.join(root, 'node.exe');
  final helper = mac
      ? p.join(
          contents,
          'Helpers',
          'OpenSkydiveNative.app',
          'Contents',
          'MacOS',
          'OSDNative',
        )
      : p.join(root, 'openskydive-native.exe');
  final script = p.join(root, 'morning-mist.mjs');
  if (![node, helper, script].every((path) => File(path).existsSync())) {
    return null;
  }
  return {
    'type': 'stdio',
    'command': node,
    'args': [
      '--no-addons',
      script,
      '--browser-config',
      OpenSkydiveBrowsers.file.path,
    ],
  };
}
