import 'dart:async';

import 'hud_process_stub.dart'
    if (dart.library.io) 'hud_process_io.dart'
    as platform;

/// One private local process for the lifetime of a native HUD thread.
abstract interface class HudProcess {
  static Future<HudProcess> start() => platform.start();
  static Future<HudProcess> http() => platform.start(http: true);
  Stream<Map<String, dynamic>> get events;
  void write(Map<String, Object?> command);
  void close();
}
