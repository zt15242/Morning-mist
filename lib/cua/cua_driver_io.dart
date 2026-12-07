import 'dart:io';

import 'package:path/path.dart' as p;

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
