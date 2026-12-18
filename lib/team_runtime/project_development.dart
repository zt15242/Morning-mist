import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

/// Only this host object knows the project root. Model messages never supply a
/// command, an absolute path, or an expected version of an existing file.
class ProjectSources {
  ProjectSources._(this.root, this.files);
  final String root;
  final Map<String, String> files;

  static final _source = RegExp(
    r'^[\p{L}\p{N}_][\p{L}\p{N}_.-]*\.(py|dart|js|jsx|ts|tsx|mjs|cjs|vue|css|html|java|kt|go|rs|swift|c|h|cpp|hpp|rb|php|cs)$',
    unicode: true,
  );
  static final _folder = RegExp(
    r'^[\p{L}\p{N}_][\p{L}\p{N}_.-]*$',
    unicode: true,
  );
  static final _private = RegExp(
    r'secret|password|credential|token|private|auth|keychain|keyring|settings|config|\.env|\.pem|\.key|(^|[-_.])keys?($|[-_.])|^(__pycache__|node_modules|build|dist|target|vendor|pods|coverage|venv|generated|fixtures|migrations|scripts|hooks|third_party)$',
    caseSensitive: false,
  );
  static final _secret = RegExp(
    r'-----BEGIN |authorization\s*:|bearer\s+|\b(?:sk-[A-Za-z0-9_-]{12,}|AKIA[A-Z0-9]{16}|gh[pousr]_[A-Za-z0-9]+)|(?:token|secret|api[_-]?key|password|passwd|credential|private[_-]?key)\s*["\x27]?\s*[:=]|://[^/\s]+:[^/\s]+@|</?(?:system-reminder|agent-message)\b|[\x00-\x08\x0b\x0c\x0e-\x1f\u202a-\u202e\u2066-\u2069]',
    caseSensitive: false,
  );
  static bool _segment(String name) =>
      name.length <= 100 &&
      !_private.hasMatch(name) &&
      !name.contains('..') &&
      _folder.hasMatch(name);
  static bool _safe(String path) {
    final parts = path.split('/');
    return path.length <= 240 &&
        parts.length <= 8 &&
        parts.every(_segment) &&
        _source.hasMatch(parts.last);
  }

  static FileSystemEntityType _type(String path) =>
      FileSystemEntity.typeSync(path, followLinks: false);
  static void _check(bool valid) {
    if (!valid) {
      throw const FormatException('Invalid project change or source conflict');
    }
  }

  static String? _read(String root, String path) {
    _check(_safe(path) && Directory(root).resolveSymbolicLinksSync() == root);
    var parent = root;
    for (final name in p.split(p.dirname(path))) {
      if (name == '.') continue;
      parent = p.join(parent, name);
      _check(_type(parent) == FileSystemEntityType.directory);
    }
    final file = File(p.join(root, path));
    final type = _type(file.path);
    if (type == FileSystemEntityType.notFound) return null;
    _check(
      type == FileSystemEntityType.file &&
          file.resolveSymbolicLinksSync() == file.path &&
          file.lengthSync() <= 65536,
    );
    final text = file.readAsStringSync();
    _check(!_secret.hasMatch(text));
    return text;
  }

  // Only explicit development tasks enter this path. A plan is never consent.
  static bool requested(String task) =>
      !RegExp(
        r'只(?:需|要)?(?:分析|解释|看|读|讨论|评估|建议|设计|规划)|不(?:要|用|必|准|得|允许)?(?:修改|改|写|实现|动|执行)|禁止|先分析|如何|怎么|能否|是否|[?？]|\b(?:only|analyse|analyze|explain|discuss|review|plan|suggest|without|read.only|never|not|don.t|how|should|could you tell)\b',
        caseSensitive: false,
      ).hasMatch(task) &&
      RegExp(
        r'修复|修正|改成|修改|开发|实现|新增|添加|编写|重构|补充测试|补上|更新|\b(?:fix|implement|add|write|change|update|create|refactor|build|replace)\b',
        caseSensitive: false,
      ).hasMatch(task);

