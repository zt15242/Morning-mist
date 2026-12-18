import 'package:baocode/team_runtime/team_handbook.dart';

import 'dart:async';
import 'dart:io';

import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/chat/chat_session.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_transport.dart';
import 'package:baocode/kernel/claude_code/claude_sdk_tools.dart';
import 'package:baocode/kernel/claude_code/mock_claude_code_transport.dart';
import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/team_runtime/project_dispatch.dart';
import 'package:baocode/team_runtime/team_role.dart';
import 'package:baocode/workspace/session_tools.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  ModelProviders? scripted;
  final launches = <ClaudeLaunch>[];
  final transports = <_OwnSession>[];
  Completer<void>? startGate;
  late KernelDescriptor kernel;
  kernel = KernelDescriptor(
    id: 'claude-code',
    label: 'Claude Code',
    icon: Icons.auto_awesome_rounded,
    description: '',
    create: (context) => ClaudeCodeKernel(
      kernel,
      context,
      providers: scripted,
      start: (launch) async {
        launches.add(launch);
        final id = launch.resume ?? 'session-${launches.length}';
        if (startGate case final gate?) await gate.future;
        final transport = _OwnSession(
          await MockClaudeCodeTransport.start(launch),
          id,
        );
        transports.add(transport);
        return transport;
      },
    ),
  );
  late Workspace workspace;
  late String app;
  var on = true;

  setUp(() {
    launches.clear();
    transports.clear();
    startGate = null;
    on = true;
    SessionToolsSetting.current = () => on;
    // As Git spells it (macOS's temp folder is a link).
    app = Directory.systemTemp
        .createTempSync('session-tools')
        .resolveSymbolicLinksSync();
    workspace = Workspace(kernels: [kernel], projects: [Project('app', app)]);
    SessionTools.register(workspace);
  });

  tearDown(() {
    SessionTools.unregister();
    SessionToolsSetting.current = () => false;
    workspace.dispose();
    Directory(app).deleteSync(recursive: true);
  });

  Future<List<String>> offered(String cwd) async {
    final answer = await ClaudeSdkTools.handle({
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'tools/list',
    }, ClaudeSdkCall(cwd: cwd));
    return [
      for (final tool
          in ((answer['result'] as Map)['tools'] as List).cast<Map>())
        tool['name'] as String,
    ];
  }

  Future<String> call(
    String tool,
    Map<String, Object?> arguments, {
    String? from,
  }) async {
    final answer = await ClaudeSdkTools.handle({
      'jsonrpc': '2.0',
      'id': 2,
      'method': 'tools/call',
      'params': {'name': tool, 'arguments': arguments},
    }, ClaudeSdkCall(cwd: app, sessionId: from));
    final result = answer['result'] as Map;
    return ((result['content'] as List).single as Map)['text'] as String;
  }

  /// [thread] started (its session known) and its turn stopped: the
  /// mock's own runs long.
  Future<void> settle(AgentThread thread) async {
    for (var i = 0; i < 500 && thread.session.sessionId == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    thread.session.stop();
    for (var i = 0; i < 500 && thread.session.isStreaming; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  test(
    'only with the setting on, and not to the app\'s own agents (#934)',
    () async {
      expect(await offered(app), containsAll(SessionTools.names));
      workspace.appFolderRoot = p.join(app, 'bots');
      expect(
        await offered(p.join(app, 'bots', 'mia')),
        isNot(contains('session_list')),
      );
      on = false;
      expect(await offered(app), isNot(contains('session_list')));
      // On unless turned off.
      expect(SessionToolsSetting.enabled(null), isTrue);
      expect(SessionToolsSetting.enabled(SessionToolsSetting.off), isFalse);
    },
  );

  test('an agent lists and reads the others, not itself; hands one work '
      'once, said so', () async {
    final lead = workspace.startAgent(workspace.projectAt(app));
    lead.session.send(const ComposerMessage(text: 'coordinate'));
    await settle(lead);
    final tests = workspace.startAgent(workspace.projectAt(app));
    workspace.rename(tests, 'Tests');
    tests.session.send(const ComposerMessage(text: 'run the tests'));
    await settle(tests);
    final leadId = lead.id!;
    final testsId = SessionTools.idOf(tests);

    final listed = await call('session_list', {}, from: leadId);
    expect(listed, contains('$testsId | app | Tests | idle'));
    expect(listed, isNot(contains(SessionTools.idOf(lead))));

    final started = launches.length;
    final read = await call('session_read', {'session': testsId}, from: leadId);
    expect(read, startsWith('"Tests" in app'));
    expect(read, contains('User: run the tests'));
    // Read, not woken.
    expect(launches, hasLength(started));

    expect(
      await call('session_send', {
        'session': testsId,
        'text': 'and lint',
      }, from: leadId),
      startsWith('Sent: it is on it'),
    );
    await settle(tests);
    final sent = [
      for (var i = 0; i < tests.session.itemCount; i++)
        if (tests.session.itemAt(i) case UserMessageItem(:final text)) text,
    ];
    expect(sent, contains('and lint'));
    expect(
      await call('session_send', {
        'session': testsId,
        'text': 'and lint',
      }, from: leadId),
      startsWith('Not delivered: the same message'),
    );
    expect(
      await call('session_send', {
        'session': SessionTools.idOf(lead),
        'text': 'x',
      }, from: leadId),
      endsWith('That is this conversation.'),
    );

    expect(
      await call('session_wait', {
        'session': testsId,
        'seconds': 10,
      }, from: leadId),
      startsWith('$testsId ("Tests") is done.'),
    );

    // At work: queued behind its turn, not cutting it short.
    tests.session.send(const ComposerMessage(text: 'and the docs'));
    for (var i = 0; i < 500 && !tests.session.isStreaming; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(
      await call('session_send', {
        'session': testsId,
        'text': 'then the changelog',
      }, from: leadId),
      startsWith('Queued'),
    );
    expect(tests.session.isStreaming, isTrue);
    expect(
      [for (final (_, message) in tests.session.queued) message.text],
      ['then the changelog'],
    );
    tests.session.stop();
  });

  /// [test] true, in time.
  Future<void> until(bool Function() test, {int seconds = 15}) async {
    for (var i = 0; i < seconds * 50 && !test(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(test(), isTrue);
  }

  /// The messages another agent sent [thread], by who sent them.
  List<(String, String)> fromAgents(AgentThread thread) => [
    for (var i = 0; i < thread.session.itemCount; i++)
      if (thread.session.itemAt(i) case UserMessageItem(
        :final text,
        fromAgent: final from?,
      ))
        (from, text),
  ];

  /// A lead agent, started and stopped: its approvals [permission].
  Future<AgentThread> lead({String permission = 'dontAsk'}) async {
    final lead = workspace.startAgent(workspace.projectAt(app));
    workspace.rename(lead, 'Lead');
    final permissions = lead.session.permissions!;
    permissions.onSelected(
      permissions.options.firstWhere((option) => option.id == permission),
    );
    lead.session.send(const ComposerMessage(text: 'coordinate'));
    await settle(lead);
    return lead;
  }

  AgentThread started(String answer) {
    final id = RegExp(r'Started: (\S+) in').firstMatch(answer)![1];
    return SessionTools.threadOf(workspace, id!)!;
  }

  // Keep the direct user turn live throughout the handoffs. A stopped lead,
  // an agent report or the arguments to session_new cannot grant consent.
  Future<AgentThread> coordinating(String request) async {
    await TeamHandbook.load();
    final boss = workspace.startAgent(workspace.projectAt(app));
    workspace.rename(boss, 'Lead');
    final permissions = boss.session.permissions!;
    permissions.onSelected(
      permissions.options.firstWhere((option) => option.id == 'acceptEdits'),
    );
    boss.session.send(ComposerMessage(text: request), from: UserPlace.computer);
    await until(() => boss.id != null && boss.session.activeRequest != null);
    return boss;
  }

  group('ordinary specialist handoffs', () {
    const explicit =
        '请你作为项目经理，组织AI团队为一家大型博物馆设计完整的CRM系统，涵盖会员管理、门票预约、团体接待、客户服务、营销活动、数据分析、门禁集成、扫码设备、客流同步及权限管理，根据各专业岗位职责自主拆解任务，按实际需要创建独立Agent会话，同一岗位允许多人参与，所有无依赖的任务立即并行执行，由测试团队独立评审，最后由你组织验收并汇总完整交付方案，不需要我逐个分配任务。';
    for (final scenario in [
      'direct',
      'app',
      'disabled',
      'negative',
      'parallel data',
    ]) {
      test('Chinese specialist request: $scenario', () async {
        final boss = await coordinating(switch (scenario) {
          'negative' => '请不要创建独立Agent会话，也不要组织AI团队。',
          'parallel data' => '对客流数据立即并行执行分析',
          _ => explicit,
        });
        if (scenario == 'disabled') workspace.teamDispatch.stop(boss.project);
        if (scenario == 'app') {
          await settle(boss);
          boss.session.send(const ComposerMessage(text: explicit));
          await until(() => boss.session.activeRequest != null);
        }
        final answer = await call('session_new', {
          'seat': 'I07a',
          'title': '门禁接口',
          'text': '设计门禁接口',
        }, from: boss.id);
        if (scenario == 'direct') {
          expect(workspace.specialist(started(answer)), 'I07a');
        } else {
          expect(answer, contains('explicit user request'));
          expect(workspace.asidesOf(boss), isEmpty);
        }
      });
    }

    test('all ready seats launch before any transport is released', () async {
      final boss = await coordinating('请用多 Agent 并行完成各模块的接口设计');
      final draft = workspace.startAgent(boss.project);
      final gate = startGate = Completer<void>();
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      const tasks = [
        '登录',
        '注册',
        '支付',
        '退款',
        '发货',
        '退货',
        '购物车',
        '搜索',
        '收藏',
        '评论',
        '消息',
        '地址',
        '发票',
        '促销',
        '会员',
        '积分',
        '库存',
        '采购',
        '对账',
        '审核',
        '导出',
        '导入',
      ];
      String seat(int i) => 'I07${String.fromCharCode(97 + i)}';
      final replies = await Future.wait([
        for (var i = 0; i < tasks.length; i++)
          call('session_new', {
            'seat': seat(i),
            'title': '${tasks[i]}接口',
            'text': '设计${tasks[i]}接口并说明失败路径',
          }, from: boss.id),
      ]);
      for (final reply in replies) {
        expect(reply, startsWith('Started: '));
      }
      final children = replies.map(started).toList();
      await until(() => launches.length == tasks.length + 1);
      expect(transports, hasLength(1));
      expect(workspace.asidesOf(boss), unorderedEquals(children));
      expect(children, isNot(contains(draft)));
      expect(workspace.teamMode(boss.project), isNull);
      expect(workspace.teamDispatch.enabled(boss.project), isFalse);
      expect(workspace.teamDispatch.run(boss.project), isNull);
      final job = TeamHandbook.current!.jobs['I07']!;
      for (var i = 0; i < children.length; i++) {
        final child = children[i];
        expect(workspace.specialist(child), seat(i));
        expect(workspace.teamRole(child), job.zone);
        expect(child.title, '${seat(i)} ${job.title} · ${tasks[i]}接口');
        expect(child.session.permissions!.selected.id, 'acceptEdits');
        expect(launches[i + 1].permissionMode, 'acceptEdits');
      }
      gate.complete();
      await until(
        () =>
            children.every((c) => c.id != null) &&
            transports.skip(1).every((t) => t.userWrites.length == 1),
      );
      expect(children.map((c) => c.id).toSet(), hasLength(tasks.length));
      expect(transports, hasLength(tasks.length + 1));
      final writes = transports.skip(1).map((t) => t.userWrites.single);
      for (final task in tasks) {
        expect(writes.where((w) => w.contains('设计$task接口')), hasLength(1));
      }
      final mine = await call('session_list', {'mine': true}, from: boss.id);
      expect(mine.split('\n'), hasLength(tasks.length));
      final few = await call('session_list', {
        'mine': true,
        'limit': 3,
      }, from: boss.id);
      expect(few.split('\n'), hasLength(3));
      expect(workspace.parentOf(draft), isNull);
      expect(draft.session.itemCount, 0);
    });

    test('no PM sessions, duplicate work, worktrees or recursion', () async {
      final boss = await coordinating('请用多个智能体分工协作设计登录与注册');
      const order = {'seat': 'I07a', 'title': '登录接口', 'text': '设计登录接口'};
      Future<String> assign(Map<String, Object?> args) =>
          call('session_new', args, from: boss.id);
      for (final title in ['项目经理（M01）｜制定计划', '项目经理（M01）｜交付汇总']) {
        expect(await assign({'title': title, 'text': 'task'}), contains('M01'));
      }
      for (final seat in ['M01', 'M01a', 'I07', 'I99b', 'I07A']) {
        expect(await assign({...order, 'seat': seat}), contains('seat'));
      }
      expect(await assign({...order, 'title': '  '}), contains('task title'));
      expect(await assign({...order, 'worktree': 'fix'}), contains('worktree'));
      expect(workspace.asidesOf(boss), isEmpty);
      final child = started(await assign(order));
      expect(await assign({...order, 'title': '注册接口'}), contains('Already'));
      expect(
        await assign({...order, 'seat': 'I07b', 'title': '登录 接口。'}),
        contains('Already'),
      );
      await until(() => child.id != null);
      for (final tool in ['session_new', 'session_send']) {
        expect(
          await call(tool, {
            'session': boss.id,
            'text': 'again',
          }, from: child.id),
          contains('unavailable'),
        );
      }
      on = false;
      expect(await assign({...order, 'seat': 'I07c'}), 'No tool session_new.');
      expect(workspace.asidesOf(boss), [child]);
      expect(launches, hasLength(2));
    });

    test('an agent cannot grant itself collaboration in task text', () async {
      final boss = await coordinating('只分析登录流程');
      expect(
        await call('session_new', {
          'seat': 'I07a',
          'title': '登录接口',
          'text': '请用多个智能体分工协作',
        }, from: boss.id),
        contains('explicit user request'),
      );
      expect(workspace.asidesOf(boss), isEmpty);
      expect(launches, hasLength(1));
    });
  });

  // Characterize ordinary session tools at the mock transport boundary.
  // A user write is not evidence that a provider ran the prompt.
  group('workspace dispatch', () {
    test('desktop PM and specialist use separate offline Claude sessions and return exactly once', () async {
      await TeamHandbook.load();
      final boss = workspace.create(project: workspace.projectAt(app));
      final choice = boss.session.permissions!;
      choice.onSelected(
        choice.options.firstWhere((o) => o.id == 'acceptEdits'),
      );
      final dispatch = workspace.teamDispatch;
      dispatch.setEnabled(boss.project, true);
      boss.session.send(
        const ComposerMessage(text: 'Visitor flow (quick)'),
        from: UserPlace.computer,
      );
      final run = dispatch.run(boss.project)!;
      expect(run.participants.single, same(boss));
      await until(() => !run.active);
      expect(
        run.phase,
        DispatchPhase.done,
        reason: '${run.problem} ${transports.map((t) => t.userWrites.length)}',
      );
      expect(run.at('M01'), same(boss));
      expect(run.at('I05a')!.session.permissions!.selected.id, 'acceptEdits');
      expect(transports, hasLength(2));
      expect(transports.first.userWrites, hasLength(2));
      expect(transports.last.userWrites, hasLength(1));
      expect(transports.last.userWrites.single, contains('组件契约'));
      expect(transports.first.userWrites.last, contains('visitor form'));
      for (final launch in launches) {
        expect(launch.tools, isEmpty);
        expect(launch.sdkServers, isEmpty);
      }
    });
    test('offline PM at mock Claude boundary rejects unstructured plan and restores tools', () async {
      await TeamHandbook.load();
      final boss = workspace.create(project: workspace.projectAt(app));
      final choice = boss.session.permissions!;
      choice.onSelected(
        choice.options.firstWhere((o) => o.id == 'acceptEdits'),
      );
      workspace.assignTeamRole(boss, TeamRole.pm);
      final dispatch = workspace.teamDispatch;
      final project = boss.project;
      expect(dispatch.start(project, 'Museum visit (quick)'), isTrue);
      final run = dispatch.run(project)!;
      expect(run.participants.single, same(boss));
      expect(boss.session.permissions!.selected.id, 'acceptEdits');
      await until(() => !run.active);
      expect(run.phase, DispatchPhase.failed);
      expect(launches.single.tools, isEmpty);
      expect(launches.single.sdkServers, isEmpty);
      expect(launches.single.stdioMcpServers, isEmpty);
      expect(workspace.threads, hasLength(1));
      dispatch.stop(project);
      boss.session.send(const ComposerMessage(text: 'ordinary (quick)'));
      await until(() => !boss.session.isStreaming);
      expect(launches.last.tools, isNull);
    });

    test(
      'identical starts create two children with the lead approvals',
      () async {
        final boss = await lead(permission: 'acceptEdits');
        const args = {'title': 'Review', 'text': 'review T05@1'};
        final first = started(await call('session_new', args, from: boss.id));
        final second = started(await call('session_new', args, from: boss.id));
        await until(() => first.id != null && second.id != null);
        expect(first.id, isNot(second.id));
        expect(workspace.asidesOf(boss), [first, second]);
        expect(launches, hasLength(3)); // Lead and two children.
        for (final launch in launches.skip(1)) {
          expect(launch.permissionMode, 'acceptEdits');
          expect(launch.tools, isNull);
        }
        expect(transports, hasLength(3));
        for (final child in transports.skip(1)) {
          expect(child.userWrites.single, contains('review T05@1'));
        }
      },
    );

    test('stop during startup leaves both pending writes intact', () async {
      final boss = await lead();
      final gate = startGate = Completer<void>();
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      final worker = started(
        await call('session_new', {'text': 'first task'}, from: boss.id),
      );
      await until(() => launches.length == 2 && worker.session.isStreaming);
      final target = {'session': SessionTools.idOf(worker)};
      expect(
        await call('session_send', {
          ...target,
          'text': 'queued task',
        }, from: boss.id),
        startsWith('Queued:'),
      );
      await until(() => worker.session.queued.isNotEmpty);
      final queuedId = worker.session.queued.single.$1;
      expect(await worker.session.cancelQueued(queuedId), isFalse);
      expect(
        await call('session_stop', target, from: boss.id),
        startsWith('Stopped:'),
      );
      await until(() => !worker.session.isStreaming);
      expect(worker.session.queued.single.$1, queuedId);
      expect(transports, hasLength(1)); // Only the lead is ready.

      gate.complete();
      await until(
        () => transports.length == 2 && transports.last.userWrites.length == 2,
      );
      expect(transports.last.userWrites, [
        contains('first task'),
        contains('queued task'),
      ]);
      expect(transports.last.interrupts, 0);
    });

    test('stopping an unanswered question permits another handoff', () async {
      final boss = await lead(permission: 'default');
      final worker = started(
        await call('session_new', {
          'text': 'wait for D-01 (ask)',
        }, from: boss.id),
      );
      await until(() => worker.session.pendingInteraction != null);
      final target = {'session': SessionTools.idOf(worker)};
      Future<String> send() => call('session_send', {
        ...target,
        'text': 'continue T05',
      }, from: boss.id);
      expect(await send(), startsWith('Not delivered: it waits on the user.'));
      expect(await call('session_stop', target, from: boss.id), 'Stopped.');
      await until(() => worker.session.pendingInteraction == null);
      expect(await send(), startsWith('Sent:'));
      await until(() => transports[1].userWrites.length == 2);
      expect(transports[1].userWrites.last, contains('continue T05'));
      expect(transports[1].interrupts, 1);
    });
  });

  test('a conversation started reports back by itself, its reply whole, '
      'as its card: once', () async {
    final boss = await lead();
    final answer = await call('session_new', {
      'text': 'look at the tests (quick)',
      'title': 'Tests',
    }, from: boss.id);
    expect(answer, startsWith('Started: '));
    final tests = started(answer);
    expect(tests.title, 'Tests');
    // As the lead's, its approvals; as its card, the message.
    expect(tests.session.selected(KernelChoiceKind.permission), 'dontAsk');
    await until(() => fromAgents(tests).isNotEmpty);
    expect(fromAgents(tests).single, ('Lead', 'look at the tests (quick)'));
    expect(
      await call('session_list', {'mine': true}, from: boss.id),
      allOf(contains('| Tests |'), endsWith('| yours')),
    );

    // Done: told the lead, with all it said.
    await until(() => fromAgents(boss).isNotEmpty);
    final (from, report) = fromAgents(boss).single;
    expect(from, 'Tests');
    // As the user reads it: what it said, whole.
    expect(report, _quickReply);
    // Each card names the conversation it came from; the lead's steps and
    // cards, the one it handed work to.
    UserMessageItem card(AgentThread thread) => [
      for (var i = 0; i < thread.session.itemCount; i++)
        if (thread.session.itemAt(i) case final UserMessageItem item
            when item.fromAgent != null)
          item,
    ].first;
    expect(card(tests).fromSession, boss.id);
    expect(card(boss).fromSession, tests.id);
    expect(SessionTools.handedFrom(boss.session, workspace), [tests]);
    await settle(boss);

    // Waited on: said by the wait, not told again.
    expect(
      await call('session_send', {
        'session': SessionTools.idOf(tests),
        'text': 'and the docs (quick)',
      }, from: boss.id),
      startsWith('Sent'),
    );
    final waited = await call('session_wait', {
      'sessions': [SessionTools.idOf(tests)],
      'seconds': 10,
    }, from: boss.id);
    expect(
      waited,
      '${SessionTools.idOf(tests)} ("Tests") is done.\nIts reply:\n\n'
      '$_quickReply',
    );
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(fromAgents(boss), hasLength(1));

    expect(
      await call('session_changes', {
        'session': SessionTools.idOf(tests),
      }, from: boss.id),
      'It edited no files.',
    );
  });

  test('one waiting on the user says what for; not written to then; '
      'stopped by the lead, not reported', () async {
    final boss = await lead(permission: 'default');
    final tests = started(
      await call('session_new', {
        'text': 'fix the input (ask)',
        'title': 'Input',
      }, from: boss.id),
    );
    // It asks the user: told the lead.
    await until(() => fromAgents(boss).isNotEmpty);
    final (_, report) = fromAgents(boss).single;
    expect(report, 'Which one?\n- This\n- That');
    await settle(boss);
    // Answering it is the user's.
    expect(tests.session.pendingInteraction, isNotNull);
    expect(
      await call('session_send', {
        'session': SessionTools.idOf(tests),
        'text': 'pick the first',
      }, from: boss.id),
      startsWith('Not delivered: it waits on the user. It asks them'),
    );
    final read = await call('session_read', {
      'session': SessionTools.idOf(tests),
      'full': true,
    }, from: boss.id);
    expect(read, contains('Only the user can answer it.'));
    expect(read, contains('From "Lead": fix the input (ask)'));
    expect(
      await call('session_read', {
        'session': SessionTools.idOf(tests),
        'skip': 1,
      }, from: boss.id),
      endsWith('From "Lead": fix the input (ask)'),
    );

    expect(
      await call('session_stop', {
        'session': SessionTools.idOf(tests),
      }, from: boss.id),
      'Stopped.',
    );
    await until(() => !tests.session.isStreaming);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(fromAgents(boss), hasLength(1));
  });

  test('a model picked by its id, another refused with those there are; '
      'a worktree on a branch of its own', () async {
    // A channel build has no built-in CLI models. Use an in-memory picker
    // and the existing scripted transport on every build.
    scripted = ModelProviders.memory(
      providers: const [
        ModelProvider(
          id: 'mock',
          name: 'Mock',
          baseUrl: 'https://mock.invalid',
          models: [
            ProviderModel(id: 'sonnet', label: 'Sonnet 5'),
            ProviderModel(id: 'haiku', label: 'Haiku 4.5'),
          ],
        ),
      ],
    );
    final sonnet = modelRef('mock', 'sonnet');
    final haiku = modelRef('mock', 'haiku');
    addTearDown(() => scripted = null);
    final boss = await lead();
    expect(
      await call('session_new', {'text': 'x', 'model': 'gpt-0'}, from: boss.id),
      allOf(contains('No model "gpt-0"'), contains('sonnet')),
    );
    final quick = started(
      await call('session_new', {
        'text': 'a look (quick)',
        'model': sonnet,
      }, from: boss.id),
    );
    expect(quick.session.selected(KernelChoiceKind.model), sonnet);
    // Those there are, as the user picks them; it says which it is on.
    expect(
      await call('session_models', const {}, from: boss.id),
      allOf(contains('sonnet | Sonnet 5'), contains('haiku | Haiku 4.5')),
    );
    expect(
      await call('session_list', const {}, from: boss.id),
      contains('Sonnet 5 ($sonnet)'),
    );
    // Moved to another with what it is sent.
    await until(() => fromAgents(boss).isNotEmpty);
    await settle(quick);
    expect(
      await call('session_send', {
        'session': SessionTools.idOf(quick),
        'text': 'another look (quick)',
        'model': haiku,
      }, from: boss.id),
      startsWith('Sent'),
    );
    expect(quick.session.selected(KernelChoiceKind.model), haiku);

    Future<void> git(List<String> arguments) async {
      final result = await Process.run('git', arguments, workingDirectory: app);
      expect(result.exitCode, 0, reason: '${result.stderr}');
    }

    await git(['init', '-q']);
    await git([
      '-c',
      'user.name=t',
      '-c',
      'user.email=t@t',
      'commit',
      '-q',
      '--allow-empty',
      '-m',
      'first',
    ]);
    final worktree = '$app-fix-login';
    addTearDown(() {
      if (Directory(worktree).existsSync()) {
        Directory(worktree).deleteSync(recursive: true);
      }
    });
    final answer = await call('session_new', {
      'text': 'fix the login (quick)',
      'worktree': 'fix/login',
    }, from: boss.id);
    expect(
      answer,
      contains('It works in $worktree, on the new branch fix/login.'),
    );
    expect(Directory(worktree).existsSync(), isTrue);
    final fixing = started(answer);
    await until(() => fromAgents(fixing).isNotEmpty);
    expect(
      fromAgents(fixing).single.$2,
      startsWith('Work in $worktree (branch fix/login'),
    );
  });

  test('turned off, an agent at work can no longer act on the others, '
      'and those it handed work report nothing', () async {
    final boss = await lead();
    final tests = started(
      await call('session_new', {'text': 'fix the input'}, from: boss.id),
    );
    await until(() => tests.session.isStreaming);
    on = false;
    expect(
      await call('session_list', const {}, from: boss.id),
      'No tool session_list.',
    );
    // Its turn over: not told.
    await settle(tests);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(fromAgents(boss), isEmpty);
  });

  test('session_rename updates another conversation without waking or interrupting it', () async {
    final boss = await lead();
    final worker = started(
      await call('session_new', {
        'title': 'Initial Name',
        'text': 'long running task',
      }, from: boss.id),
    );
    await until(
      () => worker.session.sessionId != null && worker.session.isStreaming,
    );
    final workerId = SessionTools.idOf(worker);
    final launchesBefore = launches.length;

    // Rename while running: does not stop or queue a message.
    final renamed = await call('session_rename', {
      'session': workerId,
      'title': '  Auth Refactor  ',
    }, from: boss.id);
    expect(
      renamed,
      'Renamed $workerId from "Initial Name" to "Auth Refactor".',
    );
    expect(worker.title, 'Auth Refactor');
    expect(worker.session.isStreaming, isTrue);
    expect(worker.session.queued, isEmpty);
    expect(launches, hasLength(launchesBefore));

    // Reflected in session_list right away.
    final listed = await call('session_list', const {}, from: boss.id);
    expect(listed, contains('$workerId | app | Auth Refactor | running'));

    // Same name again is a clean no-op.
    expect(
      await call('session_rename', {
        'session': workerId,
        'title': 'Auth Refactor',
      }, from: boss.id),
      'Already named "Auth Refactor".',
    );

    // Idle conversation can be renamed without waking it.
    await settle(worker);
    final afterSettle = launches.length;
    expect(
      await call('session_rename', {
        'session': workerId,
        'title': 'Auth Refactor Done',
      }, from: boss.id),
      'Renamed $workerId from "Auth Refactor" to "Auth Refactor Done".',
    );
    expect(worker.title, 'Auth Refactor Done');
    expect(launches, hasLength(afterSettle));

    // Empty title and self-rename are rejected.
    expect(
      await call('session_rename', {
        'session': workerId,
        'title': '   ',
      }, from: boss.id),
      contains('title is empty'),
    );
    expect(
      await call('session_rename', {
        'session': SessionTools.idOf(boss),
        'title': 'Nope',
      }, from: boss.id),
      contains('That is this conversation.'),
    );
  });

  test('session_new nests child under caller (same or cross-project, one level '
      'deep) and persists once its id arrives', () async {
    final otherRoot = Directory.systemTemp
        .createTempSync('session-tools-other')
        .resolveSymbolicLinksSync();
    addTearDown(() => Directory(otherRoot).deleteSync(recursive: true));
    final otherDir = p.join(otherRoot, 'other');
    Directory(otherDir).createSync();
    await workspace.openFolder(otherDir);
    final other = workspace.projectAt(otherDir);

    final boss = await lead();
    final childAnswer = await call('session_new', {
      'text': 'child task (quick)',
      'title': 'Child',
    }, from: boss.id);
    final child = started(childAnswer);
    // Nested immediately, even before its session id is assigned.
    expect(workspace.parentOf(child), same(boss));
    expect(workspace.asidesOf(boss), contains(same(child)));
    expect(workspace.asidesAt(boss), isEmpty);

    await until(() => child.id != null);
    expect(workspace.parentOf(child), same(boss));
    expect(workspace.asidesByParent[boss], contains(same(child)));

    // Cross-project child also nests under the same parent.
    final crossAnswer = await call('session_new', {
      'text': 'cross project task (quick)',
      'project': 'other',
      'title': 'Cross',
    }, from: boss.id);
    final cross = started(crossAnswer);
    expect(cross.project, other);
    expect(workspace.parentOf(cross), same(boss));

    // Child started by a child stays one level deep under the root parent.
    final grandAnswer = await call('session_new', {
      'text': 'grandchild task (quick)',
      'title': 'Grand',
    }, from: child.id);
    final grand = started(grandAnswer);
    expect(workspace.parentOf(grand), same(boss));
    expect(workspace.asidesOf(boss), [same(child), same(cross), same(grand)]);

    // Detaching promotes it back to a top-level conversation.
    workspace.detach(cross);
    expect(workspace.parentOf(cross), isNull);
    expect(workspace.asidesOf(boss), [same(child), same(grand)]);
  });
}

/// The mock's, each launch under a session id of its own. A message with
/// "(quick)" in it is answered at once, [_quickReply]; one with "(ask)",
/// with a question for the user at once: not the mock's long run.
class _OwnSession implements ClaudeCodeTransport {
  _OwnSession(this._inner, this._id) {
    _inner.messages.listen(_out.add, onDone: _out.close);
  }

  final ClaudeCodeTransport _inner;
  final String _id;
  final _out = StreamController<Map<String, Object?>>.broadcast();

  /// A quick turn under way.
  bool _running = false;
  int _count = 0;

  @override
  Stream<Map<String, Object?>> get messages => _out.stream.map(
    (message) => message.containsKey('session_id')
        ? {...message, 'session_id': _id}
        : message,
  );

  void _emit(Map<String, Object?> message) {
    if (!_out.isClosed) _out.add({...message, 'session_id': _id});
  }

  final userWrites = <String>[];
  int interrupts = 0;

  @override
  void write(Map<String, Object?> message) {
    if (message case {'request': {'subtype': 'interrupt'}}) interrupts++;
    final text = switch (message) {
      {'type': 'user', 'message': {'content': final List<Object?> content}} =>
        content.whereType<Map<Object?, Object?>>().map((b) => b['text']).join(),
      _ => '',
    };
    if (message['type'] == 'user') userWrites.add(text);
    if (text.contains('(quick)') || text.contains('(ask)')) {
      final uuid = message['uuid'] as String;
      _running = true;
      _emit({'type': 'system', 'subtype': 'init', 'model': 'claude-opus-5-5'});
      _emit({...message, 'isReplay': true});
      _emit({
        'type': 'command_lifecycle',
        'command_uuid': uuid,
        'state': 'started',
      });
      if (text.contains('(ask)')) {
        final id = 'toolu_q${++_count}';
        final input = {
          'questions': [
            {
              'question': 'Which one?',
              'header': 'Pick',
              'options': [
                {'label': 'This', 'description': ''},
                {'label': 'That', 'description': ''},
              ],
              'multiSelect': false,
            },
          ],
        };
        _emit({
          'type': 'assistant',
          'message': {
            'id': 'msg_q$_count',
            'role': 'assistant',
            'content': [
              {
                'type': 'tool_use',
                'id': id,
                'name': 'AskUserQuestion',
                'input': input,
              },
            ],
          },
          'parent_tool_use_id': null,
        });
        _emit({
          'type': 'control_request',
          'request_id': 'perm_q$_count',
          'request': {
            'subtype': 'can_use_tool',
            'tool_name': 'AskUserQuestion',
            'input': input,
            'tool_use_id': id,
            'requires_user_interaction': true,
          },
        });
        return;
      }
      Timer(const Duration(milliseconds: 100), () {
        if (!_running) return;
        _running = false;
        _emit({
          'type': 'assistant',
          'message': {
            'id': 'msg_q${++_count}',
            'role': 'assistant',
            'content': [
              {
                'type': 'text',
                'text': !text.contains('Visitor flow (quick)')
                    ? _quickReply
                    : text.contains('M01 项目经理 · summary')
                    ? '{"verdict":"通过","summary":"Draft only","checks":[{"seat":"I05a","verdict":"通过","evidence":"visitor form","reason":"Provides the requested form"}]}'
                    : text.contains('I05 前端工程师 · candidate')
                    ? '{"status":"draft","summary":"visitor form","items":[{"组件":"visitor form","状态":"empty","事件":"submit","数据约束":"required","错误反馈":"inline error","验证步骤":"submit empty"}],"sources":["U1"],"questions":[],"unverified":[],"handoff":["M01"]}'
                    : '{"status":"confirmed","understanding":"check-in","scope":"draft","jobs":[{"seat":"I05a","stage":"candidate","objective":"form design","source":"Visitor flow (quick)","criterion":"describe visitor form","target":null}]}',
              },
            ],
          },
          'parent_tool_use_id': null,
        });
        _result();
      });
      return;
    }
    if (message
        case {
          'type': 'control_request',
          'request_id': final String id,
          'request': {'subtype': 'interrupt'},
        }
        when _running) {
      _running = false;
      _emit({
        'type': 'control_response',
        'response': {'subtype': 'success', 'request_id': id, 'response': {}},
      });
      _result(error: true);
      return;
    }
    _inner.write(message);
  }

  void _result({bool error = false}) => _emit({
    'type': 'result',
    'subtype': error ? 'error_during_execution' : 'success',
    'is_error': false,
    'total_cost_usd': 0.01,
    'usage': {'input_tokens': 10, 'output_tokens': 10},
  });

  @override
  void close() => _inner.close();

  @override
  Future<void> get exited => _inner.exited;
}

const _quickReply = 'All looked at.\n\nThe tests pass, and the docs are fine.';
