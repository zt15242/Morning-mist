import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'cua_driver_io.dart';
import 'hud_process.dart';

Future<HudProcess> start({bool http = false}) async {
  final config = bundledOpenSkydive();
  if (config == null) throw StateError('OpenSkydive unavailable');
  final child = await Process.start(
    config['command'] as String,
    [...(config['args'] as List<String>), http ? '--http' : '--hud'],
    environment: {
      for (final entry in Platform.environment.entries)
        if (const {
          'HOME',
          'USERPROFILE',
          'PATH',
          'SYSTEMROOT',
          'TEMP',
          'TMP',
          'TMPDIR',
          'APPDATA',
          'LOCALAPPDATA',
          'PROGRAMDATA',
          'LANG',
          'PROGRAMFILES',
          'WINDIR',
          'USER',
          'USERNAME',
        }.contains(entry.key.toUpperCase()))
          entry.key: entry.value,
    },
    includeParentEnvironment: false,
  );
  return _Child(child);
}

class _Child implements HudProcess {
  _Child(this.process) {
    // Never forward native diagnostics or model payloads to application logs.
    unawaited(process.stderr.drain<void>());
    unawaited(process.stdin.done.catchError((Object _) {}));
  }
  final Process process;
  @override
  Stream<Map<String, dynamic>> get events => process.stdout
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .map((line) => jsonDecode(line) as Map<String, dynamic>);
  @override
  void write(Map<String, Object?> command) =>
      process.stdin.add(utf8.encode('${jsonEncode(command)}\n'));
  @override
  void close() {
    unawaited(process.stdin.close().catchError((Object _) {}));
    final fallback = Timer(const Duration(seconds: 3), () => process.kill());
    unawaited(process.exitCode.then((_) => fallback.cancel()));
  }
}