  static ProjectSources capture(String path, String task) {
    _check(
      Platform.isMacOS &&
          p.isAbsolute(path) &&
          p.normalize(path) == path &&
          path != '/' &&
          _type(path) == FileSystemEntityType.directory,
    );
    final root = Directory(path).resolveSymbolicLinksSync();
    _check(
      root == path ||
          ((path.startsWith('/var/') || path.startsWith('/tmp/')) &&
              root == '/private$path'),
    );
    final words = RegExp(r'[a-zA-Z][a-zA-Z0-9]{2,}|[\u4e00-\u9fff]{2,}')
        .allMatches(task.toLowerCase())
        .map((m) => m[0]!)
        .where(
          (s) => !const {
            'add',
            'the',
            'for',
            'fix',
            'and',
            'test',
            'tests',
            'python',
            'implement',
            'create',
            'file',
            'update',
            'with',
            'from',
            'this',
            'change',
            'write',
            'src',
            'lib',
            'dart',
          }.contains(s),
        )
        .toSet();
    final ranked = <String, int>{};
    final queue = [Directory(root)];
    var seen = 0;
    while (queue.isNotEmpty && seen < 3000) {
      final dir = queue.removeAt(0);
      if (_type(dir.path) != FileSystemEntityType.directory ||
          dir.resolveSymbolicLinksSync() != dir.path) {
        continue;
      }
      for (final item in dir.listSync(followLinks: false)) {
        if (++seen > 3000) break;
        final name = p.basename(item.path);
        if (!_segment(name)) continue;
        final relative = p.relative(item.path, from: root);
        if (item is Directory && p.split(relative).length < 8) queue.add(item);
        if (item is! File || !_safe(relative)) continue;
        final stem = p.basenameWithoutExtension(relative).toLowerCase();
        final score = task.contains(relative)
            ? 1000
            : task.contains(name)
            ? 500
            : words.where(stem.contains).length;
        if (score > 0) ranked[relative] = score;
      }
    }
    // Do not expand an exact file reference to loosely related names.
    if (ranked.values.any((n) => n >= 500)) {
      ranked.removeWhere((_, score) => score < 500);
    }
    final paths = ranked.keys.toList()
      ..sort((a, b) => ranked[b]!.compareTo(ranked[a]!));
    final result = <String, String>{};
    var remaining = 30000;
    for (final key in paths.take(12)) {
      try {
        final value = _read(root, key);
        if (value == null || value.length > remaining) continue;
        result[key] = value;
        remaining -= value.length;
        if (result.length >= 6) break;
      } on FileSystemException {
        continue;
      } on FormatException {
        continue;
      }
    }
    return ProjectSources._(root, Map.unmodifiable(result));
  }

  static const _maxEdits = 8;

  ProjectPatch propose(Map<String, dynamic> data) {
    _check(data.length == 2 && data['edits'] is List && data['test'] is String);
    final test = data['test'] as String;
    final rows = data['edits'] as List;
    _check(
      rows.isNotEmpty &&
          rows.length <= _maxEdits &&
          RegExp(r'^(?:[a-zA-Z_][a-zA-Z_0-9]*/)*test_[a-zA-Z0-9_]+\.py$')
              .hasMatch(test),
    );
    final updated = <String, String>{};
    final edits = <({String path, String? before, String after})>[];
    final names = <String>{};
    for (final row in rows) {
      _check(row is Map && row.length == 3 && row.containsKey('before'));
      final path = row['path'] as String;
      final before = row['before'] as String?;
      final after = row['after'] as String;
      _check(
        _safe(path) &&
            names.add(path.toLowerCase()) &&
            before != after &&
            after.isNotEmpty,
      );
      final original = files[path];
      _check(_read(root, path) == original);
      if (before == null) {
        _check(original == null);
        updated[path] = after;
      } else {
        _check(
          original != null &&
              before.isNotEmpty &&
              original.contains(before) &&
              original.indexOf(before) == original.lastIndexOf(before),
        );
        updated[path] = original!.replaceFirst(before, after);
      }
      _check(
        !_secret.hasMatch(updated[path]!) &&
            utf8.encode(updated[path]!).length <= 65536,
      );
      edits.add((path: path, before: before, after: after));
    }
    _check(updated.containsKey(test) || files.containsKey(test));
    return ProjectPatch._(
      this,
      Map.unmodifiable(updated),
      List.unmodifiable(edits),
      [(seat: null, test: test, paths: updated.keys.toList())],
    );
  }
}

typedef _Target = ({String? seat, String test, List<String> paths});

class ProjectPatch {
  ProjectPatch._(this.sources, this.updated, this.edits, this._targets);

  factory ProjectPatch.combine(Map<String, ProjectPatch> bySeat) {
    ProjectSources._check(bySeat.isNotEmpty);
    final sources = bySeat.values.first.sources;
    final reserved = <String>{};
    final updated = <String, String>{};
    final edits = <({String path, String? before, String after})>[];
    final targets = <_Target>[];
    for (final entry in bySeat.entries) {
      final patch = entry.value;
      ProjectSources._check(
        entry.key.trim().isNotEmpty &&
            identical(patch.sources, sources) &&
            !patch._cancelled &&
            patch._targets.length == 1 &&
            patch._targets.single.seat == null,
      );
      // Reserve even an unchanged test. Only its own author can edit it.
      final target = patch._targets.single;
      for (final path in {...target.paths, target.test}) {
        ProjectSources._check(reserved.add(path.toLowerCase()));
      }
      updated.addAll(patch.updated);
      edits.addAll(patch.edits);
      targets.add((seat: entry.key, test: target.test, paths: target.paths));
    }
    return ProjectPatch._(
      sources,
      Map.unmodifiable(updated),
      List.unmodifiable(edits),
      targets,
    );
  }

