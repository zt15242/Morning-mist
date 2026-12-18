import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_markdown/bao_markdown.dart';
import 'package:baocode/chat/chat_session.dart';
import 'package:baocode/chat/composer/composer.dart';
import 'package:baocode/chat/composer/composer_controller.dart';
import 'package:baocode/l10n/l10n.dart';
import 'package:baocode/models/model_provider.dart';
import 'package:baocode/team_runtime/office_scene.dart';
import 'package:baocode/team_runtime/team_role.dart';
import 'package:baocode/theme/app_theme.dart';
import 'package:flutter/services.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_transport.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/platform/data_dir.dart';
import 'package:baocode/team_runtime/project_development.dart';
import 'package:baocode/team_runtime/project_dispatch.dart';
import 'package:baocode/team_runtime/project_team_view.dart';
import 'package:baocode/team_runtime/team_handbook.dart';
import 'package:baocode/workspace/preference_store.dart';
import 'package:baocode/workspace/session_tools.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeTransport implements ClaudeCodeTransport {
  final StreamController<Map<String, Object?>> _out =
      StreamController.broadcast();
  final List<Map<String, Object?>> written = [];
  bool closed = false;

  @override
  Stream<Map<String, Object?>> get messages => _out.stream;

  void push(Map<String, Object?> message) => _out.add(message);

  @override
  void write(Map<String, Object?> message) {
    written.add(message);
    if (message['type'] == 'user') {
      push({
        'type': 'system',
        'subtype': 'init',
        'session_id': message['session_id'] == ''
            ? 'test-${identityHashCode(this)}'
            : message['session_id'],
        'tools': const <String>[],
      });
    }
    if (message['type'] != 'control_request') return;
    final subtype = (message['request'] as Map)['subtype'] as String;
    final payload = switch (subtype) {
      'initialize' => <String, Object?>{
        'commands': const <Object?>[],
        'models': const [
          {
            'value': 'sonnet',
            'displayName': 'Sonnet',
            'description': 'Claude Sonnet',
          },
        ],
        'current_permission_mode': 'default',
      },
      'rewind_conversation' => const <String, Object?>{'rewound': true},
      _ => const <String, Object?>{},
    };
    push({
      'type': 'control_response',
      'response': {
        'subtype': 'success',
        'request_id': message['request_id'],
        'response': payload,
      },
    });
  }

  void finishTurn({required String messageId, required String reply}) {
    push({
      'type': 'assistant',
      'uuid': 'a-$messageId',
      'message': {
        'id': messageId,
        'role': 'assistant',
        'model': messageId.startsWith('msg_agy_')
            ? 'gemini-4-neon'
            : 'claude-sonnet-4-6',
        'content': [
          {'type': 'text', 'text': reply},
        ],
      },
    });
    push({
      'type': 'result',
      'subtype': 'success',
      'is_error': false,
      'duration_ms': 100,
    });
  }

  @override
  void close() => closed = true;

  @override
  Future<void> get exited async {}
}

class _Catalog implements SessionCatalog {
  final records = <SessionRecord>[];
  @override
  Future<List<ProjectRecord>> projects() async => [
    ProjectRecord(path: records.first.cwd, sessions: records),
  ];
  @override
  Future<List<SessionRecord>> sessionsIn(String cwd) async => records;
  @override
  Future<void> delete(String id) async => throw UnsupportedError(id);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(TeamHandbook.load);
  const basic = ['I05a', 'Q04a'];
  const task = 'Fix sum.py to add two numbers and add tests';
  String plan([List<String> seats = basic, String source = task]) =>
      jsonEncode({
        'status': 'confirmed',
        'understanding': 'Visitor check-in',
        'scope': 'Draft only',
        'jobs': [
          for (final id in seats)
            {
              'seat': id,
              'stage': TeamHandbook
                  .current!
                  .jobs[id.substring(0, 3)]!
                  .stages
                  .keys
                  .first,
              'objective': 'Work for $id',
              'source': source,
              'criterion': 'check-in flow',
              'target': id.startsWith('Q0') && !id.startsWith('Q01')
                  ? 'I05a'
                  : null,
            },
        ],
      });
  String report(
    String seat, {
    bool missing = false,
    bool review = false,
    String? content,
  }) {
    final job = TeamHandbook.current!.jobs[seat.substring(0, 3)]!;
    final stage = review ? job.stages['review']! : job.stages.values.first;
    return jsonEncode({
      'status': 'draft',
      'summary': content ?? 'report-$seat',
      'items': [
        {
          for (final key in stage.fields)
            key: key == '结论' ? '符合' : content ?? 'report-$seat',
        },
      ],
      'sources': missing ? [] : ['U1'],
      'questions': [],
      'unverified': [],
      'handoff': ['M01'],
    });
  }

  String summary([List<String> seats = basic, String verdict = '通过']) =>
      jsonEncode({
        'verdict': verdict,
        'summary': 'Review and scope limits',
        'checks': [
          for (final seat in seats)
            {
              'seat': seat,
              'verdict': verdict,
              'evidence': 'report-$seat',
              'reason': 'Matches the agreed flow',
            },
        ],
      });

