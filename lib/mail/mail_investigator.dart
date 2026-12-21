import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../customize/customization_store.dart';
import '../customize/customizations.dart';
import '../kernel/extension_switches.dart';
import '../remote/remote_location.dart';
import '../workspace/workspace.dart';
import 'mail_investigation_files_stub.dart'
    if (dart.library.io) 'mail_investigation_files_io.dart';
import 'mail_investigation_session.dart';
import 'mail_model.dart';
import 'mail_models.dart';
import 'mail_store.dart';

/// Automatic rules remain local. Only the explicit one-message action sends
/// the displayed email and bounded source excerpts to a tool-free model.
final class ProjectMailInvestigator implements LiveMailInvestigator {
  ProjectMailInvestigator(
    this._workspace,
    this._customizations, {
    MailModelCall? model,
    this._storage,
  }) : _model = model ?? askMailModel;

  final MailModelCall _model;
  final MailStore? _storage;

  final Workspace _workspace;
  final CustomizationStore? _customizations;

  bool _visible(Project project) {
    final path = project.path;
    return !RemoteLocation.isRemote(path) &&
        project.host == null &&
        p.isAbsolute(path) &&
        path != p.rootPrefix(path) &&
        p.normalize(path) == path &&
        !path.startsWith('//') &&
        !path.startsWith(r'\\') &&
        !path.contains('\x00') &&
        !_workspace.isHidden(project) &&
        _workspace.workspaceAt(path) == null;
  }

  @override
  Map<String, String> get projects => {
    for (final project in _workspace.projects)
      if (_visible(project)) project.path: project.name,
  };

  InvestigationFiles _files(String path) {
    final files = InvestigationFiles.instance;
    if (files == null || !files.available(path)) {
      throw const MailException(MailFailure.projectUnavailable);
    }
    return files;
  }

  /// CustomizationStore.list reads file contents (including through links)
  /// before returning names. Use its local config root but open SKILL.md
  /// through the same descriptor boundary as project source, never a plugin,
  /// command, synced or linked directory. IDs bind the scope and folder.
  Future<Map<String, _Skill>> _skills(
    String path,
    bool Function() current, {
    String? selected,
  }) async {
    final store = _customizations;
    if (!current()) return const {};
    final files = _files(path);
    if (store == null || !store.supported || !store.isLocal) return const {};
    final result = <String, _Skill>{};
    for (final scope in ['project', 'user']) {
      if (selected != null && !selected.startsWith('$scope:')) continue;
      final own = scope == 'user';
      final root = own ? await store.config() : path;
      if (!current()) return const {};
      final base = [if (!own) '.claude', 'skills'];
      final folders = selected == null
          ? files.skillFolders(root, base)
          : [selected.substring(scope.length + 1)];
      for (final folder in folders) {
        if (!isCustomizationName(folder) ||
            own && folder.toLowerCase() == 'synced') {
          continue;
        }
        if (!current()) return const {};
        final text = files.read(root, [...base, folder, 'SKILL.md'], 32 * 1024);
        if (text == null) continue;
        final name = switch (parseFrontMatter(text)['name']) {
          final value? when value.isNotEmpty => value,
          _ => folder,
        };
        if (!isCustomizationName(name)) continue;
        final skill = _Skill(folder, name, own, _symptom(text), text);
        if (skill.enabled) result['$scope:$folder'] = skill;
      }
    }
    return result;
  }

  @override
  Future<Map<String, String>> skills(String path) async {
    bool allowed() => projects.containsKey(path);
    final found = await _skills(path, allowed);
    return {
      if (allowed())
        for (final entry in found.entries)
          if (entry.value.enabled) entry.key: entry.value.label,
    };
  }