  final ProjectSources sources;
  final Map<String, String> updated;
  final List<({String path, String? before, String after})> edits;
  final List<_Target> _targets;
  String get test => _targets.map((target) => target.test).join(', ');
  Process? _process;
  bool _cancelled = false;
  void cancel() {
    _cancelled = true;
    _process?.kill(ProcessSignal.sigkill);
  }

  bool matches({bool applied = false}) {
    try {
      return {...sources.files.keys, ...updated.keys}.every(
        (path) =>
            ProjectSources._read(sources.root, path) ==
            (applied
                ? updated[path] ?? sources.files[path]
                : sources.files[path]),
      );
    } on Object {
      return false;
    }
  }

  // Re-read precisely the approved snapshot, including newly created files.
  // A second filename search could omit a test or disclose unrelated sources.
  ProjectSources recapture() {
    ProjectSources._check(!_cancelled && _applied);
    final files = <String, String>{};
    for (final entry in {...sources.files, ...updated}.entries) {
      final current = ProjectSources._read(sources.root, entry.key);
      ProjectSources._check(current == entry.value);
      files[entry.key] = current!;
    }
    return ProjectSources._(sources.root, Map.unmodifiable(files));
  }

  // A revision only needs this owner's earlier files. Do not broadcast other
  // authors' code and tests, even though verification uses the full snapshot.
  Map<String, String> filesFor(String seat, ProjectSources snapshot) {
    final target = _targets.singleWhere((t) => t.seat == seat);
    return {
      for (final path in {...target.paths, target.test})
        path: snapshot.files[path]!,
    };
  }

  // Rework cannot expand file ownership, change the test oracle or drop a
  // peer's regression suite from the combined candidate.
  ProjectPatch amendment(Map<String, ProjectPatch> bySeat) {
    final patch = ProjectPatch.combine(bySeat);
    ProjectSources._check(
      _applied &&
          !_cancelled &&
          matches(applied: true) &&
          patch.sources.root == sources.root &&
          !identical(patch.sources, sources),
    );
    final tests = _targets.map((t) => t.test).toSet();
    for (final entry in bySeat.entries) {
      final owner = _targets.singleWhere((t) => t.seat == entry.key);
      ProjectSources._check(
        entry.value.test == owner.test &&
            entry.value.updated.keys.every(
              (name) => owner.paths.contains(name) && !tests.contains(name),
            ),
      );
    }
    return ProjectPatch._(patch.sources, patch.updated, patch.edits, [
      for (final t in _targets)
        (
          seat: t.seat,
          test: t.test,
          paths: bySeat[t.seat]?.updated.keys.toList() ?? <String>[],
        ),
    ]);
  }

  bool _applied = false;

  // A system interpreter, no user PATH, site, startup files or inherited
  // environment. Install Seatbelt *before* admitting any project import.
  static const _runner = r'''
import ctypes,sys,os,json,unittest,importlib.util,resource
root=os.getcwd()
profile='(version 1)(deny default)(allow file-read* (subpath '+json.dumps(root)+')(subpath '+json.dumps(sys.base_prefix)+')(subpath "/System/Library")(subpath "/usr/lib")(literal "/dev/urandom"))'
resource.setrlimit(resource.RLIMIT_CPU,(8,9))
resource.setrlimit(resource.RLIMIT_NOFILE,(64,64))
if ctypes.CDLL('/usr/lib/libsandbox.dylib').sandbox_init(profile.encode(),0,None)!=0:
    sys.exit(125)
sys.path[:0]=[root,os.path.join(root,'src')]
spec=importlib.util.spec_from_file_location('team_test',os.path.join(root,sys.argv[1]))
module=importlib.util.module_from_spec(spec)
sys.modules['team_test']=module
spec.loader.exec_module(module)
suite=unittest.defaultTestLoader.loadTestsFromModule(module)
result=unittest.TextTestRunner(verbosity=2).run(suite)
if not result.wasSuccessful() or result.testsRun<1 or result.skipped or result.expectedFailures:
    sys.exit(1)
print('BAOCODE_CHECKED',result.testsRun)
''';

