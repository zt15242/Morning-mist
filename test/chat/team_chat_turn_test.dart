import 'dart:convert';

import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/chat/chat_session.dart';
import 'package:baocode/chat/team_chat_turn.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_translator.dart';
import 'package:baocode/kernel/kernel_event.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/kernel/mock/mock_kernels.dart';
import 'package:baocode/kernel/transcript.dart';
import 'package:flutter_test/flutter_test.dart';

const _note =
    '<system-reminder>这是一次独立的团队任务。仅处理当前分工。\n[baocode-team:batch]</system-reminder>';
const _en =
    '<system-reminder>This is a self-contained team assignment. Do only your part.\n[baocode-team:batch]</system-reminder>';
const _job = {
  'seat': 'I03a',
  'stage': 'candidate',
  'objective': '设计入口核验、放行与异常处理流程',
  'criterion': '覆盖预约与异常放行',
  'reviewer': 'M01',
  'sources': {'U1': '原始资料不要展示'},
};
const _report = {
  'status': 'blocked',
  'summary': '缺少入口管理规则',
  'items': [],
  'sources': ['U1'],
  'questions': ['允许现场预约吗？'],
  'unverified': ['允许现场预约吗？', '异常放行由谁审批？'],
  'handoff': [],
};
String _envelope(String text) =>
    '<agent-message from="M01" session="original">$text</agent-message>';

class _Controlled with KernelEventSource implements AgentKernel {
  @override
  final descriptor = MockKernels.claudeCode;
  @override
  String? get sessionId => 'employee';
  @override
  KernelHealth get health => KernelHealth.ready;
  @override
  Future<void> get stopped async {}
  @override
  void restart() => fail('No restart');
  @override
  void release() {}
  @override
  void prepare() => fail('No runtime');
  @override
  void dispose() => closeEvents();
  @override
  void cancel() {}
  @override
  void answer(String requestId, InteractionAnswer answer) => fail('No tools');
  late KernelTurn request;
  @override
  void send(KernelTurn turn) {
    request = turn;
    final agent = ClaudeTranslator.agentMessage(turn.text);
    emit(TurnStarted(nextSeq, turn.id));
    emit(
      ItemUpserted(
        nextSeq,
        turn.id,
        UserMessageItem(
          text: agent?.text ?? turn.text,
          fromAgent: agent?.from,
          fromSession: agent?.session,
        ),
      ),
    );
  }
}

ChatSession _chat(_Controlled kernel) {
  final descriptor = KernelDescriptor(
    id: kernel.descriptor.id,
    label: 'Controlled',
    icon: kernel.descriptor.icon,
    description: 'No runtime',
    create: (_) => kernel,
  );
  final chat = ChatSession(
    kernel: descriptor,
    kernels: [descriptor],
    historyCount: 0,
  );
  addTearDown(chat.dispose);
  return chat;
}

String _visible(ChatItem item) => switch (item) {
  UserMessageItem(:final text) ||
  AssistantTextItem(:final text) ||
  ThinkingItem(:final text) ||
  NoticeItem(:final text) => text,
  LiveStatusItem(:final label) => label,
  _ => '',
};

Map<String, Object?> _prompt(String id, String text, {String? note = _note}) =>
    {
      'type': 'user',
      'uuid': id,
      'sessionId': 'employee',
      'cwd': '/controlled',
      'message': {
        'role': 'user',
        'content': [
          if (note != null) {'type': 'text', 'text': note},
          {'type': 'text', 'text': text},
        ],
      },
    };
Map<String, Object?> _response(String id, String text) => {
  'type': 'assistant',
  'uuid': id,
  'message': {
    'role': 'assistant',
    'stop_reason': 'end_turn',
    'content': [
      {'type': 'thinking', 'thinking': 'Grouping lines by fives'},
      {'type': 'text', 'phase': 'commentary', 'text': 'I will now format JSON'},
      {'type': 'text', 'text': text},
    ],
  },
};
Transcript _replay(
  List<Map<String, Object?>> rows, {
  String? parent = 'original',
}) {
  final transcript = Transcript();
  var seq = 0;
  final t = ClaudeTranslator(emit: transcript.apply, nextSeq: () => ++seq)
    ..replaying = true
    ..prepareReplayKernels(
      rows,
      sessionId: 'employee',
      cwd: '/controlled',
      teamParent: parent,
    );
  for (final row in rows) {
    t.translate(row);
  }
  t.endReplay();
  return transcript;
}

