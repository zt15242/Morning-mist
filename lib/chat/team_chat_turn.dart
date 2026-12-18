import 'package:flutter/foundation.dart' show listEquals;

import '../team_runtime/team_handbook.dart';

/// A display projection of one host-issued assignment. It has no authority to
/// send, accept or resolve anything. Never copy a packet into a fallback.
class TeamChatTurn {
  TeamChatTurn._(this._packet, this.seat, this.stage, this.zh);

  final Map<String, dynamic> _packet;
  final String seat, stage;
  final bool zh;

  static final _marker = RegExp(
    r'\n\[baocode-(team|kickoff):([a-zA-Z0-9_-]{1,128})\]</system-reminder>$',
  );
  static final _session = RegExp(r'^[a-zA-Z0-9_-]{1,128}$');
  static final _chinese = RegExp(r'[\u3400-\u9fff]');
  static const _zhNote = '<system-reminder>这是一次独立的团队任务。';
  static const _enNote =
      '<system-reminder>This is a self-contained team assignment.';
  static const _meetingNote = '<system-reminder>原项目经理 M01 主持项目启动会。';

  /// Replay needs a separate host note, not just a pasted M01 envelope or
  /// JSON. The kernel checks the row, envelope and session before calling.
  static TeamChatTurn? recorded(String text, String note, String? fromSession) {
    if (fromSession == null || !_session.hasMatch(fromSession)) return null;
    final marker = _marker.firstMatch(note);
    final kickoff = note.startsWith(_meetingNote);
    if (marker == null ||
        marker[1] != (kickoff ? 'kickoff' : 'team') ||
        !kickoff && !note.startsWith(_zhNote) && !note.startsWith(_enNote) ||
        RegExp(r'\[baocode-(?:team|kickoff):').allMatches(note).length != 1) {
      return null;
    }
    final turn = parse(text, note: note);
    if (turn == null || (turn.stage == 'kickoff') != kickoff) return null;
    if (kickoff && turn._packet['receipt']['batch'] != marker[2]) return null;
    return turn;
  }

  /// Live callers must first match the sender's team-only turn ID. A PM
  /// planning turn and the PM's review packet are never employee assignments.
  static TeamChatTurn? parse(String text, {String? note}) {
    if (!text.trimLeft().startsWith('{')) return null;
    try {
      final packet = TeamPlan.report(text);
      final stage = packet['stage'];
      final seat = switch (packet) {
        {'stage': 'kickoff', 'receipt': {'seat': final String id}} => id,
        {'seat': final String id} => id,
        _ => '',
      };
      if (stage is! String ||
          !TeamPlan.isSeat(seat) ||
          seat.startsWith('M01')) {
        return null;
      }
      final valid = switch (stage) {
        'answer' => packet['questions'] is List,
        'revise' => packet['answers'] is List,
        'kickoff' => packet['receipt'] is Map,
        _ =>
          packet['reviewer'] == 'M01' &&
              packet['objective'] is String &&
              packet['criterion'] is String &&
              packet['sources'] is Map,
      };
      if (!valid) return null;
      final zh =
          note?.startsWith(_zhNote) == true ||
          note?.startsWith(_enNote) != true &&
              _chinese.hasMatch(packet['objective'] as String? ?? text);
      return TeamChatTurn._(packet, seat, stage, zh);
    } on Object {
      return null;
    }
  }

  String _l(String cn, String en) => zh ? cn : en;
  bool get _qa =>
      seat.startsWith('Q') || stage == 'expectation' || stage == 'review';
  bool get _development => _packet.containsKey('code');
  bool get _restricted => _qa || _development;
  String get _action => switch (stage) {
    'answer' => _l('答复业务问题', 'Answer questions'),
    'revise' => _l('根据答复修订', 'Revise using the answers'),
    'rework' => _l('返工', 'Rework'),
    'expectation' => _l('独立制定验收预期', 'Define independent expectations'),
    'review' when _packet.containsKey('revision') => _l(
      '独立复验',
      'Independent recheck',
    ),
    'review' => _l('独立复核', 'Independent review'),
    'coverage' => _l('核对测试覆盖', 'Check test coverage'),
    'kickoff' => _l('项目启动会', 'Project kickoff'),
    _ when _development => _l('准备开发方案', 'Prepare a development proposal'),
    _ => _l('派工', 'Assignment'),
  };

  String get working => _l('$seat 正在处理…', '$seat is working…');
  String get _incomplete =>
      _l('未收到可核对的完整回报。', 'No complete, verifiable report was received.');

