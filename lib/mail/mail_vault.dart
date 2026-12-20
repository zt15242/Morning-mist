import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../models/secret_store.dart';
import '../models/secret_store_io.dart';
import '../platform/data_dir.dart';
import 'mail_models.dart';

/// Never use SecretStore.instance here: its last resort is a plaintext file.
/// Only opaque, mail-specific identifiers may reach a process argument or path.
class MailVault {
  MailVault({SecretStore? store}) : _override = store;

  final SecretStore? _override;
  late final SecretStore _store = _override ?? _systemStore();

  static SecretStore _systemStore() {
    if (Platform.isMacOS) return KeychainSecretStore(); // stdin, not argv
    if (Platform.isWindows) {
      return DpapiSecretStore(p.join(DataDirectory.current.path, 'secrets'));
    }
    if (Platform.isLinux) return _LinuxKeyring();
    throw const MailException(MailFailure.storage);
  }

  Future<T> _withKey<T>(String id, Future<T> Function(String) action) async {
    try {
      if (id.isEmpty) throw const MailException(MailFailure.storage);
      return await action('mail-${sha256.convert(utf8.encode(id))}');
    } catch (_) {
      // In particular, never forward security/secret-tool stderr to the UI.
      throw const MailException(MailFailure.storage);
    }
  }

  Future<String?> read(String id) => _withKey(id, (key) => _store.read(key));

  Future<void> write(String id, String value) => _withKey(id, (key) async {
    if (value.isEmpty) throw const MailException(MailFailure.storage);
    await _store.write(key, value);
    // An interactive command can succeed while a long item is truncated.
    if (await _store.read(key) != value) {
      throw const MailException(MailFailure.storage);
    }
  });

  Future<void> delete(String id) => _withKey(id, (key) async {
    await _store.delete(key);
    if (await _store.read(key) != null) {
      throw const MailException(MailFailure.storage);
    }
  });
}

/// Unlike the general SecretServiceStore, distinguish an absent tool from an
/// absent key, check clear errors and never resolve the helper from a project.
class _LinuxKeyring implements SecretStore {
  Future<String?> _run(String command, String id, [String? input]) async {
    final process = await Process.start('/usr/bin/secret-tool', [
      command,
      if (command == 'store') '--label=BaoCode Mail',
      'service',
      'baocode',
      'account',
      id,
    ]);
    final output = process.stdout.transform(utf8.decoder).join();
    final errors = process.stderr.fold<bool>(
      true,
      (quiet, chunk) => quiet && chunk.isEmpty,
    );
    final timer = Timer(
      const Duration(seconds: 30),
      () => process.kill(ProcessSignal.sigkill),
    );
    try {
      if (input != null) process.stdin.add(utf8.encode(input));
      await process.stdin.close();
      final result = await process.exitCode;
      final value = await output;
      final quiet = await errors;
      if (result == 1 && command != 'store' && quiet && value.isEmpty) {
        return null;
      }
      if (result != 0) throw const MailException(MailFailure.storage);
      return value.isEmpty ? null : value;
    } finally {
      timer.cancel();
    }
  }

  @override
  Future<String?> read(String id) => _run('lookup', id);

  @override
  Future<void> write(String id, String value) async {
    await _run('store', id, value);
  }

  @override
  Future<void> delete(String id) async {
    await _run('clear', id);
  }
}