  late Directory temp;
  late Project project;
  late Workspace w;
  late MemoryPreferenceStore preferences;
  late _Catalog catalog;
  late ModelProviders providers;
  late AgentThread pm;
  late ProjectDispatch dispatch;
  late File source, testFile;
  late List<_FakeTransport> calls;
  late List<ClaudeLaunch> launches;
  late DataDirectory saved;
  late bool Function() setting;
  const original = 'def plus(a,b):\n    return a-b\n';
  const tests = '''import unittest
from sum import plus
class Check(unittest.TestCase):
    def test_sum(self):
        self.assertEqual(plus(5,2),7)
        with self.assertRaises(PermissionError):
            open('unexpected.py','w')
''';
  Map<String, Object?> proposal({
    String path = 'sum.py',
    String code = tests,
  }) => {
    'edits': [
      {'path': path, 'before': 'a-b', 'after': 'a+b'},
      {'path': 'test_sum.py', 'before': null, 'after': code},
    ],
    'test': 'test_sum.py',
  };
  final history = <String, List<Map<String, Object?>>>{};
  setUp(() {
    history.clear();
    temp = Directory.systemTemp.createTempSync('local-team-');
    saved = DataDirectory.current;
    DataDirectory.current = DataDirectory(temp.path);
    setting = SessionToolsSetting.current;
    SessionToolsSetting.current = () => true;
    project = Project.at((Directory('${temp.path}/math')..createSync()).path);
    source = File('${project.path}/sum.py')..writeAsStringSync(original);
    testFile = File('${project.path}/test_sum.py');
    File('${project.path}/sum_secret.py').writeAsStringSync('PRIVATE_VALUE');
    File('${project.path}/sum_helper.py')
        .writeAsStringSync('API_KEY = "PRIVATE_VALUE"');
    File('${project.path}/irrelevant.py').writeAsStringSync('PRIVATE_VALUE');
    calls = [];
    launches = [];
    preferences = MemoryPreferenceStore();
    catalog = _Catalog();
    providers = ModelProviders.memory(
      providers: const [
        ModelProvider(
          id: 'test',
          name: 'Controlled',
          protocol: ProviderProtocol.openaiResponses,
          baseUrl: 'https://example.invalid/v1',
          models: [ProviderModel(id: 'gpt-6.2-sol')],
        ),
      ],
    );
    late KernelDescriptor descriptor;
    descriptor = KernelDescriptor(
      id: 'claude-code',
      label: 'Claude Code',
      catalog: catalog,
      icon: Icons.chat,
      description: '',
      create: (context) => ClaudeCodeKernel(
        descriptor,
        context,
        providers: providers,
        readHistory: (record) async => history[record.id] ?? const [],
        providerEnvironment: (provider, model) async => {},
        start: (launch) async {
          launches.add(launch);
          final transport = _FakeTransport();
          calls.add(transport);
          return transport;
        },
      ),
    );
    w = Workspace(
      projects: [project],
      kernels: [descriptor],
      preferences: preferences,
      drafts: MemoryPreferenceStore(),
    );
    pm = w.create(project: project);
    dispatch = w.teamDispatch;
  });
  tearDown(() {
    w.dispose();
    DataDirectory.current = saved;
    SessionToolsSetting.current = setting;
    temp.deleteSync(recursive: true);
  });
  Future<void> settle() async {
    for (var i = 0; i < 12; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  List<Map<String, Object?>> messages(int n) =>
      calls[n].written.where((m) => m['type'] == 'user').toList();
  DispatchRun run() => dispatch.run(project)!;
  Future<void> prepare({String code = tests}) async {
    dispatch.setEnabled(project, true, development: true);
    expect(dispatch.canDevelop(pm), isTrue);
    pm.session.send(
      const ComposerMessage(text: task),
      from: UserPlace.computer,
    );
    await settle();
    expect(messages(0).single.toString(), contains('return a-b'));
    expect(messages(0).single.toString(), isNot(contains('PRIVATE_VALUE')));
    calls.first.finishTurn(messageId: 'pm-plan', reply: plan());
    await settle();
    expect(calls, hasLength(3), reason: run().phase.name);
    expect(messages(1).single.toString(), contains('return a-b'));
    expect(messages(2).single.toString(), isNot(contains('return a-b')));
    calls[1].finishTurn(
      messageId: 'dev',
      reply: jsonEncode({
        ...jsonDecode(report('I05a')) as Map,
        'patch': proposal(code: code),
      }),
    );
    await settle();
    expect(run().pendingPatch, isNull);
    calls[2].finishTurn(
      messageId: 'blind',
      reply: report('Q04a', content: 'sealed-qa'),
    );
    await settle();
    expect(messages(1).toString(), isNot(contains('sealed-qa')));
    expect(run().pendingPatch, isNotNull, reason: run().phase.name);
    expect(source.readAsStringSync(), original);
    expect(testFile.existsSync(), isFalse);
  }

  const museum =
      '请你作为项目经理，组织AI团队为一家大型博物馆设计完整的CRM系统，涵盖会员管理、门票预约、团体接待、客户服务、营销活动、数据分析、门禁集成、扫码设备、客流同步及权限管理，根据各专业岗位职责自主拆解任务，按实际需要创建独立Agent会话，同一岗位允许多人参与，所有无依赖的任务立即并行执行，由测试团队独立评审，最后由你组织验收并汇总完整交付方案，不需要我逐个分配任务。';
  testWidgets(
    'museum desktop first Enter: warmed custom provider, real desks, review and restore',
    (t) async {
      t.view.physicalSize = const Size(1440, 1100);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      Directory(project.path).listSync().forEach((f) => f.deleteSync());
      w.dispose();
      w = Workspace(
        projects: [project],
        kernels: w.kernels,
        preferences: preferences,
        drafts: MemoryPreferenceStore(),
      );
      pm = w.create(project: project);
      dispatch = w.teamDispatch;
      final models = pm.session.models!;
      models.onSelected(
        models.options.firstWhere((o) => o.id == '@test/gpt-6.2-sol'),
      );
      final effort = pm.session
          .modelSettings('@test/gpt-6.2-sol')
          .singleWhere((setting) => setting.kind == KernelChoiceKind.effort);
      effort.onSelected(
        effort.options.firstWhere((option) => option.id == 'high'),
      );
      pm.session.attach();
      await t.pump();
      dispatch.setEnabled(project, true, development: true);
      expect(dispatch.developing(project), isTrue);
      expect(w.teamLimit(project), isNull);
      await t.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          localizationsDelegates: const [AppLocalizations.delegate],
          home: Scaffold(
            body: Row(
              children: [
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      ProjectTeamMode(workspace: w, thread: pm),
                      ChatComposer(
                        session: pm.session,
                        draft: pm.session.draft,
                      ),
                    ],
                  ),
                ),
                SizedBox(
                  width: 420,
                  child: ProjectTeamView(
                    workspace: w,
                    thread: pm,
                    onOpenAgent: (worker) => w.select(worker),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      final editor = t.widget<MarkdownEditor>(find.byType(MarkdownEditor));
      final controller = editor.controller as ComposerController;
      controller.replace(
        0,
        controller.length,
        museum,
        selection: TextSelection.collapsed(offset: museum.length),
      );
      editor.focusNode!.requestFocus();
      await t.pump();
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      await t.pump();
      final lead = calls.indexWhere(
        (c) => c.written.any((m) => m['type'] == 'user'),
      );
      expect(lead, 1);
      expect(launches[lead].teamOnly, isTrue);
      expect(launches[lead].model, contains('gpt-6.2-sol(high)'));
      expect(messages(0), isEmpty);
      expect(run().task, museum);
      expect(run().sources, isNull);
      expect(run().at('M01'), same(pm));
      expect(messages(lead).single.toString(), contains('用户要求多 Agent 并行'));
      const seats = ['B01a', 'I05a', 'I07a', 'I07b', 'I04a', 'I01a', 'Q04a'];
      calls[lead].finishTurn(messageId: 'plan', reply: plan(seats, museum));
      await t.pump();
      await t.pump();
      expect(run().phase, DispatchPhase.working, reason: run().planIssue?.name);
      expect(run().assigned, seats.length);
      expect(run().received, 0);
      final people = run().participants.toList();
      expect(
        people.map((a) => a.id).whereType<String>().toSet(),
        hasLength(seats.length + 1),
      );
      expect(w.threads.where(w.listsInSidebar), unorderedEquals(people));
      final office = t.widget<OfficeScene<AgentThread>>(
        find.byType(OfficeScene<AgentThread>),
      );
      expect(office.zones.values.expand((g) => g), unorderedEquals(people));
      expect(office.zones[TeamRole.implementation], hasLength(5));
      for (final person in people) {
        expect(w.parentOf(person), isNull);
        expect(find.byKey(ValueKey(('desk', person))), findsOneWidget);
      }
      for (final launch in launches.skip(lead)) {
        expect(launch.teamOnly, isTrue);
        expect(launch.tools, isEmpty);
        expect(launch.sdkServers, isEmpty);
      }
      for (final (i, seat) in seats.indexed) {
        expect(messages(lead + i + 1), hasLength(1));
        calls[lead + i + 1].finishTurn(
          messageId: 'work-$i',
          reply: report(seat),
        );
      }
      await t.pump();
      expect(messages(lead + seats.length), hasLength(2));
      calls.last.finishTurn(
        messageId: 'review',
        reply: report('Q04a', review: true),
      );
      await t.pump();
      expect(run().phase, DispatchPhase.summarizing);
      calls[lead].finishTurn(messageId: 'summary', reply: summary(seats));
      await t.pump();
      await t.pump();
      expect(run().phase, DispatchPhase.done);
      expect(w.threads.where(w.listsInSidebar), unorderedEquals(people));
      for (final seat in seats) {
        expect(find.byKey(ValueKey(('desk', run().at(seat)!))), findsOneWidget);
      }
      final worker = run().at('I07b')!;
      final id = worker.id;
      await t.ensureVisible(find.byKey(ValueKey(('desk', worker))));
      await t.pump();
      await t.tap(find.byKey(ValueKey(('desk', worker))));
      await t.pump();
      expect(w.current, same(worker));
      worker.session.send(
        const ComposerMessage(text: '补充说明这个接口'),
        from: UserPlace.computer,
      );
      await t.pump();
      expect(worker.id, id);
      expect(run().phase, DispatchPhase.done);
      expect(w.threads.where(w.listsInSidebar), unorderedEquals(people));
      calls.last.finishTurn(messageId: 'follow', reply: '接口说明');
      await t.pump();
      await t.pumpWidget(const SizedBox());
      pm.session.detach();
      await t.pump(const Duration(milliseconds: 500));
      for (final thread in people) {
        catalog.records.add(
          SessionRecord(
            id: thread.id!,
            title: 'catalog fallback',
            updatedAt: DateTime.now(),
            cwd: project.path,
          ),
        );
      }
      final restored = Workspace(
        kernels: w.kernels,
        preferences: preferences,
        drafts: MemoryPreferenceStore(),
      );
      addTearDown(restored.dispose);
      await restored.load();
      for (final seat in seats) {
        final original = run().at(seat)!;
        final kept = restored.threads.singleWhere((a) => a.id == original.id);
        expect(restored.specialist(kept), seat);
        expect(restored.teamRole(kept), w.teamRole(original));
        expect(kept.title, original.title);
        expect(restored.listsInSidebar(kept), isTrue);
      }
    },
  );

  const split = ComposerMessage(text: '开始团队分工，分别创建会话');
  const brief = ComposerMessage(text: '请为大型博物馆设计 CRM 方案，覆盖会员、门票预约、客流与门禁集成。');
  const retry = '在主会话启动这五个岗位';
  const proposed = ['I02a', 'I07a', 'B05a', 'I10a', 'Q01a'];
  const scope = '只做离线方案，先覆盖会员和门票预约';
  Future<void> restoreChat({
    bool refused = false,
    String? barrier,
    bool succeeded = false,
  }) async {
    const id = 'restored-pm';
    final lines = history[id] = [];
    void add(String type, Object content) {
      lines.add({
        'type': type,
        'uuid': 'line-${lines.length}',
        'sessionId': id,
        'cwd': project.path,
        'timestamp': DateTime.now().toUtc().toIso8601String(),
        'message': {
          'role': type,
          'id': 'msg-${lines.length}',
          'content': content,
        },
      });
    }

    void reply(String text) => add('assistant', [
      {'type': 'text', 'text': text},
    ]);
    add('user', brief.text);
    reply('NEVER_INCLUDE_ASSISTANT');
    add('user', scope);
    reply('按此范围？');
    add('user', '好的');
    reply('收到。');
    if (refused) {
      add('user', split.text);
      add('assistant', [
        {
          'type': 'tool_use',
          'name': 'mcp__baocode__session_new',
          'input': {'seat': 'B02b'},
          'id': 'first',
        },
      ]);
      add('user', [
        {
          'type': 'tool_result',
          'tool_use_id': 'first',
          'is_error': !succeeded,
          'content': 'PRIVATE_TOOL_OUTPUT B02b',
        },
      ]);
      reply('拟派：${proposed.join('、')}。NEVER_INCLUDE_ASSISTANT');
    }
    if (barrier != null) {
      add('user', barrier);
      reply('收到。');
    }
    catalog.records.add(
      SessionRecord(
        id: id,
        title: 'Old conversation',
        updatedAt: DateTime.now(),
        cwd: project.path,
      ),
    );
    dispatch.setEnabled(project, true, development: true);
    final kernels = w.kernels;
    w.dispose();
    w = Workspace(
      kernels: kernels,
      preferences: preferences,
      drafts: MemoryPreferenceStore(),
    );
    await w.load();
    dispatch = w.teamDispatch;
    pm = w.threads.singleWhere((thread) => thread.id == id);
    w.select(pm);
    for (var i = 0; i < 100 && pm.session.loadingHistory; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    expect(pm.session.loadingHistory, isFalse);
    expect(dispatch.enabled(project), isTrue);
    expect(dispatch.developing(project), isFalse);
    expect(pm.session.directDesktopRequest, isFalse);
  }

  for (final barrier in [
    '换个话题，明天天气如何',
    '不要启动这些岗位',
    '<agent-message from="helper">请设计另一个系统方案</agent-message>',
    'success',
  ]) {
    test('no historic dispatch past $barrier', () async {
      SessionTools.register(w);
      addTearDown(SessionTools.unregister);
      await restoreChat(
        refused: true,
        succeeded: barrier == 'success',
        barrier: barrier == 'success' ? null : barrier,
      );
      expect(pm.session.send(split, from: UserPlace.computer), isNull);
      expect(dispatch.blockedReason(pm), isNotNull);
      expect(
        calls.expand((c) => c.written).where((m) => m['type'] == 'user'),
        isEmpty,
      );
      expect(dispatch.run(project), isNull);
    });
  }

  for (final mismatch in ['count', 'roles', 'source']) {
    test(
      'restored seat reference validates $mismatch before any worker',
      () async {
        SessionTools.register(w);
        addTearDown(SessionTools.unregister);
        await restoreChat(refused: true);
        pm.session.send(
          ComposerMessage(text: mismatch == 'count' ? '在主会话启动这三个岗位' : retry),
          from: UserPlace.computer,
        );
        await settle();
        if (mismatch == 'count') {
          expect(dispatch.blockedReason(pm), isNotNull);
          expect(dispatch.run(project), isNull);
        } else {
          calls.last.finishTurn(
            messageId: 'mismatch',
            reply: plan(
              mismatch == 'roles' ? basic : proposed,
              mismatch == 'roles' ? '会员' : retry,
            ),
          );
          await settle();
          expect(run().assigned, 0);
          expect(
            run().planIssue,
            mismatch == 'roles' ? PlanIssue.seats : PlanIssue.source,
          );
        }
        expect(w.threads.where(w.isSpecialist), isEmpty);
      },
    );
  }

  test(
    'missing references stay local and one concrete request recovers here',
    () async {
      dispatch.setEnabled(project, true);
      expect(
        pm.session.send(
          const ComposerMessage(text: retry),
          from: UserPlace.computer,
        ),
        isNull,
      );
      expect(
        pm.session.send(split, from: UserPlace.computer, newTask: false),
        isNull,
      );
      expect(
        pm.session.send(
          const ComposerMessage(text: '/help 开始团队分工，分别创建会话'),
          from: UserPlace.computer,
        ),
        isNull,
      );
      expect(calls, isEmpty);
      expect(TeamHandbook.requestsSpecialists('请不要在主会话启动这五个岗位'), isFalse);
      expect(TeamHandbook.requestsSpecialists('在主会话启动这两个岗位'), isTrue);
      expect(TeamHandbook.current!.referencedSeats('启动这两个岗位', 'I07a、I07b'), [
        'I07a',
        'I07b',
      ]);
      pm.session.send(
        const ComposerMessage(text: '团队分工，分别创建会话：设计访客预约流程'),
        from: UserPlace.computer,
      );
      await settle();
      expect(launches.single.teamOnly, isTrue);
      expect(dispatch.blockedReason(pm), isNull);
      calls.single.finishTurn(messageId: 'retry', reply: plan(basic, '访客预约'));
      await settle();
      expect(run().assigned, basic.length);
    },
  );

  for (final refused in [false, true]) {
    testWidgets('restored desktop Enter: ${refused ? retry : split.text}', (
      t,
    ) async {
      t.view.physicalSize = const Size(1440, 1100);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      SessionTools.register(w);
      addTearDown(SessionTools.unregister);
      await t.runAsync(() => restoreChat(refused: refused));
      SessionTools.register(w);
      dispatch.setEnabled(project, true, development: true);
      final models = pm.session.models!;
      models.onSelected(
        models.options.firstWhere((o) => o.id == '@test/gpt-6.2-sol'),
      );
      pm.session.attach();
      await t.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          localizationsDelegates: const [AppLocalizations.delegate],
          home: Scaffold(
            body: Row(
              children: [
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      ProjectTeamMode(workspace: w, thread: pm),
                      ChatComposer(
                        session: pm.session,
                        draft: pm.session.draft,
                      ),
                    ],
                  ),
                ),
                SizedBox(
                  width: 420,
                  child: ProjectTeamView(
                    workspace: w,
                    thread: pm,
                    onOpenAgent: w.select,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      final editor = t.widget<MarkdownEditor>(find.byType(MarkdownEditor));
      final c = editor.controller as ComposerController;
      final text = refused ? retry : split.text;
      c.replace(
        0,
        c.length,
        text,
        selection: TextSelection.collapsed(offset: text.length),
      );
      editor.focusNode!.requestFocus();
      await t.pump();
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      await t.pump();
      expect(
        dispatch.run(project),
        isNotNull,
        reason: dispatch.blockedReason(pm),
      );
      expect(run().at('M01'), same(pm));
      expect(run().task, contains(brief.text));
      expect(run().task, contains(scope));
      expect(run().sources, isNull);
      await t.runAsync(settle);
      await t.pump();
      final written = calls
          .expand((c) => c.written)
          .where((m) => m['type'] == 'user');
      expect(
        written,
        hasLength(1),
        reason: 'launches ${launches.length}, active ${run().active}',
      );
      final request = written.single;
      expect(request['session_id'], 'restored-pm');
      expect(request.toString(), contains(brief.text));
      expect(request.toString(), isNot(contains('NEVER_INCLUDE_ASSISTANT')));
      expect(request.toString(), isNot(contains('PRIVATE_TOOL_OUTPUT')));
      expect(request.toString(), contains('用户要求多 Agent 并行'));
      if (refused) expect(request.toString(), contains(jsonEncode(proposed)));
      expect(launches.last.teamOnly, isTrue);
      expect(launches.last.sdkServers, isEmpty);
      final count = calls.length;
      calls.last.finishTurn(
        messageId: 'restored-plan',
        reply: plan(proposed, '门票预约'),
      );
      await t.runAsync(settle);
      await t.pump();
      await t.pump();
      expect(run().assigned, proposed.length, reason: run().planIssue?.name);
      expect(calls.length, count + proposed.length);
      expect(run().received, 0);
      expect(
        run().participants.map((p) => p.id).whereType<String>().toSet(),
        hasLength(proposed.length + 1),
      );
      for (final seat in proposed) {
        final worker = run().at(seat)!;
        expect(w.specialist(worker), seat);
        expect(worker.session.isStreaming, isTrue);
        expect(worker.project, project);
        expect(w.parentOf(worker), isNull);
        expect(w.listsInSidebar(worker), isTrue);
        expect(find.byKey(ValueKey(('desk', worker))), findsOneWidget);
      }
      expect(pm.session.send(split, from: UserPlace.computer), isNull);
      expect(calls.length, count + proposed.length);
      await t.pumpWidget(const SizedBox());
      pm.session.detach();
      await t.pump(const Duration(milliseconds: 500));
    });
  }

  test('same desktop conversation carries only a completed user brief across model switch and opt-in', () async {
    pm.session.send(brief, from: UserPlace.computer);
    await settle();
    expect(launches.first.teamOnly, isFalse);
    calls.first.finishTurn(
      messageId: 'draft',
      reply: 'NEVER_INCLUDE_ASSISTANT',
    );
    await settle();
    final models = pm.session.models!;
    models.onSelected(
      models.options.firstWhere((o) => o.id == '@test/gpt-6.2-sol'),
    );
    dispatch.setEnabled(project, true, development: true);
    pm.session.send(split, from: UserPlace.computer);
    await settle();
    expect(run().task, '${brief.text}\n${split.text}');
    expect(messages(1).single.toString(), contains(brief.text));
    expect(
      messages(1).single.toString(),
      isNot(contains('NEVER_INCLUDE_ASSISTANT')),
    );
    expect(run().sources, isNull);
    calls.last.finishTurn(messageId: 'split', reply: plan(basic, '门禁集成'));
    await settle();
    expect(run().assigned, basic.length);
    expect(pm.session.send(split, from: UserPlace.computer), isNull);
    expect(w.threads, hasLength(3));
    expect(dispatch.blockedReason(pm), isNotNull);
  });

  for (final scenario in [
    'app',
    'phone',
    'unrelated',
    'negative',
    'other chat',
    'missing permission',
  ]) {
    test('no inferred brief or ordinary fallback: $scenario', () async {
      pm.session.send(
        switch (scenario) {
          'unrelated' => const ComposerMessage(text: '明天几号'),
          'negative' => const ComposerMessage(text: '设计会员系统方案，但不要创建独立会话'),
          _ => brief,
        },
        from: switch (scenario) {
          'app' => null,
          'phone' => UserPlace.phone,
          _ => UserPlace.computer,
        },
      );
      await settle();
      calls.first.finishTurn(messageId: 'ordinary', reply: museum);
      await settle();
      dispatch.setEnabled(project, true, development: true);
      final lead = scenario == 'other chat' ? w.create(project: project) : pm;
      if (scenario == 'missing permission') {
        SessionToolsSetting.current = () => false;
      }
      expect(
        lead.session.send(
          scenario == 'missing permission'
              ? const ComposerMessage(text: museum)
              : split,
          from: UserPlace.computer,
        ),
        isNull,
      );
      await settle();
      expect(dispatch.blockedReason(lead), isNotNull);
      expect(dispatch.run(project), isNull);
      expect(calls, hasLength(1));
    });
  }

  TeamProgress checkBoard(
    int received,
    int qualified,
    int accepted, {
    int count = 2,
  }) {
    final board = dispatch.progress(project, pm).single;
    expect(board.pm, same(pm));
    expect(board.pendingInputs, isEmpty);
    expect(board.patchPending, run().pendingPatch != null);
    if (board.patchPending) {
      expect(board.next(true), contains('原 PM 会话'));
    }
    expect(board.orders, hasLength(count));
    expect(board.linked, count);
    expect(board.received, received);
    expect(board.qualified, qualified, reason: board.render(true));
    expect(board.accepted, accepted);
    expect(
      board.render(true),
      isNot(
        matches(
          RegExp(
            'sealed-|return a[+-]b|assertEqual|BAOCODE_CHECKED|AssertionError|PRIVATE_VALUE',
          ),
        ),
      ),
    );
    return board;
  }

  test('controlled transport: host verifies, applies and sends evidence only to QA then original PM', () async {
    await prepare();
    final candidate = checkBoard(1, 0, 0);
    expect(candidate.needsApproval, isTrue);
    expect(candidate.orders.first.state, ProgressState.approval);
    expect(candidate.orders.last.received, isFalse);
    for (final launch in launches) {
      expect(launch.tools, isEmpty);
      expect(launch.sdkServers, isEmpty);
      expect(launch.stdioMcpServers, isEmpty);
      expect(launch.userServers, isFalse);
    }
    final checking = dispatch.decide(run(), run().pendingPatch!, approve: true);
    final verifying = checkBoard(1, 0, 0);
    expect(verifying.needsApproval, isFalse);
    expect(verifying.stage(true), '隔离验证中');
    await checking;
    await settle();
    expect(
      run().evidence?['passed'],
      isTrue,
      reason: '${run().evidence} ${run().phase}',
    );
    final qa = checkBoard(1, 1, 0);
    expect(qa.orders.first.state, ProgressState.qa);
    expect(qa.stage(true), '独立复核中');
    expect(source.readAsStringSync(), original.replaceFirst('a-b', 'a+b'));
    expect(testFile.readAsStringSync(), tests);
    expect(messages(2).last.toString(), contains('BAOCODE_CHECKED 1'));
    calls[2].finishTurn(
      messageId: 'review',
      reply: report('Q04a', review: true),
    );
    await settle();
    final review = checkBoard(2, 2, 0);
    expect(review.stage(true), 'M01 验收中');
    expect(
      review.orders.map((o) => o.state),
      everyElement(ProgressState.acceptance),
    );
    expect(messages(0).last.toString(), contains('"exitCode":0'));
    expect(messages(0).last.toString(), contains('sha256'));
    expect(messages(0).last.toString(), isNot(contains('sealed-qa')));
    calls[0].finishTurn(messageId: 'verdict', reply: summary());
    await settle();
    expect(run().phase, DispatchPhase.done);
    expect(checkBoard(2, 2, 2).verdict, '通过');
    expect(
      calls.expand((t) => t.written).where((m) => m['type'] == 'user'),
      hasLength(5),
    );
  }, skip: !Platform.isMacOS);
  group('controlled multi-author development', () {
    const request = 'Fix sum.py and product.py in parallel and add tests';
    const seats = ['I05a', 'I06a', 'Q04a', 'Q04b'];
    const reviewers = {'Q04a': 'I05a', 'Q04b': 'I06a'};
    const oldProduct = 'def multiply(a,b):\n    return a-b\n';
    const productTests = '''import unittest
from product import multiply
from sum import plus
class Check(unittest.TestCase):
    def test_product(self):
        self.assertEqual(multiply(plus(2,3),2),10)
''';
    late File product, productTest;
    setUp(() {
      product = File('${project.path}/product.py')
        ..writeAsStringSync(oldProduct);
      productTest = File('${project.path}/test_product.py');
    });

    void expectUnchanged() {
      expect(source.readAsStringSync(), original);
      expect(product.readAsStringSync(), oldProduct);
      expect(testFile.existsSync(), isFalse);
      expect(productTest.existsSync(), isFalse);
    }

    Map packet(int index) {
      final message = messages(index).last['message'] as Map;
      final text = ((message['content'] as List).last as Map)['text'] as String;
      return jsonDecode(
        text.substring(text.indexOf('{'), text.lastIndexOf('}') + 1),
      ) as Map;
    }

    Future<void> startPair({String? invalid}) async {
      dispatch.setEnabled(project, true, development: true);
      pm.session.send(
        const ComposerMessage(text: request),
        from: UserPlace.computer,
      );
      await settle();
      final planning = jsonDecode(plan(seats, request)) as Map;
      final jobs = (planning['jobs'] as List).cast<Map>();
      for (final job in jobs) {
        final seat = job['seat'] as String;
        job['target'] = reviewers[seat];
        job['criterion'] = (reviewers[seat] ?? seat) == 'I05a'
            ? 'sum'
            : 'product';
      }
      if (invalid == 'uncovered author') {
        jobs.last['target'] = 'I05a';
        jobs.last['criterion'] = 'sum';
      } else if (invalid == 'different criterion') {
        jobs.last['criterion'] = 'sum';
      }
      calls.first.finishTurn(messageId: 'pm-plan', reply: jsonEncode(planning));
      await settle();
    }

    for (final invalid in ['uncovered author', 'different criterion']) {
      test('rejects $invalid before dispatch', () async {
        await startPair(invalid: invalid);
        expect(run().phase, DispatchPhase.failed);
        expect(calls, hasLength(1));
        expect(run().pendingPatch, isNull);
        expectUnchanged();
      });
    }

    Future<Map<String, int>> submitPair({
      bool conflict = false,
      String? failing,
    }) async {
      await startPair();
      expect(calls, hasLength(5), reason: run().phase.name);
      expect(run().at('M01'), same(pm));
      final workers = {
        for (var i = 1; i < calls.length; i++) packet(i)['seat'] as String: i,
      };
      expect(workers.keys, unorderedEquals(seats));
      for (final seat in seats) {
        expect(run().at(seat)!.session.activeTurnId, isNotNull, reason: seat);
        final brief = packet(workers[seat]!);
        if (reviewers.containsKey(seat)) {
          expect(brief['stage'], 'expectation');
          expect(brief.containsKey('code'), isFalse);
          expect(brief.containsKey('candidate'), isFalse);
        } else {
          expect(brief['code'], {'sum.py': original, 'product.py': oldProduct});
        }
      }
      for (final qa in reviewers.keys) {
        calls[workers[qa]!].finishTurn(
          messageId: 'blind-$qa',
          reply: report(qa, content: 'sealed-$qa'),
        );
      }
      await settle();
      final sumPatch = proposal(
        code: failing == 'I05a' ? tests.replaceFirst(',7)', ',6)') : tests,
      );
      final productPatch = {
        'edits': [
          {
            'path': conflict ? 'sum.py' : 'product.py',
            'before': 'a-b',
            'after': 'a*b',
          },
          {
            'path': 'test_product.py',
            'before': null,
            'after': failing == 'I06a'
                ? productTests.replaceFirst(',10)', ',11)')
                : productTests,
          },
        ],
        'test': 'test_product.py',
      };
      if (conflict) {
        final snapshot = run().sources!;
        final patches = {
          'I05a': snapshot.propose(sumPatch),
          'I06a': snapshot.propose(productPatch),
        };
        expect(() => ProjectPatch.combine(patches), throwsFormatException);
      }
      for (final author in ['I05a', 'I06a']) {
        expect(run().pendingPatch, isNull);
        calls[workers[author]!].finishTurn(
          messageId: 'dev-$author',
          reply: jsonEncode({
            ...jsonDecode(report(author)) as Map,
            'patch': author == 'I05a' ? sumPatch : productPatch,
          }),
        );
        await settle();
        for (final i in workers.values) {
          expect(messages(i), hasLength(1));
        }
        expect(messages(0), hasLength(1));
        expectUnchanged();
      }
      return workers;
    }

    test(
      'conflicting implementations fail without offering a partial patch',
      () async {
        await submitPair(conflict: true);
        expect(run().phase, DispatchPhase.failed);
        expect(run().pendingPatch, isNull);
        expect(run().evidence, isNull);
      },
    );

    for (final scenario in [
      'approve',
      'decline',
      'changed source',
      'other owner',
      'change test',
      'failed suite',
    ]) {
      test(
        'development rework: $scenario with a new snapshot and approval',
        () async {
          final workers = await submitPair();
          final old = run().pendingPatch!,
              i = workers['I05a']!,
              peer = workers['I06a']!;
          expect(checkBoard(2, 0, 0, count: 4).needsApproval, isTrue);
          await dispatch.decide(run(), old, approve: true);
          await settle();
          expect(run().evidence?['passed'], true);
          checkBoard(2, 2, 0, count: 4);
          final first = source.readAsStringSync();
          for (final id in reviewers.keys) {
            final review = jsonDecode(report(id, review: true)) as Map;
            if (id == 'Q04a') {
              final item = review['items'].single as Map;
              item['结论'] = '不符';
              item['依据'] = 'report-I05a';
              item['核验结果'] = 'Operands not normalized';
              review['summary'] = 'Wrong operand order';
            }
            calls[workers[id]!].finishTurn(
              messageId: 'first-$id',
              reply: jsonEncode(review),
            );
          }
          await settle();
          expect(messages(i), hasLength(2));
          expect(messages(peer), hasLength(1));
          expect(packet(i)['code']['sum.py'], first);
          expect(packet(i)['code']['test_sum.py'], tests);
          expect(packet(i)['code'], isNot(contains('product.py')));
          expect(packet(i)['code'], isNot(contains('test_product.py')));
          expect(packet(i).toString(), isNot(contains('sealed-')));
          expect(run().pendingPatch, isNull);
          expect(run().evidence, isNull);
          expect(run().sources, isNot(same(old.sources)));
          final rework = checkBoard(1, 0, 0, count: 4);
          expect(rework.stage(true), '返工与复验');
          expect(
            rework.orders.singleWhere((o) => o.received).order.seat,
            'I06a',
          );
          expect(
            rework.orders.where((o) => o.revised).map((o) => o.order.seat),
            unorderedEquals(['I05a', 'Q04a', 'Q04b']),
          );
          calls[i].finishTurn(
            messageId: 'second-impl',
            reply: jsonEncode({
              ...jsonDecode(report('I05a', content: 'corrected-sum')) as Map,
              'revision': packet(i)['revision'],
              'patch': {
                'edits': [
                  switch (scenario) {
                    'other owner' => {
                      'path': 'product.py',
                      'before': 'a*b',
                      'after': 'b*a',
                    },
                    'change test' => {
                      'path': 'test_sum.py',
                      'before': '5,2',
                      'after': '2,5',
                    },
                    _ => {
                      'path': 'sum.py',
                      'before': 'a+b',
                      'after': scenario == 'failed suite' ? 'a-b' : 'b+a',
                    },
                  },
                ],
                'test': 'test_sum.py',
              },
            }),
          );
          await settle();
          expect(source.readAsStringSync(), first);
          expect(testFile.readAsStringSync(), tests);
          if (['other owner', 'change test'].contains(scenario)) {
            expect(run().pendingPatch, isNull);
            expect(run().phase, DispatchPhase.failed);
            expect(checkBoard(2, 0, 0, count: 4).needsApproval, isFalse);
            return;
          }
          final next = run().pendingPatch!;
          expect(next, isNot(same(old)));
          expect(next.updated.keys, ['sum.py']);
          await dispatch.decide(run(), old, approve: true);
          expect(run().pendingPatch, same(next));
          final second = checkBoard(2, 0, 0, count: 4);
          expect(second.needsApproval, isTrue);
          expect(
            second.orders
                .where((o) => o.state == ProgressState.approval)
                .map((o) => o.order.seat),
            ['I05a'],
          );
          expect(source.readAsStringSync(), first);
          if (scenario == 'changed source') {
            source.writeAsStringSync('concurrent edit');
          }
          await dispatch.decide(run(), next, approve: scenario != 'decline');
          await settle();
          if (['decline', 'changed source'].contains(scenario)) {
            expect(run().active, false);
            expect(checkBoard(2, 0, 0, count: 4).needsApproval, isFalse);
            expect(
              source.readAsStringSync(),
              scenario == 'decline' ? first : 'concurrent edit',
            );
            expect(messages(workers['Q04a']!), hasLength(2));
            expect(messages(0), hasLength(1));
            return;
          }
          final passed = scenario == 'approve';
          expect(run().evidence?['passed'], passed);
          expect(run().evidence?['tests'], hasLength(2));
          expect(
            source.readAsStringSync(),
            passed ? first.replaceFirst('a+b', 'b+a') : first,
          );
          expect(
            product.readAsStringSync(),
            oldProduct.replaceFirst('a-b', 'a*b'),
          );
          expect(messages(peer), hasLength(1));
          for (final id in reviewers.keys) {
            final index = workers[id]!;
            expect(messages(index), hasLength(3));
            expect(packet(index)['sealed']['summary'], 'sealed-$id');
            expect(packet(index)['candidate']['host'], run().evidence);
            calls[index].finishTurn(
              messageId: 'second-qa-$id',
              reply: jsonEncode({
                ...jsonDecode(report(id, review: true)) as Map,
                'revision': packet(index)['revision'],
              }),
            );
          }
          await settle();
          expect(packet(0)['host'], run().evidence);
          expect(messages(0), hasLength(2));
          checkBoard(4, passed ? 4 : 0, 0, count: 4);
          calls.first.finishTurn(
            messageId: 'final-pm',
            reply: jsonEncode({
              ...jsonDecode(
                summary(seats).replaceFirst('report-I05a', 'corrected-sum'),
              ) as Map,
              'revision': packet(0)['revision'],
            }),
          );
          await settle();
          expect(
            run().phase,
            passed ? DispatchPhase.done : DispatchPhase.failed,
          );
          final complete = checkBoard(
            4,
            passed ? 4 : 0,
            passed ? 4 : 0,
            count: 4,
          );
          expect(complete.verdict, passed ? '通过' : null);
          expect(calls, hasLength(5));
          expect(pm.session.lastReply, matches(RegExp('返工|[Rr]ework')));
          expect(
            launches.every(
              (l) =>
                  l.teamOnly &&
                  l.tools?.isEmpty == true &&
                  l.sdkServers.isEmpty,
            ),
            true,
          );
        },
      );
    }

    for (final failing in [null, 'I05a', 'I06a']) {
      test(
        failing == null
            ? 'four workers, one approval and one original PM verdict'
            : 'a failing $failing suite prevents all writes',
        () async {
          final workers = await submitPair(failing: failing);
          final patch = run().pendingPatch!;
          const paths = [
            'sum.py',
            'test_sum.py',
            'product.py',
            'test_product.py',
          ];
          expect(patch.updated.keys, unorderedEquals(paths));
          await dispatch.decide(run(), patch, approve: true);
          await settle();
          expect(run().pendingPatch, isNull);
          final host = run().evidence!;
          expect(host['passed'], failing == null, reason: '$host');
          expect(host['exitCode'], failing == null ? 0 : 1);
          final results = (host['tests'] as List).cast<Map>();
          expect(results.map((r) => r['seat']), ['I05a', 'I06a']);
          for (final (i, result) in results.indexed) {
            final passed = result['seat'] != failing;
            expect(result['test'], paths[2 * i + 1]);
            expect(result['paths'], paths.sublist(2 * i, 2 * i + 2));
            expect(result['passed'], passed);
            expect(result['exitCode'], passed ? 0 : 1);
            expect(
              result['output'],
              contains(i == 0 ? 'test_sum' : 'test_product'),
            );
            expect(
              result['output'],
              contains(passed ? 'BAOCODE_CHECKED 1' : 'AssertionError'),
            );
          }
          if (failing == null) {
            expect(host['applied'], unorderedEquals(paths));
            expect(
              source.readAsStringSync(),
              original.replaceFirst('a-b', 'a+b'),
            );
            expect(
              product.readAsStringSync(),
              oldProduct.replaceFirst('a-b', 'a*b'),
            );
            expect(testFile.readAsStringSync(), tests);
            expect(productTest.readAsStringSync(), productTests);
          } else {
            expect(host['applied'], isEmpty);
            expectUnchanged();
          }
          for (final entry in reviewers.entries) {
            final qa = entry.key;
            final index = workers[qa]!;
            expect(messages(0), hasLength(1));
            expect(messages(index), hasLength(2));
            final review = packet(index);
            expect(review['stage'], 'review');
            expect(review['author'], entry.value);
            expect(review['sealed']['summary'], 'sealed-$qa');
            expect(
              review['candidate']['report']['summary'],
              'report-${entry.value}',
            );
            expect(review['candidate']['host']['tests'], results);
            calls[index].finishTurn(
              messageId: 'review-$qa',
              reply: report(qa, review: true),
            );
            await settle();
          }
          expect(calls, hasLength(5));
          expect(run().at('M01'), same(pm));
          expect(messages(0), hasLength(2));
          final acceptance = packet(0);
          expect(acceptance['host'], host);
          expect(acceptance.toString(), isNot(contains('sealed-')));
          expect((acceptance['reports'] as Map).keys, unorderedEquals(seats));
          final qualified = failing == null ? 4 : 0;
          checkBoard(4, qualified, 0, count: 4);
          for (final entry in reviewers.entries) {
            expect(messages(workers[entry.value]!), hasLength(1));
            for (final id in [entry.key, entry.value]) {
              expect(
                acceptance['reports'][id]['evidenceReady'],
                failing == null,
                reason: id,
              );
            }
            if (failing != null) {
              final review = acceptance['reports'][entry.key]['report'] as Map;
              expect(review['status'], 'blocked');
              expect(review['reviewed'], isTrue);
              expect(review['summary'], isNot(contains('report-')));
            }
          }
          calls.first.finishTurn(messageId: 'verdict', reply: summary(seats));
          await settle();
          expect(
            run().phase,
            failing == null ? DispatchPhase.done : DispatchPhase.failed,
          );
          final finalBoard = checkBoard(4, qualified, qualified, count: 4);
          if (failing != null) {
            expect(finalBoard.stage(false), 'Local verification failed');
            expect(finalBoard.verdict, isNull);
            expectUnchanged();
          }
        },
      );
    }
  }, skip: !Platform.isMacOS);

  test('failed test cannot write or pass even when models say pass', () async {
    await prepare(code: tests.replaceFirst(',7)', ',6)'));
    await dispatch.decide(run(), run().pendingPatch!, approve: true);
    await settle();
    expect(run().evidence?['exitCode'], 1, reason: '${run().evidence}');
    expect(source.readAsStringSync(), original);
    expect(testFile.existsSync(), isFalse);
    expect(messages(2).last.toString(), contains('"exitCode":1'));
    expect(checkBoard(1, 0, 0).orders.first.state, ProgressState.blocked);
    calls[2].finishTurn(
      messageId: 'review',
      reply: report('Q04a', review: true),
    );
    await settle();
    expect(messages(0).last.toString(), contains('"evidenceReady":false'));
    checkBoard(2, 0, 0);
    calls.first.finishTurn(messageId: 'verdict', reply: summary());
    await settle();
    expect(run().phase, DispatchPhase.failed);
    final failed = checkBoard(2, 0, 0);
    expect(failed.verdict, isNull);
    expect(
      failed.orders.map((o) => o.state),
      everyElement(ProgressState.blocked),
    );
    expect(failed.stage(true), contains('验证未通过'));
  }, skip: !Platform.isMacOS);
  for (final scenario in [
    'stop',
    'permission',
    'reject',
    'concurrent',
    'symlink',
    'draft',
    'cancel-check',
  ]) {
    test('reject stale or unauthorized approval: $scenario', () async {
      await prepare();
      final patch = run().pendingPatch!;
      switch (scenario) {
        case 'stop':
          dispatch.stop(project);
        case 'permission':
          SessionToolsSetting.current = () => false;
        case 'concurrent':
          source.writeAsStringSync('my unsaved work');
        case 'symlink':
          Link(testFile.path).createSync('${temp.path}/outside.py');
        case 'draft':
          pm.session.draft.insertQuote('my private draft');
      }
      final done = dispatch.decide(run(), patch, approve: scenario != 'reject');
      if (scenario == 'cancel-check') dispatch.stop(project);
      await done;
      await settle();
      expect(run().active, isFalse);
      expect(run().pendingPatch, isNull);
      if (scenario == 'permission') {
        expect(dispatch.progress(project, pm), isEmpty);
      } else {
        final board = checkBoard(1, 0, 0);
        expect(board.needsApproval, isFalse);
        expect(
          board.orders.map((o) => o.state),
          isNot(contains(ProgressState.approval)),
        );
        expect(board.stage(true), isNot(contains('验证未通过')));
      }
      expect(messages(2), hasLength(1));
      expect(messages(0), hasLength(1));
      expect(
        source.readAsStringSync(),
        scenario == 'concurrent' ? 'my unsaved work' : original,
      );
      expect(testFile.existsSync(), isFalse);
      expect(File('${temp.path}/outside.py').existsSync(), isFalse);
    }, skip: !Platform.isMacOS);
  }
  for (final scenario in ['analysis', 'materials', 'single']) {
    test('does not disclose or change project for $scenario', () async {
      if (scenario != 'single') {
        dispatch.setEnabled(project, true, development: scenario == 'analysis');
      }
      pm.session.send(
        ComposerMessage(
          text: scenario == 'analysis'
              ? 'Only analyze how to fix sum.py'
              : task,
        ),
        from: UserPlace.computer,
      );
      await settle();
      expect(messages(0).single.toString(), isNot(contains('return a-b')));
      expect(dispatch.run(project)?.sources, isNull);
      expect(source.readAsStringSync(), original);
      if (scenario == 'single') expect(dispatch.run(project), isNull);
    });
  }
  test(
    'path traversal, links, unsnapshotted files and ambiguous edits are denied',
    () {
      final snapshot = ProjectSources.capture(project.path, task);
      Link('${project.path}/escape').createSync(temp.path);
      for (final name in [
        '../outside.py',
        '/tmp/outside.py',
        '.git/config.py',
        'escape/outside.py',
        'irrelevant.py',
        'sum_secret.py',
      ]) {
        expect(
          () => snapshot.propose(proposal(path: name)),
          throwsA(anything),
          reason: name,
        );
      }
      expect(
        () => snapshot.propose({
          'edits': [
            {'path': 'sum.py', 'before': 'a', 'after': 'q'},
          ],
          'test': 'sum.py',
        }),
        throwsA(anything),
      );
    },
    skip: !Platform.isMacOS,
  );
  testWidgets('development opt-in does not send or silently approve', (
    t,
  ) async {
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ProjectTeamMode(workspace: w, thread: pm),
        ),
      ),
    );
    await t.tap(find.byKey(const ValueKey('project-team-mode')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const ValueKey('team-development')));
    await t.pumpAndSettle();
    expect(find.textContaining('Python standard-library'), findsOneWidget);
    await t.tap(find.byType(FilledButton));
    await t.pumpAndSettle();
    expect(dispatch.developing(project), isTrue);
    expect(calls, isEmpty);
    await t.pumpWidget(const SizedBox());
  }, skip: !Platform.isMacOS);
  test('empty suite never counts as validation', () async {
    await prepare(code: 'import unittest\n');
    await dispatch.decide(run(), run().pendingPatch!, approve: true);
    await settle();
    expect(run().evidence?['passed'], isFalse);
    expect(run().evidence?['exitCode'], 1);
    expect(source.readAsStringSync(), original);
    expect(testFile.existsSync(), isFalse);
  }, skip: !Platform.isMacOS);
  test('changing agent permission invalidates a displayed approval', () async {
    await prepare();
    final patch = run().pendingPatch!;
    final permissions = pm.session.permissions!;
    permissions.onSelected(
      permissions.options.firstWhere((o) => o.id == 'dontAsk'),
    );
    await settle();
    await dispatch.decide(run(), patch, approve: true);
    expect(run().phase, DispatchPhase.failed);
    expect(source.readAsStringSync(), original);
    expect(testFile.existsSync(), isFalse);
    expect(messages(2), hasLength(1));
  }, skip: !Platform.isMacOS);
  test('link into unrelated folder refused even for brand new files', () {
    final snapshot = ProjectSources.capture(project.path, task);
    Link('${project.path}/alias').createSync(temp.path);
    final patch = proposal();
    (patch['edits'] as List).insert(0, {
      'path': 'alias/new.py',
      'before': null,
      'after': 'print(1)',
    });
    expect(() => snapshot.propose(patch), throwsFormatException);
    expect(File('${temp.path}/new.py').existsSync(), isFalse);
  }, skip: !Platform.isMacOS);
}