  // Never interpret embedded protocol or markup in model-authored fields.
  // Check the full value *before* shortening it for a chat bubble.
  static final _protocol = RegExp(
    r'[{}]|\[baocode-|["\x27](?:status|items|sources|questions|unverified|handoff|ask|answers|session|stage|revision)["\x27]\s*:|<[^>]*>|\[\[|\]\]|\$\$|\b(?:api[_ -]?key|token|password|secret)\s+\S{8,}',
    caseSensitive: false,
  );
  String _safe(String text, {bool markdown = false}) {
    if (_protocol.hasMatch(text)) return _l('（内容已隐藏）', '(Content withheld)');
    if (markdown) return TeamPlan.statusSnippet(text, zh);
    final safe = TeamPlan.publicText(text, zh);
    return safe.runes.length <= 280
        ? safe
        : '${String.fromCharCodes(safe.runes.take(280))}…';
  }

  String _line(String title, String value) =>
      zh ? '$title：$value' : '$title: $value';
  static Iterable<String> _seats(Iterable values) =>
      values.whereType<String>().where(TeamPlan.isSeat);

  // Coordination packets originate in the PM chat, not in an employee chat.
  // Show the blockers only. A proposed route does not prove anyone answered.
  static TeamChatTurn? coordination(String text, String note, String from) {
    if (!const {'AI Team', 'AI 团队'}.contains(from) ||
        (!note.startsWith(_zhNote) && !note.startsWith(_enNote)) ||
        !note.contains('\nM01 · 项目阻塞协调。') ||
        _marker.firstMatch(note)?[1] != 'team' ||
        RegExp(r'\[baocode-(?:team|kickoff):').allMatches(note).length != 1) {
      return null;
    }
    try {
      final packet = TeamPlan.report(text);
      if (packet['stage'] != 'coordinate' ||
          packet['blockers'] is! List ||
          packet['roles'] is! Map) {
        return null;
      }
      return TeamChatTurn._(
        packet,
        'M01',
        'coordinate',
        note.startsWith(_zhNote),
      );
    } on FormatException {
      return null;
    }
  }

  String get prompt {
    if (stage == 'coordinate') {
      return [
        _l('请协调以下待确认事项：', 'Please coordinate these open questions:'),
        for (final blocker in _packet['blockers'] as List)
          if (blocker case {'seat': final String id, 'gaps': final List gaps}
              when TeamPlan.isSeat(id) &&
                  (id.startsWith('B') || id.startsWith('I')))
            for (final gap in gaps)
              if (gap case {'question': final String question})
                _line(id, _safe(question)),
      ].join('\n');
    }
    final lines = ['$seat · $_action'];
    if (stage == 'kickoff') {
      lines.add(
        _l(
          '请核对职责、依赖和首交内容。签收不代表交付或验收。',
          'Confirm your role, dependencies and first deliverable. This is not delivery or acceptance.',
        ),
      );
      if (_packet['receipt'] case {'dependsOn': final List deps}
          when deps.isNotEmpty) {
        lines.add(_line(_l('依赖岗位', 'Depends on'), _seats(deps).join(', ')));
      }
    }
    if (_restricted) {
      if (stage != 'kickoff') {
        lines.add(
          _qa
              ? _l(
                  '请独立核对，复核材料不公开。',
                  'Check independently. Review materials are private.',
                )
              : _l(
                  '请按原工单核对改动范围，源码和补丁不在聊天中展示。',
                  'Check the scope of the requested changes. Source and patches are private.',
                ),
        );
      }
      return lines.join('\n');
    }
    if (_packet['objective'] case final String objective) {
      lines.add(_line(_l('任务', 'Task'), _safe(objective)));
    }
    if (_packet['criterion'] case final String criterion) {
      lines.add(_line(_l('验收条件', 'Acceptance criterion'), _safe(criterion)));
    }
    if (_packet['inputs'] case final Map inputs) {
      for (final id in _seats(inputs.keys)) {
        lines.add(_l('前置交接：$id', 'Input from $id'));
      }
    }
    if (_packet['peers'] case final List peers when peers.isNotEmpty) {
      lines.add(
        _line(_l('可协商岗位', 'Available peers'), _seats(peers).join(', ')),
      );
    }
    if (_packet['corrections'] case final List reasons) {
      for (final reason in reasons.whereType<String>()) {
        lines.add(_line(_l('需修正', 'Correction'), _safe(reason)));
      }
    }
    if (stage == 'answer' || stage == 'revise') {
      final rows = _packet[stage == 'answer' ? 'questions' : 'answers'] as List;
      for (final row in rows) {
        if (row
            case {'from': final String from, 'question': final String question}
            when TeamPlan.isSeat(from) || from == 'M01') {
          lines.add(
            _line(
              stage == 'answer'
                  ? _l('$from 问', '$from asks')
                  : _l('原问题', 'Question'),
              _safe(question),
            ),
          );
          if (stage == 'revise' && row['answer'] is String) {
            lines.add(
              _line(_l('$from 答复', '$from replies'), _safe(row['answer'])),
            );
          }
        }
      }
    }
    return lines.join('\n');
  }

