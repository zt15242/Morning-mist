import 'cua_driver_stub.dart' if (dart.library.io) 'cua_driver_io.dart';

enum ComputerUseEngine {
  openskydive('OpenSkydive', 'morning-mist-openskydive'),
  cua('CUA', 'morning-mist-cua');

  const ComputerUseEngine(this.label, this.server);
  final String label;
  final String server;
}

abstract final class CuaDriver {
  static const settingKey = 'chat.computerUse';
  static const engineKey = 'chat.computerUseEngine';
  static const existingProfileKey = 'chat.cuaExistingProfile';

  static Map<String, Object?> Function() settings = () => const {};
  static Map<ComputerUseEngine, Map<String, Object?>> Function() discover =
      () => {
        ComputerUseEngine.openskydive: ?bundledOpenSkydive(),
        ComputerUseEngine.cua: ?bundledCuaDriver(),
      };

  // Preserve the driver for existing opt-ins. Never silently switch an
  // enabled session to another engine when its executable is absent.
  static ComputerUseEngine? selected(
    Map<String, Object?> values,
    Iterable<ComputerUseEngine> available,
  ) {
    final saved = values[engineKey];
    if (saved != null) {
      return available.where((e) => e.name == saved).firstOrNull;
    }
    if (values[settingKey] == true) {
      return available.contains(ComputerUseEngine.cua)
          ? ComputerUseEngine.cua
          : null;
    }
    return available.firstOrNull;
  }

  static Map<String, Object?> get servers {
    final values = settings();
    if (values[settingKey] != true) return const {};
    final available = discover();
    final engine = selected(values, available.keys);
    if (engine == null) return const {};
    final config = available[engine]!;
    if (engine == ComputerUseEngine.cua && values[existingProfileKey] == true) {
      return {
        engine.server: {
          ...config,
          'args': [
            ...?config['args'] as List<String>?,
            '--grant',
            'existing-profile',
          ],
        },
      };
    }
    return {engine.server: config};
  }
}
