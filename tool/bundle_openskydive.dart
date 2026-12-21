// Build the native executor and stage a private stdio runtime. No network
// access or package installation is needed on the user's machine.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

const _commit = '3b003bbd9326e47ddd44438b4d9061c6f569f749'; // v0.1.34
const _source = 'https://github.com/Mars-CRM-Agent/OpenSkydive.git';
const _node = 'v24.21.0';
const _hashes = {
  'darwin-arm64.tar.gz':
      'bed7eea5325e1108f32ce5228ddd6a5f0f08a499ee42aa7442aea583702f6057',
  'darwin-x64.tar.gz':
      '1462cb3b3046b815cf8ea436d3da450ec1a9f11dac7e5a46b0ada5305d7e8097',
  'win-arm64.zip':
      '8779b1bde1d39f8d420e3b57aa657b39891af434d3de44a919044cec06785921',
  'win-x64.zip':
      '158f7685b44de51f6c0df1d153526cbcd3e1bc739a8dfc607721cef75de9e541',
};

Future<void> main(List<String> args) async {
  if (args.length != 2) {
    throw ArgumentError(
      'Usage: dart run tool/bundle_openskydive.dart <bundle> <target>',
    );
  }
  await bundleOpenSkydive(
    File.fromUri(Platform.script).parent.parent,
    Directory(args.first).absolute,
    args.last,
  );
}

Future<String> _run(Directory cwd, String cmd, List<String> args) async {
  final result = await Process.run(
    cmd,
    args,
    workingDirectory: cwd.path,
    runInShell: cmd == 'npm.cmd',
  );
  if (result.exitCode != 0) {
    throw ProcessException(
      cmd,
      args,
      '${result.stdout}\n${result.stderr}',
      result.exitCode,
    );
  }
  return (result.stdout as String).trim();
}

Future<void> _sources(Directory cache, Directory stage, bool mac) async {
  final repo = Directory(p.join(cache.path, 'upstream'));
  if (!Directory(p.join(repo.path, '.git')).existsSync()) {
    await _run(cache, 'git', ['init', '-q', 'upstream']);
    await _run(repo, 'git', ['remote', 'add', 'origin', _source]);
  }
  // Fetch only pinned source and lockfiles, omitting the demo videos.
  if ((await Process.run('git', [
        'cat-file',
        '-e',
        '$_commit^{commit}',
      ], workingDirectory: repo.path)).exitCode !=
      0) {
    await _run(repo, 'git', [
      'fetch',
      '--depth=1',
      '--filter=blob:none',
      'origin',
      _commit,
    ]);
  }
  final native = mac ? 'native' : 'native-win';
  await _run(repo, 'git', ['sparse-checkout', 'set', 'src', 'skills', native]);
  await _run(repo, 'git', ['checkout', '--detach', _commit]);
  // Always export from the commit, never from a previous build's working tree.
  final archive = p.join(stage.path, 'source.tar');
  await _run(repo, 'git', [
    'archive',
    '--output=$archive',
    _commit,
    'src',
    'skills',
    native,
    'package.json',
    'package-lock.json',
    'LICENSE',
    'NOTICE.md',
  ]);
  await _run(stage, 'tar', ['-xf', archive]);
  await _run(stage, mac ? 'npm' : 'npm.cmd', [
    'ci',
    '--omit=dev',
    '--ignore-scripts',
    '--no-audit',
    '--no-fund',
    '--no-bin-links',
    '--replace-registry-host=always',
    '--registry=https://registry.npmjs.org/',
  ]);
}

Future<void> _nodeFiles(Directory cache, Directory stage, String suffix) async {
  final name = 'node-$_node-$suffix';
  final file = File(p.join(cache.path, name));
  Future<bool> valid(File f) async =>
      await f.exists() &&
      (await sha256.bind(f.openRead()).first).toString() == _hashes[suffix];
  if (!await valid(file)) {
    final download = File(p.join(stage.path, name));
    await _run(stage, 'curl', [
      '-fsSL',
      '--retry',
      '3',
      '--output',
      download.path,
      'https://nodejs.org/dist/$_node/$name',
    ]);
    if (!await valid(download)) {
      throw StateError('Unexpected SHA-256 for $name');
    }
    await download.rename(file.path);
  }
  final dir = name.split(RegExp(r'\.tar\.gz$|\.zip$')).first;
  final exe = Platform.isMacOS ? 'bin/node' : 'node.exe';
  await _run(stage, 'tar', ['-xf', file.path, '$dir/$exe', '$dir/LICENSE']);
  await File(p.join(stage.path, dir, exe))
      .rename(p.join(stage.path, 'runtime-node'));
  await File(p.join(stage.path, dir, 'LICENSE'))
      .rename(p.join(stage.path, 'NODE-LICENSE'));
}