  @override
  Future<MailResult> investigate(
    MailRule rule,
    MailMessage mail,
    bool Function() current, {
    Future<void> Function(String id)? onStarted,
  }) async {
    const denied = MailException(MailFailure.configuration);
    const cancelled = MailException(MailFailure.cancelled);
    if (!current()) throw cancelled;
    // A manual request from MailController has a one-message account binding
    // and no enabled sender rule. From alone can never authorize an alert.
    if (!rule.matches(mail) ||
        (rule.enabled && (!mail.verified || rule.sender.trim().isEmpty))) {
      throw denied;
    }
    if (rule.action == MailAction.summary) {
      if (!rule.enabled || rule.project != null || rule.skill != null) {
        throw denied;
      }
      return (finding: _summary(mail), plan: '', sessionId: null);
    }
    final root = rule.project;
    if (rule.action != MailAction.investigate ||
        root == null ||
        !projects.containsKey(root) ||
        (!rule.enabled &&
            (rule.sender.isNotEmpty || rule.accountId != mail.accountId))) {
      throw denied;
    }
    final files = _files(root);
    _Skill? skill;
    bool authorized() =>
        current() && projects.containsKey(root) && (skill?.enabled ?? true);
    if (rule.skill case final selected?) {
      final found = await _skills(root, authorized, selected: selected);
      if (!authorized()) throw cancelled;
      skill = found[selected];
      if (skill == null) {
        throw const MailException(MailFailure.skillUnavailable);
      }
    }
    final content = '${_clip(mail.subject, 512)}\n${_clip(mail.body, 32768)}';
    final symptom = _symptom(content);
    final hint = skill?.hint;
    final sites = <MailSite>[];
    final excerpts = <String>[];
    for (final frame in _frames(content, p.basename(root)).take(36)) {
      if (!authorized()) throw cancelled;
      final source = files.read(root, frame.path.split('/'), 128 * 1024);
      if (source == null) continue;
      if (rule.enabled && _private.hasMatch(source)) continue;
      final fact = _nearby(source, frame.line);
      if (fact != null) {
        if (!rule.enabled) {
          final lines = const LineSplitter().convert(source);
          final start = max(0, frame.line - 9);
          final end = min(lines.length, frame.line + 8);
          final excerpt = [
            for (var i = start; i < end; i++)
              '${i + 1}: ${_clip(lines[i], 300)}',
          ].join('\n');
          if (_private.hasMatch(excerpt)) continue;
          excerpts.add('${frame.path}:${frame.line}\n$excerpt');
        }
        sites.add((path: frame.path, line: frame.line, fact: fact));
        if (sites.length == 6) break;
      }
    }
    if (!authorized()) throw cancelled;
    final random = Random.secure();
    final id = List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    final conversation = rule.enabled
        ? null
        : MailConversation(
            id: 'mail-$id',
            project: root,
            model: _model,
            storage: _storage,
            turns: [
              '请在当前项目中只读调查以下邮件，分析根因、证据、修改方案及验证步骤。\n\n主题：${mail.subject}\n\n正文：\n${mail.body}',
            ],
            evidence: jsonEncode({
              'project': p.basename(root),
              'sourceExcerpts': excerpts,
              if (skill != null)
                'skill': _clip(
                  skill.text,
                  8192,
                ).split('\n').where((l) => !_private.hasMatch(l)).join('\n'),
            }),
          );
    final report = MailInvestigationRecord(
      conversation: conversation,
      id: 'mail-$id',
      cwd: root,
      updatedAt: DateTime.now(),
      received: mail.received,
      fingerprint: sha256
          .convert(utf8.encode(mail.key))
          .toString()
          .substring(0, 16),
      symptom: symptom,
      sites: List.unmodifiable(sites),
      usedSkill: skill != null,
      skillHint: hint == MailSymptom.unknown || hint == symptom ? null : hint,
    );
    if (conversation != null) {
      if (!authorized()) throw cancelled;
      if (onStarted == null) {
        await conversation.request();
      } else {
        conversation.sealed = await conversation.storage.sealConversation(
          report.id,
          root,
          [conversation.evidence, ...conversation.turns],
        );
        conversation.firstReply = Completer<String>();
      }
      if (!authorized()) throw cancelled;
    }
    try {
      if (!await _workspace.keepMailInvestigation(report, authorized)) {
        throw cancelled;
      }
      if (conversation != null && onStarted != null) {
        try {
          await onStarted(report.id);
          if (!authorized()) throw cancelled;
          final answer = await conversation.request(
            save: () async {
              if (!authorized()) throw cancelled;
              await _workspace.saveMailConversation(report);
            },
          );
          conversation.firstReply!.complete(answer);
        } on Object {
          if (conversation.turns.length == 1) {
            conversation.turns.add('调查未完成，请从原邮件重新发起调查。');
          }
          conversation.firstReply!.complete('调查未完成，请检查模型配置和网络后从原邮件重新发起调查。');
          rethrow;
        }
      }
    } on MailException {
      rethrow;
    } on Object {
      throw const MailException(MailFailure.storage);
    }
    return (finding: report.finding, plan: report.plan, sessionId: report.id);
  }