  Future<({int exitCode, bool timeout, bool passed, String output})> _runTest(
    String python,
    Directory dir,
    String path,
    bool Function() live,
  ) async {
    final output = <int>[];
    var timeout = false;
    final process = _process = await Process.start(
      python,
      ['-I', '-B', '-S', '-c', _runner, path],
      workingDirectory: dir.path,
      includeParentEnvironment: false,
      environment: const {'LANG': 'en_US.UTF-8'},
    );
    if (_cancelled || !live()) cancel();
    unawaited(process.stdin.close());
    Future<void> drain(Stream<List<int>> stream) => stream.forEach((bytes) {
      output.addAll(bytes.take(8192 - output.length));
    });
    final streams = Future.wait([drain(process.stdout), drain(process.stderr)]);
    final timer = Timer(const Duration(seconds: 15), () {
      timeout = true;
      process.kill(ProcessSignal.sigkill);
    });
    final int exit;
    try {
      exit = await process.exitCode;
      await streams;
    } finally {
      timer.cancel();
      _process = null;
    }
    final log = utf8.decode(output, allowMalformed: true);
    return (
      exitCode: exit,
      timeout: timeout,
      passed:
          !timeout &&
          exit == 0 &&
          RegExp(
            r'^BAOCODE_CHECKED [1-9][0-9]*$',
            multiLine: true,
          ).hasMatch(log),
      output: ProjectSources._secret.hasMatch(log) ? '[redacted]' : log,
    );
  }

  Future<Map<String, Object?>> verifyAndApply(bool Function() live) async {
    final dir = Directory.systemTemp.createTempSync('team-check-');
    final tests = <Map<String, Object?>>[];
    final owners = <String, String?>{};
    final logs = <String>[];
    var exit = 0;
    var timeout = false;
    var passed = true;
    final written = <String>[];
    void guard() {
      if (_cancelled || !live()) throw StateError('Stopped');
    }

    try {
      guard();
      ProjectSources._check(matches());
      final python = [
        for (final base in [
          '/Applications/Xcode.app/Contents/Developer',
          '/Library/Developer/CommandLineTools',
        ])
          '$base/Library/Frameworks/Python3.framework/Versions/Current/bin/python3',
      ].where((s) => File(s).existsSync()).first;
      for (final entry in {...sources.files, ...updated}.entries) {
        final file = File(p.join(dir.path, entry.key));
        file.parent.createSync(recursive: true);
        file.createSync(exclusive: true);
        file.writeAsStringSync(entry.value);
      }
      // Fresh interpreter and limits per target, one read-only candidate.
      for (final target in _targets) {
        guard();
        final result = await _runTest(python, dir, target.test, live);
        guard();
        ProjectSources._check(matches());
        if (exit == 0) exit = result.exitCode;
        timeout |= result.timeout;
        passed &= result.passed;
        logs.add(result.output);
        tests.add({
          if (target.seat != null) 'seat': target.seat,
          'test': target.test,
          'paths': List<String>.unmodifiable(target.paths),
          'exitCode': result.exitCode,
          'timeout': result.timeout,
          'passed': result.passed,
          'output': result.output,
        });
        for (final path in target.paths) {
          owners[path] = target.seat;
        }
      }
      if (passed) {
        ProjectSources._check(matches());
        // No await between the final version check and the single writer.
        for (final entry in updated.entries) {
          guard();
          final path = entry.key;
          final file = File(p.join(sources.root, path));
          final original = sources.files[path];
          ProjectSources._check(
            ProjectSources._read(sources.root, path) == original,
          );
          if (original == null) {
            file.createSync(exclusive: true);
            ProjectSources._check(
              ProjectSources._read(sources.root, path) == '',
            );
            file.writeAsStringSync(entry.value, flush: true);
          } else {
            final stage = file.parent.createTempSync('.team-');
            try {
              final next = file.copySync(p.join(stage.path, 'candidate'))
                ..writeAsStringSync(entry.value, flush: true);
              ProjectSources._check(
                ProjectSources._read(sources.root, path) == original,
              );
              next.renameSync(file.path);
            } finally {
              stage.deleteSync(recursive: true);
            }
          }
          written.add(path);
        }
        ProjectSources._check(matches(applied: true));
        _applied = true;
      }
      return {
        'runner': 'Python unittest (isolated candidate)',
        'test': test,
        'exitCode': exit,
        'timeout': timeout,
        'passed': passed,
        'output': logs.join('\n'),
        'tests': tests,
        'applied': written,
        'changes': [
          for (final edit in edits)
            {
              if (owners[edit.path] != null) 'seat': owners[edit.path],
              'path': edit.path,
              'before': edit.before,
              'after': edit.after,
              'sha256': sha256
                  .convert(utf8.encode(updated[edit.path]!))
                  .toString(),
            },
        ],
      };
    } finally {
      dir.deleteSync(recursive: true);
    }
  }
}