Future<void> bundleOpenSkydive(
  Directory root,
  Directory bundle,
  String target,
) async {
  final mac = Platform.isMacOS;
  final arch = target.split('-').last;
  final suffix = mac
      ? 'darwin-${arch == 'x86_64' ? 'x64' : arch}.tar.gz'
      : 'win-$arch.zip';
  if (!bundle.existsSync() ||
      !_hashes.containsKey(suffix) ||
      !(mac
          ? target.startsWith('darwin-')
          : Platform.isWindows && target.startsWith('windows-'))) {
    throw ArgumentError('Invalid OpenSkydive target or bundle: $target');
  }
  final cache = Directory(p.join(root.path, 'build', 'openskydive'))
    ..createSync(recursive: true);
  final stage = await cache.createTemp('stage-');
  try {
    await Future.wait([
      _sources(cache, stage, mac),
      _nodeFiles(cache, stage, suffix),
    ]);
    final runtime = Directory(
      mac
          ? p.join(bundle.path, 'Contents', 'Resources', 'openskydive')
          : p.join(bundle.path, 'openskydive'),
    );
    final helpers = mac
        ? p.join(bundle.path, 'Contents', 'Helpers')
        : runtime.path;
    if (runtime.existsSync()) await runtime.delete(recursive: true);
    await runtime.create(recursive: true);
    if (mac) {
      final build = [
        'build',
        '-c',
        'release',
        '--package-path',
        'native',
        '--arch',
        arch,
      ];
      await _run(stage, 'swift', build);
      final bin = await _run(stage, 'swift', [...build, '--show-bin-path']);
      final app = p.join(helpers, 'OpenSkydiveNative.app', 'Contents');
      await Directory(p.join(app, 'MacOS')).create(recursive: true);
      await File(p.join(bin, 'OSDNative'))
          .copy(p.join(app, 'MacOS', 'OSDNative'));
      final version =
          jsonDecode(
                await File(p.join(stage.path, 'package.json')).readAsString(),
              )['version']
              as String;
      final plist = await File(
        p.join(stage.path, 'native', 'Support', 'Info.plist'),
      ).readAsString();
      await File(p.join(app, 'Info.plist')).writeAsString(
        plist.replaceAll('__VERSION__', version).replaceAll('__BUILD__', '1'),
      );
    } else {
      final triple =
          '${arch == 'arm64' ? 'aarch64' : 'x86_64'}-pc-windows-msvc';
      // Use the same rustup toolchain and installed targets as bao_iroh.
      await _run(
        Directory(p.join(root.path, 'packages', 'bao_iroh', 'rust')),
        'cargo',
        [
          'build',
          '--locked',
          '--release',
          '--target',
          triple,
          '--manifest-path',
          p.join(stage.path, 'native-win', 'Cargo.toml'),
          '--target-dir',
          p.join(cache.path, 'target'),
        ],
      );
      const exe = 'openskydive-native.exe';
      await File(p.join(cache.path, 'target', triple, 'release', exe))
          .copy(p.join(helpers, exe));
      // The native helper runs from a subdirectory. Windows doesn't
      // search the Flutter executable's directory for its runtime DLL.
      const crt = 'vcruntime140.dll';
      await File(p.join(bundle.path, crt)).copy(p.join(helpers, crt));
    }
    await File(p.join(stage.path, 'runtime-node'))
        .copy(p.join(helpers, mac ? 'openskydive-node' : 'node.exe'));
    for (final dir in ['src', 'skills', 'node_modules']) {
      await Directory(p.join(stage.path, dir))
          .rename(p.join(runtime.path, dir));
    }
    for (final file in [
      'package.json',
      'LICENSE',
      'NOTICE.md',
      'NODE-LICENSE',
    ]) {
      await File(p.join(stage.path, file)).copy(p.join(runtime.path, file));
    }
    for (final entry in [
      'morning-mist.mjs',
      'windows-apps.mjs',
      'hud-agent.mjs',
      'local-mcp.mjs',
    ]) {
      await File(p.join(root.path, 'tool', 'openskydive', entry))
          .copy(p.join(runtime.path, entry));
    }
  } finally {
    await stage.delete(recursive: true);
  }
}