  @override
  Future<bool> openSession(String project, String sessionId) async {
    if (!projects.containsKey(project)) return false;
    final thread = _workspace.threads
        .where(
          (t) =>
              t.project.path == project &&
              t.record is MailInvestigationRecord &&
              t.record?.cwd == project &&
              t.id == sessionId &&
              identical(t.kernel, MailInvestigationRecord.kernel),
        )
        .firstOrNull;
    if (thread == null) return false;
    _workspace.select(thread);
    return identical(_workspace.current, thread);
  }
}

final class _Skill {
  const _Skill(this.folder, this.name, this.user, this.hint, this.text);
  final String folder, name;
  final bool user;
  final MailSymptom hint;
  final String text;
  String get label => '$name（${user ? '用户' : '项目'}）';
  bool get enabled {
    final switches = ExtensionSwitches.current();
    return switches.skillEnabled(folder) && switches.skillEnabled(name);
  }
}

final _symptoms = {
  MailSymptom.bounds: RegExp(
    r'rangeerror|indexerror|outofbounds|out of (range|bounds)|越界',
  ),
  MailSymptom.nullable: RegExp(
    r'nullpointer|null check|nullreference|undefined is not|cannot read propert|空指针|空值',
  ),
  MailSymptom.timeout: RegExp(r'time[ -]?out|timed out|etimedout|超时'),
  MailSymptom.limit: RegExp(r'\b429\b|rate limit|too many requests|限流'),
  MailSymptom.parsing: RegExp(
    r'format(exception|error)|jsondecode|json\.parse|parseerror|解析失败|格式错误',
  ),
  MailSymptom.conflict: RegExp(
    r'duplicate (key|entry)|unique constraint|重复提交|唯一约束',
  ),
  MailSymptom.memory: RegExp(r'outofmemory|out of memory|\boom\b|内存不足|内存溢出'),
};
MailSymptom _symptom(String text) {
  final lower = text.toLowerCase();
  for (final entry in _symptoms.entries) {
    if (entry.value.hasMatch(lower)) return entry.key;
  }
  return MailSymptom.unknown;
}

final _private = RegExp(
  r'password|passwd|credential|secret|bearer\s|authorization|private[ _-]?key|'
  r'api[ _-]?key|access[ _-]?token|refresh[ _-]?token|\btoken\s*[:=]|'
  r'\bsk-[\w-]+|\bgh[pousr]_|\bAKIA[A-Z0-9]{16}|\.env\b|密码|令牌|密钥',
  caseSensitive: false,
);
final _link = RegExp(
  r'://|\\|@|\.{2}|%[a-fA-F0-9]{2}|\b(?:file|data|javascript|mailto):',
  caseSensitive: false,
);
final _frame = RegExp(
  r'''(?:^|[\s("'])([a-zA-Z0-9_/-]{1,180}\.[a-z]{1,5}):([1-9]\d{0,5})(?::\d{1,6})?(?=$|[\s)"',])''',
);
final _python = RegExp(r'''^\s*File ["']([^"']+)["'], line ([1-9]\d{0,5})\b''');
final _package = RegExp(
  r'\bpackage:([\w-]+)/([\w/-]+\.dart):([1-9]\d{0,5})(?::\d{1,6})?(?=$|[\s)])',
);