void main() {
  test('M01 shows the same business gap live and after reopening without publishing a route', () {
    const note =
        '<system-reminder>这是一次独立的团队任务。仅处理当前分工。\nM01 · 项目阻塞协调。核对未决事项。\n[baocode-team:batch]</system-reminder>';
    const question = '闸机离线时如何核验？';
    const route = '{"routes":[{"id":"private-turn:0","to":"I07a"}]}';
    final body = jsonEncode({
      'stage': 'coordinate',
      'roles': {'I03a': '流程顾问', 'I07a': '集成顾问'},
      'blockers': [
        {
          'seat': 'I03a',
          'gaps': [
            {'id': 'private-turn:0', 'question': question},
          ],
          'peers': ['I07a'],
        },
      ],
    });
    final envelope = '<agent-message from="AI 团队">$body</agent-message>';
    final kernel = _Controlled();
    final chat = _chat(kernel);
    final id = chat.send(
      ComposerMessage(text: envelope),
      teamReview: true,
      notes: [note],
    )!;
    kernel.emit(
      ItemUpserted(
        kernel.nextSeq,
        'thinking',
        const ThinkingItem(text: 'Internal draft', tokens: 3),
      ),
    );
    kernel.emit(
      ItemUpserted(
        kernel.nextSeq,
        'draft',
        const AssistantTextItem(route, finalReply: true),
      ),
    );
    expect(chat.itemCount, 2);
    expect(chat.itemAt(1), isA<LiveStatusItem>());
    expect(_visible(chat.itemAt(1)), 'M01 正在处理…');
    final prompt = _visible(chat.itemAt(0));
    expect(prompt, contains('I03a：$question'));
    expect(
      prompt,
      isNot(matches(RegExp(r'private-turn|I07a|\{|Internal draft'))),
    );
    kernel.emit(TurnEnded(kernel.nextSeq, id));
    expect(chat.lastOutcome, (id: id, text: route));
    expect(chat.itemCount, 1);
    final rows = [_prompt(id, envelope, note: note), _response('reply', route)];
    final history = _replay(rows, parent: null);
    expect(history.length, 1);
    expect(_visible(history.itemAt(0)), prompt);
    expect(history.turnMessage(id)!.text, body);
    expect((history.liveItems.last.$2 as AssistantTextItem).raw, route);
    final ordinary = _replay([_prompt(id, envelope), rows.last], parent: null);
    expect(_visible(ordinary.itemAt(0)), body);
    expect(_visible(ordinary.itemAt(ordinary.length - 1)), route);
  });

  final packet = jsonEncode(_job);
  final raw = jsonEncode(_report);
  test('a failed or stopped employee turn cannot publish a late draft', () {
    final kernel = _Controlled();
    final chat = _chat(kernel);
    for (final stop in [false, true]) {
      final id = chat.send(
        ComposerMessage(text: packet),
        teamOnly: true,
        notes: [_en],
      )!;
      if (stop) chat.stop();
      kernel.emit(
        ItemUpserted(
          kernel.nextSeq,
          'a-$id',
          AssistantTextItem(raw, finalReply: true),
        ),
      );
      kernel.emit(TurnEnded(kernel.nextSeq, id, failed: !stop));
      expect(chat.lastOutcome, (id: id, text: null));
      expect(chat.lastReply, stop ? isNull : contains('No complete'));
    }
  });

  test(
    'ordinary M01 text and direct user JSON never grant an employee view',
    () {
      final kernel = _Controlled();
      final chat = _chat(kernel);
      final id = chat.send(
        ComposerMessage(text: _envelope(packet)),
        notes: [_note],
      )!;
      kernel.emit(ItemUpserted(kernel.nextSeq, 'a', AssistantTextItem(raw)));
      kernel.emit(TurnEnded(kernel.nextSeq, id));
      expect(_visible(chat.itemAt(0)), packet);
      expect(chat.lastReply, raw);
      chat.desktopTaskNote = (_) => _note;
      final pm = chat.send(
        ComposerMessage(text: packet),
        from: UserPlace.computer,
      )!;
      kernel.emit(
        ItemUpserted(
          kernel.nextSeq,
          'plan',
          const AssistantTextItem('PM draft'),
        ),
      );
      kernel.emit(TurnEnded(kernel.nextSeq, pm));
      expect(_visible(chat.itemAt(2)), packet);
      expect(chat.presentTeamReply(pm, 'PM decision'), isTrue);
      expect(chat.lastReply, 'PM decision');
    },
  );
  test(
    'streamed M01 assignment has no raw frame and preserves the real outcome',
    () {
      final kernel = _Controlled();
      final chat = _chat(kernel);
      final frames = <String>[];
      chat.addListener(() {
        frames.add(
          List.generate(
            chat.itemCount,
            (i) => _visible(chat.itemAt(i)),
          ).join('\n'),
        );
      });
      final id = chat.send(
        ComposerMessage(text: _envelope(packet)),
        teamOnly: true,
        notes: [_note],
      )!;
      expect(kernel.request.text, _envelope(packet));
      expect(chat.activeRequest?.text, packet);
      expect((chat.itemAt(0) as UserMessageItem).fromSession, 'original');
      kernel.emit(
        ItemUpserted(
          kernel.nextSeq,
          'thinking',
          const ThinkingItem(text: '', tokens: 0),
          streaming: true,
        ),
      );
      kernel.emit(
        TextDelta(kernel.nextSeq, 'thinking', 0, 'Grouping lines by fives'),
      );
      kernel.emit(
        ItemUpserted(
          kernel.nextSeq,
          'c',
          const AssistantTextItem('I will now format JSON'),
        ),
      );
      kernel.emit(
        ItemUpserted(
          kernel.nextSeq,
          'a',
          const AssistantTextItem(''),
          streaming: true,
        ),
      );
      kernel.emit(TextDelta(kernel.nextSeq, 'a', 0, raw.substring(0, 20)));
      kernel.emit(
        ItemCompleted(
          kernel.nextSeq,
          'a',
          item: AssistantTextItem(raw, finalReply: true),
        ),
      );
      expect(chat.lastReply, isNull);
      expect(chat.itemAt(1), isA<LiveStatusItem>());
      expect(_visible(chat.itemAt(1)), contains('I03a'));
      kernel.emit(
        TurnEnded(kernel.nextSeq, id, worked: const Duration(seconds: 4)),
      );
      expect(chat.lastOutcome, (id: id, text: raw));
      expect(chat.itemCount, 2);
      expect(
        (chat.itemAt(0) as UserMessageItem).worked,
        const Duration(seconds: 4),
      );
      expect(frames.last, contains('设计入口核验、放行与异常处理流程'));
      expect(frames.last, contains('覆盖预约与异常放行'));
      expect(chat.lastReply, contains('待确认'));
      expect(chat.lastReply, contains('缺少入口管理规则'));
      expect(chat.lastReply, contains('异常放行由谁审批？'));
      expect('允许现场预约吗？'.allMatches(chat.lastReply!), hasLength(1));
      expect(
        frames.join(),
        isNot(matches(RegExp(r'\{|Grouping|format JSON|原始资料|已发问|已交付|已提问'))),
      );
      final ordinary = chat.send(
        ComposerMessage(text: packet),
        from: UserPlace.computer,
      )!;
      kernel.emit(
        ItemUpserted(kernel.nextSeq, 'ordinary', AssistantTextItem(raw)),
      );
      kernel.emit(TurnEnded(kernel.nextSeq, ordinary));
      expect(_visible(chat.itemAt(2)), packet);
      expect(chat.lastReply, raw);
    },
  );

  test(
    'recorded assignment, prepended history and rewind retain exact raw blocks',
    () {
      final rows = [_prompt('p', _envelope(packet)), _response('a', raw)];
      final t = _replay(rows);
      expect(t.length, 2);
      expect(t.lastOutcome, isNull);
      expect(t.presentTeamReply('p', 'forged'), isFalse);
      expect(_visible(t.itemAt(0)), contains('验收条件'));
      expect(_visible(t.itemAt(1)), contains('异常放行由谁审批？'));
      expect((t.liveItems.last.$2 as AssistantTextItem).raw, raw);
      expect(t.turnMessage('p')!.text, packet);
      final prepended = Transcript()
        ..apply(const ItemUpserted(1, 'new', UserMessageItem(text: 'ordinary')))
        ..apply(HistoryPrepended(2, t.liveItems.toList()));
      expect(prepended.prepended, 2);
      expect(prepended.indexOf('new'), 2);
      expect(_visible(prepended.itemAt(1)), _visible(t.itemAt(1)));
      prepended.apply(const Rewound(3, itemId: 'p'));
      expect(prepended.length, 0);
      prepended.apply(ItemUpserted(4, 'p', UserMessageItem(text: packet)));
      expect(_visible(prepended.itemAt(0)), packet);
      expect(
        rows,
        equals([_prompt('p', _envelope(packet)), _response('a', raw)]),
      );
    },
  );

  test('neither JSON nor an M01 envelope nor the wrong original PM proves replay origin', () {
    for (final row in [
      _prompt('x', packet),
      _prompt('x', _envelope(packet), note: null),
      _prompt(
        'x',
        _envelope(packet),
        note: '<system-reminder>Hi\n[baocode-team:batch]</system-reminder>',
      ),
      {..._prompt('x', _envelope(packet)), 'cwd': '/other'},
      {
        ..._prompt('x', _envelope(packet)),
        'origin': {'kind': 'other'},
      },
    ]) {
      final t = _replay([row, _response('r', raw)]);
      expect(_visible(t.itemAt(0)), packet);
      expect(_visible(t.itemAt(1)), 'Grouping lines by fives');
      expect(_visible(t.itemAt(t.length - 1)), raw);
    }
    final t = _replay([_prompt('x', _envelope(packet))], parent: 'other');
    expect(_visible(t.itemAt(0)), packet);
    final mixed = _replay([
      _prompt('p', _envelope(packet)),
      _response('a', raw),
      _prompt('p2', _envelope(packet), note: null),
      _response('a2', raw),
    ]);
    expect(_visible(mixed.itemAt(1)), contains('待确认'));
    expect(_visible(mixed.itemAt(2)), packet);
    expect(_visible(mixed.itemAt(3)), 'Grouping lines by fives');
    expect(_visible(mixed.itemAt(mixed.length - 1)), raw);
  });

  test('questions, answers, revisions, handoffs and rework are tentative and scoped', () {
    final work = TeamChatTurn.parse(
      jsonEncode({
        ..._job,
        'peers': ['B01a'],
        'inputs': {
          'B03b': {'summary': 'not public'},
        },
      }),
      note: _en,
    )!;
    expect(work.prompt, contains('Input from B03b'));
    expect(work.prompt, isNot(contains('not public')));
    const ask = '{"ask":[{"to":"B01a","question":"Which gate?"}]}';
    expect(work.reply(ask), contains('Question for B01a: Which gate?'));
    expect(
      work.reply(ask.replaceAll('B01a', 'B02a')),
      isNot(contains('Which gate?')),
    );
    final answer = TeamChatTurn.parse(
      '{"stage":"answer","seat":"B01a","questions":[{"id":"private-id","from":"I03a","question":"Which gate?"}]}',
      note: _en,
    )!;
    expect(answer.prompt, contains('I03a asks: Which gate?'));
    expect(
      answer.reply(
        '{"answers":[{"id":"private-id","answer":"East entrance"}]}',
      ),
      'Answer: East entrance',
    );
    expect(
      answer.reply('{"answers":[{"id":"other","answer":"Wrong answer"}]}'),
      isNot(contains('Wrong answer')),
    );
    final revise = TeamChatTurn.parse(
      '{"stage":"revise","seat":"I03a","answers":[{"id":"private-id","from":"B01a","question":"Which gate?","answer":"East entrance"}]}',
      note: _en,
    )!;
    expect(revise.prompt, contains('B01a replies: East entrance'));
    expect(revise.prompt, isNot(contains('private-id')));
    final rework = TeamChatTurn.parse(
      jsonEncode({
        ..._job,
        'stage': 'rework',
        'revision': 'private-id',
        'corrections': ['补充异常处理'],
      }),
      note: _note,
    )!;
    expect(rework.prompt, contains('补充异常处理'));
    expect(rework.reply(raw), isNot(contains('入口管理规则')));
    expect(
      rework.reply(
        jsonEncode({
          ..._report,
          'revision': 'private-id',
          'handoff': ['交给业务核对'],
        }),
      ),
      contains('建议交接'),
    );
  });

  test(
    'restricted turns, malformed results and unsafe strings stay private',
    () {
      for (final additions in [
        {'stage': 'review', 'seat': 'Q02a', 'sealed': 'hidden'},
        {'stage': 'expectation', 'seat': 'Q02a'},
        {
          'code': {'main.py': 'hidden'},
        },
      ]) {
        final turn = TeamChatTurn.parse(
          jsonEncode({..._job, ...additions, 'objective': 'hidden'}),
        )!;
        expect(turn.prompt, isNot(contains('hidden')));
        expect(turn.reply(raw), isNot(contains('入口管理规则')));
        expect(
          turn.reply('model commentary {"private":"hidden"}'),
          isNot(contains('hidden')),
        );
      }
      final turn = TeamChatTurn.parse(packet)!;
      final response = turn.reply(
        jsonEncode({
          ..._report,
          'summary': 'password=hidden',
          'questions': ['{"status":"hidden"}'],
          'unverified': ['https://example.test/hidden', '可以人工核验吗？'],
        }),
      );
      expect(response, isNot(contains('hidden')));
      expect(response, contains('可以人工核验吗？'));
    },
  );

  test('kickoff checks the exact receipt and displays no model prose', () {
    const receipt = {
      'batch': 'batch',
      'meeting': 'mid',
      'seat': 'I03a',
      'role': 'I03',
      'dependsOn': ['B01a'],
      'firstDelivery': ['流程'],
    };
    final invite = jsonEncode({
      'stage': 'kickoff',
      'objective': '设计流程',
      'receipt': receipt,
    });
    const note =
        '<system-reminder>原项目经理 M01 主持项目启动会。\n[baocode-kickoff:batch]</system-reminder>';
    final turn = TeamChatTurn.recorded(invite, note, 'original')!;
    expect(turn.prompt, contains('项目启动会'));
    expect(
      turn.reply(jsonEncode({...receipt, 'blocker': 'decision'})),
      contains('需经理决定'),
    );
    expect(
      turn.reply(
        jsonEncode({...receipt, 'meeting': 'other', 'blocker': 'none'}),
      ),
      contains('未确认'),
    );
    expect(
      turn.reply(
        jsonEncode({...receipt, 'blocker': 'none', 'private': 'hidden'}),
      ),
      isNot(contains('hidden')),
    );
    final kernel = _Controlled();
    final chat = _chat(kernel);
    final id = chat.send(
      ComposerMessage(text: _envelope(invite)),
      teamReview: true,
      notes: [note],
    )!;
    kernel.emit(
      ItemUpserted(kernel.nextSeq, 'a', const AssistantTextItem('private')),
    );
    kernel.emit(TurnEnded(kernel.nextSeq, id));
    expect(chat.lastReply, isNull);
    expect(chat.presentTeamReply(id, '项目启动会 · 未确认'), isTrue);
    expect(chat.itemCount, 2);
    expect(chat.lastReply, '项目启动会 · 未确认');
  });
}
