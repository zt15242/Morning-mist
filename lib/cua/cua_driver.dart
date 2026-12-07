import 'cua_driver_stub.dart' if (dart.library.io) 'cua_driver_io.dart';

abstract final class CuaDriver {
  static const settingKey = 'chat.computerUse';
  static const serverName = 'morning-mist-cua';

  static bool Function() enabled = () => false;

  static Map<String, Object?> get servers {
    if (!enabled()) return const {};
    final config = bundledCuaDriver();
    return config == null ? const {} : {serverName: config};
  }

  static bool get available => bundledCuaDriver() != null;
}
