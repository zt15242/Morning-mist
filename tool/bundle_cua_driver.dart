// Stage the official Cua Driver without running its installer or editing
// any other application's MCP configuration.
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

const _version = '0.84.1';
const _checksums = {
  'darwin-arm64.tar.gz':
      '7e5dafe638814366f8d97bdb59eafbe06a5791503e05972e62941b68f13270a2',
  'darwin-x86_64.tar.gz':
      '5c71fc771ea2ab9b7928ca2807438fc9b4dbb152ab836f5d2a3c6eb5015951f1',
  'windows-arm64.zip':
      '141d96162da4caff4860d029545619b81db9a57f7efcb45784cae5d47ee462f3',
  'windows-x86_64.zip':
      '73c012fa4b560ea4a7da4e506af82f18ed4fe64614b4f92f47a961cd9a749b3c',
};

Future<void> main(List<String> arguments) async {
  if (arguments.length != 2) {
    stderr.writeln(
      'Usage: dart run tool/bundle_cua_driver.dart <bundle> <target>',
    );
    exitCode = 64;
    return;
  }
  final root = File.fromUri(Platform.script).parent.parent;
  await bundleCuaDriver(root, Directory(arguments[0]), arguments[1]);
}

Future<void> bundleCuaDriver(
  Directory root,
  Directory bundle,
  String target,
) async {
  final macos = target.startsWith('darwin-');
  final suffix = macos ? 'tar.gz' : 'zip';
  final expected = _checksums['$target.$suffix'];
  if (expected == null || !bundle.existsSync()) {
    throw ArgumentError('Invalid Cua Driver target or app bundle: $target');
  }
  final name = 'cua-driver-rs-$_version-$target';
  final cache = Directory(p.join(root.path, 'build', 'cua-driver'));
  await cache.create(recursive: true);
  final archive = File(p.join(cache.path, '$name.$suffix'));
  final temporary = await cache.createTemp('stage-');
  try {
    if (!await archive.exists() || await _hash(archive) != expected) {
      final url = Uri.parse(
        'https://github.com/trycua/cua/releases/download/'
        'cua-driver-rs-v$_version/$name.$suffix',
      );
      stdout.writeln('  Downloading $url');
      final downloaded = File(p.join(temporary.path, '$name.$suffix'));
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 30);
      try {
        final response = await (await client.getUrl(url)).close();
        if (response.statusCode != HttpStatus.ok) {
          throw HttpException('HTTP ${response.statusCode}', uri: url);
        }
        await response.pipe(downloaded.openWrite());
      } finally {
        client.close(force: true);
      }
      if (await _hash(downloaded) != expected) {
        throw StateError('Unexpected SHA-256 for $name.$suffix');
      }
      await downloaded.rename(archive.path);
    }

    await _run('tar', ['-xf', archive.path, '-C', temporary.path]);
    final source = p.join(temporary.path, name);
    final notices = macos
        ? p.join(bundle.path, 'Contents', 'Resources', 'cua-driver')
        : p.join(bundle.path, 'cua-driver');
    await Directory(notices).create(recursive: true);
    for (final file in ['LICENSE', 'THIRD_PARTY_NOTICES.md']) {
      await File(p.join(source, file)).copy(p.join(notices, file));
    }
    if (macos) {
      final helpers = p.join(bundle.path, 'Contents', 'Helpers');
      final signedApp = p.join(source, 'CuaDriver.app');
      await _run('codesign', ['--verify', '--deep', '--strict', signedApp]);
      await Directory(helpers).create(recursive: true);
      await _run('ditto', [signedApp, p.join(helpers, 'CuaDriver.app')]);
    } else {
      for (final file in [
        'cua-driver.exe',
        'cua-driver-uia.exe',
        'cua-cursor-theme.exe',
      ]) {
        await File(p.join(source, file)).copy(p.join(notices, file));
      }
    }
  } finally {
    await temporary.delete(recursive: true);
  }
}

Future<String> _hash(File file) async =>
    (await sha256.bind(file.openRead()).first).toString();

Future<void> _run(String command, List<String> arguments) async {
  final result = await Process.run(command, arguments);
  if (result.exitCode != 0) {
    throw StateError('$command failed: ${result.stderr}');
  }
}
