import 'dart:io';

// Both crash probes run under the same package root. Parallel `dart run`
// processes otherwise copy and sign the same native assets concurrently.
Future<ProcessResult> runCrashProbe(List<String> args) async {
  final lock = File('.dart_tool/team_crash_probe.lock')
      .openSync(mode: FileMode.append);
  try {
    await lock.lock(FileLock.blockingExclusive);
    return await Process.run('dart', ['run', ...args]);
  } finally {
    await lock.close();
  }
}