final _apexFrame = RegExp(
  r'\b(Class|Trigger)\.([a-zA-Z][a-zA-Z0-9_]{0,63})(?:\.\w+)*:\s*line\s+(\d{1,6})\b',
  caseSensitive: false,
);

Iterable<({String path, int line})> _frames(String text, String package) sync* {
  final seen = <({String path, int line})>{};
  for (final match in _apexFrame.allMatches(text).take(6)) {
    final cls = match[1]!.toLowerCase() == 'class';
    final number = int.parse(match[3]!);
    if (number < 1 || number > 100000) continue;
    final file = cls
        ? 'classes/${match[2]}.cls'
        : 'triggers/${match[2]}.trigger';
    for (final base in ['force-app/main/default/', 'src/', '']) {
      final site = (path: '$base$file', line: number);
      if (isInvestigationSource(site.path) && seen.add(site)) yield site;
    }
  }
  for (final line in const LineSplitter().convert(text)) {
    if (line.length > 512 || _link.hasMatch(line) || _private.hasMatch(line)) {
      continue;
    }
    final dart = _package.firstMatch(line);
    final frame = _frame.firstMatch(line) ?? _python.firstMatch(line);
    if (frame == null && dart?.group(1) != package) continue;
    final path = frame?[1] ?? 'lib/${dart![2]}';
    final number = int.parse(frame?[2] ?? dart![3]!);
    final site = (path: path, line: number);
    if (number <= 100000 && isInvestigationSource(path) && seen.add(site)) {
      yield site;
    }
  }
}

SourceFact? _nearby(String source, int line) {
  final window = const LineSplitter()
      .convert(source)
      .skip(max(0, line - 3))
      .take(5)
      .toList();
  final at = min(2, line - 1);
  if (at >= window.length || window[at].trim().isEmpty) return null;
  for (final text in [window[at], ...window]) {
    if (text.length > 320 || text.trimLeft().startsWith('//')) continue;
    if (RegExp(r'\w+\[[^\]]+\]').hasMatch(text)) return SourceFact.subscript;
    if (RegExp(r'\w![.\[;)]').hasMatch(text)) return SourceFact.assertion;
    if (RegExp(r'\b(throw|raise)\b').hasMatch(text)) {
      return SourceFact.throwsError;
    }
    if (text.toLowerCase().contains('timeout')) return SourceFact.timeout;
    if (RegExp(r'(decode|parse)\(', caseSensitive: false).hasMatch(text)) {
      return SourceFact.decode;
    }
    if (RegExp(r'\bif\b').hasMatch(text)) return SourceFact.guard;
  }
  return SourceFact.line;
}

String _clip(String text, int size) =>
    text.substring(0, min(text.length, size));

String _summary(MailMessage mail) {
  // The inbox shows the quotation as plain text, never as session history.
  final excerpts = <String>[];
  for (final line in const LineSplitter().convert(_clip(mail.body, 8192))) {
    if (_private.hasMatch(line) ||
        _link.hasMatch(line) ||
        RegExp(r'[<>`\[\]$]|[\w-]{28,}').hasMatch(line)) {
      continue;
    }
    final text = line
        .replaceAll(RegExp(r'[\p{C}「」]', unicode: true), ' ')
        .trim();
    if (text.isNotEmpty) excerpts.add(_clip(text, 100));
    if (excerpts.length == 2) break;
  }
  final kind = _symptom(
    '${_clip(mail.subject, 512)}\n${_clip(mail.body, 8192)}',
  );
  return [
    if (kind != MailSymptom.unknown) '邮件提及${kind.label}，尚未核实。',
    if (excerpts.isNotEmpty)
      '邮件摘录（不可信原文）：「${excerpts.join(' ')}」'
    else
      '无可安全摘录的正文，请在收件箱核对原件。',
  ].join('\n');
}