  String reply(String? raw) {
    if (raw == null || raw.isEmpty) return _incomplete;
    try {
      final data = TeamPlan.report(
        raw,
        revision: _packet['revision'] as String?,
      );
      if (stage == 'kickoff') return _receipt(data);
      final status = data['status'];
      final blocked = status == 'blocked' || status == 'needs_decision';
      if (_restricted || data.containsKey('patch')) {
        if (status != 'draft' && !blocked) return _incomplete;
        return '$_action · ${blocked ? _l('待确认', 'Needs clarification') : _l('草案待核对', 'Draft for review')}';
      }
      if (stage == 'answer') {
        if (blocked) {
          return _l(
            '现有资料不足，暂时无法答复。',
            'There is not enough information to answer yet.',
          );
        }
        final questions = _packet['questions'] as List;
        final answers = TeamPlan.answers(raw, {
          for (final row in questions) row['id'] as String,
        });
        return [
          for (final row in questions)
            _line(
              _l('答复', 'Answer'),
              _safe(answers[row['id']]!, markdown: true),
            ),
        ].join('\n\n');
      }
      if (data.containsKey('ask')) {
        final requests = TeamPlan.questions(
          data,
          (_packet['peers'] as List).cast<String>().toSet(),
        );
        return [
          for (final q in requests)
            _line(
              _l('拟向 ${q.to} 确认', 'Question for ${q.to}'),
              _safe(q.question, markdown: true),
            ),
        ].join('\n\n');
      }
      if (!blocked && status != 'draft') return _incomplete;
      final lines = <String>[];
      final pending = <String>{};
      for (final key in ['questions', 'unverified']) {
        for (final value in (data[key] as List? ?? const []).cast<String>()) {
          if (value.trim().isNotEmpty) {
            pending.add(_safe(value, markdown: true));
          }
        }
      }
      final title = blocked
          ? _l('暂时无法继续', 'Work is blocked')
          : _l('工作草案', 'Working draft');
      if (data['summary'] case final String summary
          when summary.trim().isNotEmpty) {
        lines.add(_line(title, _safe(summary, markdown: true)));
      } else {
        lines.add(title);
      }
      if (!blocked && data['items'] is List) {
        final job = TeamHandbook.current?.jobs[seat.substring(0, 3)];
        final fields = job?.stages[_packet['originalStage'] ?? stage]?.fields;
        for (final row in (data['items'] as List).whereType<Map>()) {
          if (fields == null) break;
          final parts = <String>{};
          for (final field in fields) {
            if (row[field] case final String value) {
              final safe = _safe(value, markdown: true);
              parts.add(zh ? _line(field, safe) : safe);
            }
          }
          if (parts.isNotEmpty) lines.add('- ${parts.join(zh ? '；' : '; ')}');
        }
      }
      if (pending.isNotEmpty) {
        lines.add(_l('\n待确认：', '\nTo confirm:'));
        lines.addAll(pending.map((line) => '- $line'));
      }
      if (data['handoff'] case final List handoff when handoff.isNotEmpty) {
        lines.add(_l('\n建议交接：', '\nProposed handoff:'));
        for (final text in handoff.cast<String>()) {
          lines.add('- ${_safe(text, markdown: true)}');
        }
      }
      return lines.join('\n');
    } on Object {
      return _incomplete;
    }
  }

  String _receipt(Map<String, dynamic> reply) {
    final receipt = _packet['receipt'] as Map;
    final blocker = reply.remove('blocker');
    final matches =
        receipt.length == 6 &&
        reply.length == receipt.length &&
        receipt['role'] == seat.substring(0, 3) &&
        receipt['meeting'] is String &&
        receipt['batch'] is String &&
        receipt['firstDelivery'] is List &&
        receipt['dependsOn'] is List &&
        receipt.entries.every(
          (e) => e.value is List
              ? listEquals(e.value as List, reply[e.key] as List)
              : e.value == reply[e.key],
        );
    final state = switch (matches ? blocker : null) {
      'none' => _l('已签收', 'Confirmed'),
      'input' => _l('已签收，缺资料', 'Confirmed, missing input'),
      'dependency' => _l('已签收，等前置', 'Confirmed, awaiting dependencies'),
      'decision' => _l('已签收，需经理决定', 'Confirmed, needs PM decision'),
      'scope' => _l('未确认，职责或首交待澄清', 'Unconfirmed, clarify scope'),
      _ => _l('未确认，回执不匹配', 'Unconfirmed, invalid receipt'),
    };
    return '$_action · $state';
  }
}
