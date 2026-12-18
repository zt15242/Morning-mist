import 'dart:convert';
import 'dart:io';

import 'package:bao_markdown/bao_markdown.dart' show MarkdownEditor;
import 'package:baocode/chat/chat_session.dart';
import 'package:baocode/chat/composer/composer.dart';
import 'package:baocode/chat/composer/composer_controller.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_storage_io.dart';
import 'package:baocode/l10n/l10n.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/platform/data_dir.dart';
import 'package:baocode/team_runtime/project_dispatch.dart';
import 'package:baocode/team_runtime/project_team_view.dart';
import 'package:baocode/team_runtime/team_handbook.dart';
import 'package:baocode/team_runtime/team_role.dart';
import 'package:baocode/theme/app_theme.dart';
import 'package:baocode/workspace/preference_store.dart';
import 'package:baocode/workspace/session_tools.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const question = '汇总下面的人员的情况';
const task = '为博物馆设计访客预约与验票方案';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(TeamHandbook.load);
  late Directory root;
  late DataDirectory original;
  late String folder;
  late bool Function() setting;
  late Map<String, String> parent;
  late List<String?> opened;
  late int launched;
  late int clock;
  late String planText;
  late TeamPlan plan;
  late List<String> ids;
  final start = DateTime.utc(2026, 2, 1);

  setUp(() {
    original = DataDirectory.current;
    root = Directory.systemTemp.createTempSync('dispatch-history-');
    folder = Directory('${root.path}/museum').createSyncPath();
    DataDirectory.current = DataDirectory('${root.path}/data');
    setting = SessionToolsSetting.current;
    SessionToolsSetting.current = () => true;
    parent = {};
    opened = [];
    launched = clock = 0;
    ids = [
      'B02a',
      'B02b',
      'I05a',
      'Q02e',
      for (var i = 0; i < 26; i++) 'I07x$i',
    ];
    planText = jsonEncode({
      'status': 'confirmed',
      'understanding': '预约项目',
      'scope': '离线方案',
      'jobs': [
        for (final (i, seat) in ids.indexed)
          {
            'seat': seat,
            'stage': TeamHandbook
                .current!
                .jobs[seat.substring(0, 3)]!
                .stages
                .keys
                .first,
            'objective': '业务目标 $seat',
            'criterion': '预约审核',
            'source': task,
            if (i >= 21) 'dependsOn': ['B02a'],
            'target': seat == 'Q02e' ? 'I05a' : null,
          },
      ],
    });
    plan = TeamPlan.parse(planText, task, null)!;
  });
  tearDown(() {
    SessionToolsSetting.current = setting;
    DataDirectory.current = original;
    root.deleteSync(recursive: true);
  });

  // Use the actual catalog, branch index, history pager, Claude translator,
  // and ChatSession. A live process, even for the PM, is a test failure.
  Future<Workspace> load({MemoryPreferenceStore? prefs}) async {
    final data =
        prefs ??
        MemoryPreferenceStore({
          'sidebar': {
            'folders': [folder],
          },
        });
    late KernelDescriptor descriptor;
    descriptor = KernelDescriptor(
      id: 'claude-code',
      label: 'Controlled Claude',
      icon: Icons.chat,
      description: '',
      catalog: ClaudeStorage(
        configDir: root.path,
        cacheFile: '${root.path}/catalog.json',
      ),
      create: (c) {
        opened.add(c.resume?.id);
        return ClaudeCodeKernel(
          descriptor,
          c,
          providers: ModelProviders.memory(),
          providerEnvironment: (_, _) async => {},
          readHistoryPage: ClaudeStorage.readPage,
          start: (_) async {
            launched++;
            throw StateError('Unexpected launch');
          },
        );
      },
    );
    final w = Workspace(
      kernels: [descriptor],
      preferences: data,
      drafts: MemoryPreferenceStore(),
    );
    await w.load();
    return w;
  }

  AgentThread byId(Workspace w, String id) =>
      w.threads.singleWhere((t) => t.id == id);
  Future<AgentThread> select(Workspace w, String id) async {
    final pm = byId(w, id);
    w.select(pm);
    for (var i = 0; i < 200 && pm.session.loadingHistory; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(pm.session.loadingHistory, isFalse);
    return pm;
  }

  Future<String> ask(AgentThread pm, [String text = question]) async {
    final s = pm.session;
    final count = s.itemCount;
    expect(
      s.send(ComposerMessage(text: text), from: UserPlace.computer),
      isNotNull,
    );
    for (var i = 0; i < 500 && s.itemCount == count; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(s.itemCount, count + 2);
    expect(s.activeTurnId, isNull);
    expect(s.lastOutcome, isNull);
    return s.lastReply!;
  }

  void row(String id, Map<String, dynamic> body) {
    final file = File('${root.path}/projects/dashed/$id.jsonl')
      ..parent.createSync(recursive: true);
    file.writeAsStringSync(
      '${jsonEncode({'sessionId': id, ...body})}\n',
      mode: FileMode.append,
    );
  }

  void message(
    String id,
    String role,
    String body, {
    String? note,
    String? cwd,
    bool fail = false,
    String? uuid,
    String? stop,
    String? sid,
  }) {
    final key = uuid ?? 'row-$clock';
    row(id, {
      'type': role,
      'uuid': key,
      'parentUuid': parent[id],
      'timestamp': start.add(Duration(seconds: clock++)).toIso8601String(),
      'cwd': cwd ?? folder,
      'sessionId': ?sid,
      if (fail) 'isApiErrorMessage': true,
      'message': {
        'role': role,
        if (role == 'assistant') ...{
          'model': 'test',
          'id': 'model-$key',
          'stop_reason': stop,
        },
        'content': [
          if (note != null)
            {
              'type': 'text',
              'text': '<system-reminder>$note</system-reminder>',
            },
          {'type': 'text', 'text': body},
        ],
      },
    });
    parent[id] = key;
  }

  void name(String id, String title) =>
      row(id, {'type': 'custom-title', 'customTitle': title});
  String planning() =>
      '${englishLocalizations.teamBriefPM}\n${TeamHandbook.current!.planning(null)}';
  void manager(String id, String turn) {
    message(id, 'user', task, uuid: turn, note: planning());
    message(id, 'assistant', planText);
    name(id, '大型博物馆CRM系统协同设计');
  }

  String report(
    WorkOrder o,
    String value, {
    bool blocked = false,
    bool review = false,
  }) => jsonEncode({
    'status': blocked ? 'blocked' : 'draft',
    'summary': value,
    'items': [
      {
        for (final f in o.job.stages[review ? 'review' : o.stage]!.fields)
          f: f == '结论' ? '符合' : value,
      },
    ],
    'sources': ['U1'],
    'handoff': ['M01'],
    'questions': [],
    'unverified': [],
  });
  void worker(
    String id,
    String seat, {
    String manager = 'pm',
    String? batch,
    String? value,
    String? cwd,
    bool fail = false,
    bool blocked = false,
    bool forged = false,
    bool rename = false,
    String? sid,
    bool wrongTask = false,
    bool review = false,
    String? stop,
    Map<String, Object?>? inputs,
    Map<String, String>? code,
  }) {
    final o = plan.orders[seat]!;
    final order = o.brief(
      inputs: inputs,
      code: code,
      authorCriterion: plan.orders[o.target]?.criterion,
      candidate: review ? '{}' : null,
      sealed: review ? '{"key":"PRIVATE QA"}' : null,
    );
    final envelope = SessionTools.agentMessage(
      'M01',
      wrongTask ? order.replaceFirst('业务目标', '其他项目') : order,
      session: manager,
    );
    message(
      id,
      'user',
      envelope,
      cwd: cwd,
      sid: sid,
      note: forged
          ? null
          : '${englishLocalizations.teamNoDelegate}\n${o.instruction(review: review)}${batch == null ? '' : '\n[baocode-team:$batch]'}',
    );
    if (value != null) {
      message(
        id,
        'assistant',
        report(o, value, blocked: blocked, review: review),
        cwd: cwd,
        fail: fail,
        stop: stop,
      );
    }
    name(id, rename ? 'renamed' : '$seat ${o.job.title} · ${o.objective}');
  }

  // A small complete offline batch. Use a different private QA comparison
  // from the public summary the dispatcher is allowed to put in its packet.
  const batch = 'original-plan';
  const subject = '预约窗口为三天';
  const conclusion = '已完整核对预约窗口';
  const reviewSummary = '复核符合';
  void completed({String? fault}) {
    final data = jsonDecode(planText) as Map;
    data['jobs'] = (data['jobs'] as List).sublist(2, 4);
    planText = jsonEncode(data);
    plan = TeamPlan.parse(planText, task, null)!;
    manager('pm', batch);
    final author = plan.orders['I05a']!;
    final qa = plan.orders['Q02e']!;
    final candidate = report(author, subject);
    final sealed = report(qa, 'PRIVATE EXPECTATION');
    final checked =
        jsonDecode(report(qa, 'PRIVATE COMPARISON', review: true)) as Map;
    checked['summary'] = reviewSummary;
    worker(
      'author',
      author.seat,
      value: subject,
      batch: batch,
      stop: 'end_turn',
    );
    worker(
      'reviewer',
      qa.seat,
      value: 'PRIVATE EXPECTATION',
      batch: batch,
      stop: 'end_turn',
    );
    message(
      'reviewer',
      'user',
      SessionTools.agentMessage(
        'M01',
        qa.brief(
          authorCriterion: author.criterion,
          candidate: fault == 'candidate' ? report(author, '其他候选') : candidate,
          sealed: fault == 'seal' ? report(qa, '其他预期') : sealed,
        ),
        session: 'pm',
      ),
      note:
          '${englishLocalizations.teamNoDelegate}\n${qa.instruction(review: true)}\n[baocode-team:$batch]',
    );
    message('reviewer', 'assistant', jsonEncode(checked), stop: 'end_turn');
    final reports = {
      for (final o in plan.orders.values)
        o.seat: {
          'objective': o.objective,
          'criterion': o.criterion,
          'source': o.source,
          'evidenceReady': true,
          'report': o == author
              ? jsonDecode(
                  fault == 'draft' ? report(author, '伪造材料$subject') : candidate,
                )
              : {'status': 'draft', 'summary': reviewSummary, 'reviewed': true},
        },
    };
    final packet = jsonEncode({
      'understanding': plan.understanding,
      'scope': plan.scope,
      'task': task,
      'reports': reports,
      if (fault == 'revision') 'revision': 'obsolete:acceptance',
    });
    message(
      'pm',
      'user',
      SessionTools.agentMessage('AI Team', packet),
      note:
          '${englishLocalizations.teamNoDelegate}\n${englishLocalizations.teamBriefSummary}\n${plan.reviewPrompt}\n[baocode-team:${fault == 'batch' ? 'other' : batch}]',
    );
    if (fault == 'no PM') return;
    message(
      'pm',
      'assistant',
      jsonEncode({
        'verdict': '通过',
        'summary': conclusion,
        'checks': [
          for (final o in plan.orders.values)
            {
              'seat': o.seat,
              'verdict': '通过',
              'evidence': o == author
                  ? (fault == 'quote' ? '预约窗口为五天' : subject)
                  : reviewSummary,
              'reason': o == author ? '预约窗口满足条件' : 'PRIVATE QA REASON',
            },
        ],
        if (fault == 'revision') 'revision': 'obsolete:acceptance',
      }),
      stop: fault == 'truncated'
          ? 'max_tokens'
          : fault == 'unfinished'
          ? null
          : 'end_turn',
    );
  }

  // The analyst finished in an earlier ready group. The original I03a brief
  // therefore has no peers; only M01's later packet can authorize this route.
  const request = '为博物馆设计入馆流程，访客需提前预约';
  const gap = '入馆核验使用哪种凭证？';
  const second = '参观前是否需要先预约？';
  const reply = '核验访客的预约二维码';
  const quote = '访客需提前预约';
  const initial = '暂缺入馆核验依据';
  const revised = '按预约记录核验入馆';
  void coordinated({String? fault, bool qaReturn = false}) {
    planText = jsonEncode({
      'status': 'confirmed',
      'understanding': '入馆核验',
      'scope': '离线设计',
      'jobs': [
        for (final seat in ['B02a', 'I03a', if (qaReturn) 'Q02e'])
          {
            'seat': seat,
            'stage': TeamHandbook
                .current!
                .jobs[seat.substring(0, 3)]!
                .stages
                .keys
                .first,
            'objective': '业务目标 $seat',
            'criterion': '预约审核',
            'source': seat == 'B02a' ? quote : '入馆流程',
            if (seat == 'I03a') 'dependsOn': ['B02a'],
            'target': seat == 'Q02e' ? 'I03a' : null,
          },
      ],
    });
    plan = TeamPlan.parse(planText, request, null)!;
    message(
      'pm',
      'user',
      request,
      uuid: batch,
      note: fault == 'limited' ? TeamHandbook.current!.planning(8) : planning(),
    );
    message('pm', 'assistant', planText, stop: 'end_turn');
    name('pm', '入馆项目');
    final analyst = plan.orders['B02a']!;
    final author = plan.orders['I03a']!;
    final qa = plan.orders['Q02e'];
    const analysis = '访客登记后生成预约记录';
    worker(
      'analyst',
      analyst.seat,
      batch: batch,
      value: analysis,
      stop: 'end_turn',
    );
    final inputs = {analyst.seat: jsonDecode(report(analyst, analysis))};
    if (qa != null) {
      worker('qa', qa.seat, batch: batch, value: 'PRIVATE EXPECTATION');
    }
    const marker = 'M01 · 项目阻塞协调';
    String note(String instruction, [String id = batch]) =>
        '${englishLocalizations.teamNoDelegate}\n$instruction\n[baocode-team:$id]';
    void send(String id, String body, String instruction, {String? uuid}) {
      message(
        id,
        'user',
        SessionTools.agentMessage('M01', body, session: 'pm'),
        uuid: uuid,
        note: note(instruction),
      );
    }

    final instruction = author.instruction(review: false);
    send('author', author.brief(inputs: inputs), instruction, uuid: 'original');
    message(
      'author',
      'assistant',
      jsonEncode({
        ...jsonDecode(report(author, initial, blocked: true)) as Map,
        'items': [],
        'unverified': [gap, second, gap],
      }),
      stop: 'end_turn',
    );
    name('author', '${author.seat} ${author.job.title} · ${author.objective}');

    // Mutate all downstream copies together: matching the PM packet against
    // the revise packet alone would accept these forgeries.
    final id = fault == 'id' ? 'replacement:0' : 'original:0';
    final question = fault == 'gap' ? '这是其他问题吗？' : gap;
    final excerpt = fault == 'quote' ? '访客必须现场登记' : quote;
    if (fault != 'missing PM') {
      message(
        'pm',
        'user',
        SessionTools.agentMessage(
          'AI 团队',
          jsonEncode({
            'stage': 'coordinate',
            'roles': {'B02a': '展示用岗位名称'},
            'blockers': [
              {
                'seat': author.seat,
                'gaps': [
                  {'id': id, 'question': question},
                  {'id': 'original:1', 'question': second},
                ],
                'peers': [if (fault != 'recipient') analyst.seat],
              },
            ],
          }),
          session: fault == 'session' ? 'pm' : null,
        ),
        uuid: 'coordinate-turn',
        note: note(
          fault == 'marker' ? '$marker\n$marker' : marker,
          fault == 'batch' ? 'other' : batch,
        ),
      );
      message(
        'pm',
        'assistant',
        jsonEncode({
          'routes': [
            {'id': 'original:1', 'to': 'M01', 'quote': excerpt},
            {
              'id': id,
              'to': fault == 'unresolved' || fault == 'null route'
                  ? null
                  : analyst.seat,
            },
          ],
        }),
        stop: 'end_turn',
      );
    }
    if (fault == 'unresolved') return;
    void answer() {
      send(
        'analyst',
        jsonEncode({
          'stage': 'answer',
          'seat': analyst.seat,
          'questions': [
            {
              'id': id,
              'from': fault == 'sender' ? 'B02b' : author.seat,
              'question': question,
            },
          ],
        }),
        '仅基于原工单材料，答复本批业务口径问题。',
      );
      message(
        'analyst',
        'assistant',
        jsonEncode({
          'answers': [
            {'id': id, 'answer': fault == 'answer' ? '持纸质入场券' : reply},
          ],
        }),
        stop: 'end_turn',
      );
    }

    if (fault != 'missing answer' && fault != 'late answer') answer();
    final answers = [
      {'id': id, 'from': analyst.seat, 'question': question, 'answer': reply},
      {
        'id': 'original:1',
        'from': 'M01',
        'question': second,
        'answer': excerpt,
      },
    ];
    send(
      'author',
      jsonEncode({
        'stage': 'revise',
        'seat': author.seat,
        'answers': fault == 'order' ? answers.reversed.toList() : answers,
      }),
      instruction,
      uuid: 'revise-turn',
    );
    message('author', 'assistant', report(author, revised), stop: 'end_turn');
    if (fault == 'late answer') answer();
    const corrections = ['请修正入馆凭证种类'];
    const corrected = '使用预约码核验预约记录';
    if (qa != null) {
      void review(String value, {String? revision}) {
        send(
          'qa',
          qa.brief(
            authorCriterion: author.criterion,
            candidate: report(author, value),
            sealed: report(qa, 'PRIVATE EXPECTATION'),
            revision: revision,
          ),
          qa.instruction(review: true),
          uuid: revision == null ? 'qa-first' : 'qa-second',
        );
        final result = jsonDecode(report(qa, value, review: true)) as Map;
        if (revision == null) (result['items'] as List).first['结论'] = '不符';
        message(
          'qa',
          'assistant',
          jsonEncode({
            ...result,
            'summary': revision == null ? '核验凭证需修正' : reviewSummary,
            'revision': ?revision,
          }),
          stop: 'end_turn',
        );
      }

      review(revised);
      const rework = 'revise-turn:rework';
      send(
        'author',
        author.brief(
          inputs: inputs,
          revision: rework,
          corrections: corrections,
        ),
        instruction,
      );
      message(
        'author',
        'assistant',
        jsonEncode({
          ...jsonDecode(report(author, corrected)) as Map,
          'revision': rework,
        }),
        stop: 'end_turn',
      );
      review(corrected, revision: 'qa-first:review');
    }
    final values = {
      'B02a': analysis,
      'I03a': qaReturn ? corrected : revised,
      'Q02e': reviewSummary,
    };
    final revision = qaReturn ? 'coordinate-turn:acceptance' : null;
    message(
      'pm',
      'user',
      SessionTools.agentMessage(
        'AI Team',
        jsonEncode({
          'task': request,
          'understanding': plan.understanding,
          'scope': plan.scope,
          'revision': ?revision,
          if (qaReturn) 'rework': {author.seat: corrections},
          'reports': {
            for (final o in plan.orders.values)
              o.seat: {
                'objective': o.objective,
                'criterion': o.criterion,
                'source': o.source,
                'evidenceReady': true,
                if (o.dependsOn.isNotEmpty) 'dependsOn': o.dependsOn.toList(),
                'report': o == qa
                    ? {
                        'status': 'draft',
                        'summary': reviewSummary,
                        'reviewed': true,
                      }
                    : jsonDecode(report(o, values[o.seat]!)),
              },
          },
        }),
      ),
      note: note(
        '${englishLocalizations.teamBriefSummary}\n${plan.reviewPrompt}',
      ),
    );
    message(
      'pm',
      'assistant',
      jsonEncode({
        'revision': ?revision,
        'verdict': '通过',
        'summary': conclusion,
        'checks': [
          for (final o in plan.orders.values)
            {
              'seat': o.seat,
              'verdict': '通过',
              'evidence': values[o.seat],
              'reason': '已核对入馆记录',
            },
        ],
      }),
      stop: 'end_turn',
    );
  }

  for (final qaReturn in [false, true]) {
    test(
      'restore PM-coordinated answers and acceptance (QA return: $qaReturn)',
      () async {
        coordinated(qaReturn: qaReturn);
        final w = await load();
        addTearDown(w.dispose);
        final pm = await select(w, 'pm');
        final result = await ask(pm);
        final progress = w.teamDispatch.progress(pm.project, pm).single;
        expect(progress.accepted, qaReturn ? 3 : 2);
        expect(progress.qualified, progress.accepted);
        expect(progress.received, progress.accepted);
        expect(progress.orders[1].revised, qaReturn);
        expect(result, contains(conclusion));
        expect(
          result,
          isNot(matches(RegExp('$gap|$reply|$quote|PRIVATE|$initial'))),
        );
        expect(opened.whereType<String>(), ['pm']);
        expect(launched, 0);
      },
    );
  }

  for (final fault in [
    'missing PM',
    'session',
    'batch',
    'marker',
    'limited',
    'id',
    'gap',
    'recipient',
    'quote',
    'sender',
    'answer',
    'missing answer',
    'late answer',
    'order',
    'null route',
    'unresolved',
  ]) {
    test('a blocked order stays blocked with $fault', () async {
      coordinated(fault: fault);
      final w = await load();
      addTearDown(w.dispose);
      final pm = await select(w, 'pm');
      final result = await ask(pm);
      final progress = w.teamDispatch.progress(pm.project, pm).single;
      expect(progress.accepted, 0);
      expect(progress.verdict, isNull);
      expect(progress.qualified, 1);
      expect(progress.received, 2);
      expect(progress.orders.last.state, ProgressState.blocked);
      expect(result, contains(initial));
      expect(
        result,
        isNot(matches(RegExp('$revised|$conclusion|$gap|$reply|$quote'))),
      );
      expect(opened.whereType<String>(), ['pm']);
      expect(launched, 0);
    });
  }

  void invitation(String id, String seat, {bool invalid = false}) {
    final order = plan.orders[seat]!;
    final receipt = {
      'meeting': 'meeting-1',
      'batch': batch,
      'seat': seat,
      'role': order.job.id,
      'dependsOn': [...order.dependsOn, ?order.target],
      'firstDelivery': order.job.stages[order.stage]!.fields,
    };
    message(
      id,
      'user',
      SessionTools.agentMessage(
        'M01',
        jsonEncode({
          'stage': 'kickoff',
          'objective': order.objective,
          'receipt': receipt,
        }),
        session: 'pm',
      ),
      note:
          '原项目经理 M01 主持项目启动会。仅核对原岗位职责、依赖和首交内容，不是新工单，不交付或验收。\n[baocode-kickoff:$batch]',
    );
    message(
      id,
      'assistant',
      jsonEncode({
        ...receipt,
        'blocker': 'dependency',
        if (invalid) 'extra': 'PRIVATE RECEIPT',
      }),
      stop: 'end_turn',
    );
  }

  MemoryPreferenceStore bound() => MemoryPreferenceStore({
    'sidebar': {
      'folders': [folder],
      'teamModes': {folder: 'on-demand'},
      'teamRoles': {
        folder: {'pm': 'pm', 'author': 'implementation', 'reviewer': 'qa'},
      },
      'teamSpecialists': {
        folder: {'author': 'I05a', 'reviewer': 'Q02e'},
      },
    },
  });

  test(
    'verify transitive handoffs in dependency order, without a PM review',
    () async {
      final data = jsonDecode(planText) as Map;
      final jobs = (data['jobs'] as List).cast<Map>();
      const deps = {
        'I07x0': 'B02a',
        'I07x1': 'B02a',
        'I07x2': 'I07x1',
        'I07x3': 'B02a',
        'I07x4': 'B02a',
        'I07x5': 'I07x0',
        'I07x6': 'B02a',
      };
      data['jobs'] = [
        for (final job in jobs.reversed)
          if (deps[job['seat']] case final dep?)
            {
              ...job,
              'dependsOn': [dep],
            },
        jobs.first,
      ];
      planText = jsonEncode(data);
      plan = TeamPlan.parse(planText, task, null)!;
      manager('pm', batch);
      worker('source', 'B02a', batch: batch, value: subject);
      for (final entry in deps.entries) {
        final id = entry.key, source = entry.value;
        worker(
          id,
          id,
          batch: batch,
          value: id == 'I07x4' ? 'PRIVATE CODE' : subject,
          inputs: id == 'I07x3'
              ? null
              : {
                  source: jsonDecode(
                    report(
                      plan.orders[source]!,
                      id == 'I07x1' ? '旧版' : subject,
                    ),
                  ),
                },
          code: id == 'I07x4' ? {'test.py': 'PRIVATE SOURCE'} : null,
        );
      }
      message('I07x6', 'user', '普通会话中断原工单');
      final w = await load();
      addTearDown(w.dispose);
      final pm = await select(w, 'pm');
      final answer = await ask(pm);
      final snapshot = w.teamDispatch.progress(pm.project, pm).single;
      expect(answer, snapshot.render(true));
      expect(answer, isNot(contains('PRIVATE')));
      expect(snapshot.received, 8);
      expect(snapshot.qualified, 3);
      expect(snapshot.accepted, 0);
      expect(
        snapshot.orders.where((o) => o.evidenceReady).map((o) => o.order.seat),
        unorderedEquals(['B02a', 'I07x0', 'I07x5']),
      );
      expect(opened.whereType<String>(), ['pm']);
      expect(launched, 0);
    },
  );

  for (final change in ['stop', 'revoke', 'restore', 'edit']) {
    test('kickoff preflight is exclusive and cancels on $change', () async {
      completed();
      final w = await load(prefs: bound());
      addTearDown(w.dispose);
      final pm = await select(w, 'pm');
      final project = pm.project;
      final dispatch = w.teamDispatch;
      final meeting = dispatch.kickoff;
      final pending = meeting.request(pm, '叫所有人一起开项目启动会', true)!;
      expect(dispatch.busy(project), isTrue);
      expect(meeting.reserves(pm), isTrue);
      expect(await meeting.request(pm, '召开项目启动会', true), contains('未重复邀请'));
      switch (change) {
        case 'stop':
          dispatch.stop(project);
          expect(dispatch.busy(project), isFalse);
        case 'revoke':
          SessionToolsSetting.current = () => false;
        case 'restore':
          // A PM-only notification observes the revoked grant, without a
          // sidebar change. Restoring it cannot revive this pending request.
          SessionToolsSetting.current = () => false;
          pm.session.showMeetingNotice(null);
          SessionToolsSetting.current = () => true;
          expect(dispatch.busy(project), isFalse);
          expect(meeting.reserves(pm), isFalse);
        case 'edit':
          const text = '保留这份新草稿';
          pm.session.draft.save(
            text,
            TextSelection.collapsed(offset: text.length),
            [],
          );
      }
      expect(await pending, contains('未召开启动会'));
      expect(meeting.reserves(pm), isFalse);
      expect(dispatch.busy(project), isFalse);
      if (change == 'edit') {
        expect(pm.session.draft.content, '保留这份新草稿');
      }
      expect(opened.whereType<String>(), ['pm']);
      expect(launched, 0);
    });
  }

  test(
    'recognized reads remain local without a team, history or permission',
    () async {
      message('plain', 'user', '普通咨询');
      message('plain', 'assistant', '正常回复');
      final w = await load();
      addTearDown(w.dispose);
      final pm = await select(w, 'plain');
      final history = w.teamDispatch.history;
      for (final input in ['按席位汇总已有回报', '请 按岗位 汇总一下 当前进度？', '麻烦你按席位逐一列出最新回报']) {
        expect(await ask(pm, input), contains('没有可核实'));
      }
      for (final input in [
        '按席位汇总已有回报，重新派发',
        '重新派发并按岗位汇总当前进度',
        '按岗位汇总当前进度\n继续开发',
      ]) {
        expect(history.status(pm, input), isNull);
      }
      SessionToolsSetting.current = () => false;
      expect(await ask(pm, '按席位汇总已有回报'), contains('无权读取'));
      expect(w.teamDispatch.run(pm.project), isNull);
      expect(opened.whereType<String>(), ['plain']);
      expect(launched, 0);
    },
  );

  test('same-batch PM acceptance is grounded in the final employee and blind QA evidence', () async {
    completed();
    final w = await load();
    addTearDown(w.dispose);
    final pm = await select(w, 'pm');
    final answer = await ask(pm, '按席位汇总已有回报');
    final snapshot = w.teamDispatch.progress(pm.project, pm).single;
    expect(snapshot.accepted, 2);
    expect(snapshot.received, 2);
    expect(snapshot.qualified, 2);
    expect(snapshot.verdict, '通过');
    expect(snapshot.orders.map((o) => o.order.source), isNot(contains(task)));
    expect(snapshot.orders.last.reason, isNull);
    expect(snapshot.render(true), answer);
    expect(answer, contains(conclusion));
    expect(answer, contains('已回报 2'));
    expect(answer, isNot(contains('PRIVATE')));
    final history = w.teamDispatch.history;
    expect(history.desks(pm.project), hasLength(3));
    await history.loaded(pm.project);
    expect(history.loading(pm.project), isFalse);
    expect(opened.whereType<String>(), ['pm']);
    expect(launched, 0);
  });

  for (final fault in [
    'no PM',
    'batch',
    'truncated',
    'unfinished',
    'draft',
    'quote',
    'candidate',
    'seal',
    'revision',
  ]) {
    test('a review with $fault cannot supply a verified decision', () async {
      completed(fault: fault);
      final w = await load();
      addTearDown(w.dispose);
      final pm = await select(w, 'pm');
      final answer = await ask(pm);
      final snapshot = w.teamDispatch.progress(pm.project, pm).single;
      final badQA = fault == 'candidate' || fault == 'seal';
      expect(snapshot.received, 2);
      expect(snapshot.qualified, badQA ? 1 : 2);
      expect(snapshot.orders.first.evidenceReady, isTrue);
      expect(snapshot.orders.last.evidenceReady, !badQA);
      if (badQA) {
        expect(snapshot.orders.last.state, ProgressState.unknown);
        expect(snapshot.orders.first.state, ProgressState.qa);
      }
      expect(snapshot.accepted, 0);
      expect(snapshot.verdict, isNull);
      expect(answer, contains(subject));
      expect(answer, isNot(contains(conclusion)));
      expect(answer, isNot(contains('PRIVATE')));
      expect(opened.whereType<String>(), ['pm']);
      expect(launched, 0);
    });
  }

  for (final stale in [false, true]) {
    test(
      'rework requires the latest employee evidence and the PM revision (stale: $stale)',
      () async {
        final data = jsonDecode(planText) as Map;
        data['jobs'] = [(data['jobs'] as List).first];
        planText = jsonEncode(data);
        plan = TeamPlan.parse(planText, task, null)!;
        manager('pm', batch);
        final o = plan.orders.values.single;
        const previous = '预约窗口仅一天';
        const revision = 'worker-first:rework';
        const acceptance = 'review-first:acceptance';
        const reasons = ['M01 · “$previous” — 请修正预约窗口为三天'];
        void work(String value, {required bool newer}) {
          message(
            'employee',
            'user',
            SessionTools.agentMessage(
              'M01',
              newer
                  ? o.brief(revision: revision, corrections: reasons)
                  : o.brief(),
              session: 'pm',
            ),
            uuid: newer ? 'worker-second' : 'worker-first',
            note:
                '${englishLocalizations.teamNoDelegate}\n${o.instruction(review: false)}\n[baocode-team:$batch]',
          );
          message(
            'employee',
            'assistant',
            jsonEncode({
              ...jsonDecode(report(o, value)) as Map,
              if (newer) 'revision': revision,
            }),
            stop: 'end_turn',
          );
        }

        void review(String value, {required bool newer}) {
          final verdict = newer ? '通过' : '需补充';
          message(
            'pm',
            'user',
            SessionTools.agentMessage(
              'AI Team',
              jsonEncode({
                'task': task,
                'understanding': plan.understanding,
                'scope': plan.scope,
                if (newer) ...{
                  'revision': acceptance,
                  'rework': {o.seat: reasons},
                },
                'reports': {
                  o.seat: {
                    'objective': o.objective,
                    'criterion': o.criterion,
                    'source': o.source,
                    'report': jsonDecode(report(o, value)),
                    'evidenceReady': true,
                  },
                },
              }),
            ),
            uuid: newer ? 'review-second' : 'review-first',
            note:
                '${englishLocalizations.teamNoDelegate}\n${englishLocalizations.teamBriefSummary}\n${plan.reviewPrompt}\n[baocode-team:$batch]',
          );
          message(
            'pm',
            'assistant',
            jsonEncode({
              if (newer) 'revision': acceptance,
              'verdict': verdict,
              'summary': newer ? conclusion : '原窗口不满足条件',
              'checks': [
                {
                  'seat': o.seat,
                  'verdict': verdict,
                  'evidence': value,
                  'reason': newer ? '已修正窗口期' : '请修正预约窗口为三天',
                },
              ],
            }),
            stop: 'end_turn',
          );
        }

        work(previous, newer: false);
        review(previous, newer: false);
        work(subject, newer: true);
        review(stale ? previous : subject, newer: true);
        final w = await load();
        addTearDown(w.dispose);
        final pm = await select(w, 'pm');
        final answer = await ask(pm);
        final snapshot = w.teamDispatch.progress(pm.project, pm).single;
        expect(snapshot.accepted, stale ? 0 : 1);
        expect(snapshot.received, 1);
        expect(snapshot.orders.single.revised, isTrue);
        expect(answer, contains(subject));
        expect(answer, isNot(contains(previous)));
        expect(answer.contains(conclusion), !stale);
        expect(opened.whereType<String>(), ['pm']);
        expect(launched, 0);
      },
    );
  }

  test('kickoff receipts cannot overwrite acceptance, leak QA text or invite again', () async {
    completed();
    invitation('author', 'I05a');
    invitation('reviewer', 'Q02e', invalid: true);
    final w = await load(prefs: bound());
    addTearDown(w.dispose);
    final pm = await select(w, 'pm');
    final history = w.teamDispatch.history;
    await history.refresh(pm.project);
    final answer = await ask(pm);
    expect(answer, contains(conclusion));
    expect(answer, contains('已回报 2'));
    expect(answer, contains('项目启动会纪要'));
    expect(answer, contains('已签收 1/2'));
    expect(answer, contains('I05a · 已签收，等前置'));
    expect(answer, contains('Q02e · 未确认，回执不匹配'));
    expect(answer, isNot(matches(RegExp('PRIVATE|meeting-1|firstDelivery'))));
    final refusal = await w.teamDispatch.kickoff.request(
      pm,
      '叫所有人一起开项目启动会',
      true,
    );
    expect(
      refusal,
      anyOf(
        contains('未召开'),
        contains('未重复'),
        contains('not started'),
        contains('already'),
      ),
    );
    expect(w.teamDispatch.kickoff.active(pm.project), isFalse);
    expect(opened.whereType<String>(), ['pm']);
    expect(launched, 0);
  });

  test('manual refresh and chat discard stale decisions after an employee advances', () async {
    completed();
    final w = await load(prefs: bound());
    addTearDown(w.dispose);
    final pm = await select(w, 'pm');
    final history = w.teamDispatch.history;
    final p = pm.project;
    expect(await ask(pm), contains(conclusion));
    final order = plan.orders['I05a']!;
    message(
      'author',
      'user',
      SessionTools.agentMessage(
        'M01',
        order.brief(corrections: ['改正预约窗口'], revision: 'stale:rework'),
        session: 'pm',
      ),
      note:
          '${englishLocalizations.teamNoDelegate}\n${order.instruction(review: false)}\n[baocode-team:$batch]',
    );
    final refreshing = history.refresh(p);
    expect(history.loading(p), isTrue);
    await refreshing;
    expect(history.loading(p), isFalse);
    expect(history.desks(p)[byId(w, 'author')]?.state, 'unknown');
    expect(await ask(pm), isNot(contains(conclusion)));
    final pending = history.refresh(p);
    SessionToolsSetting.current = () => false;
    await pending;
    expect(history.desks(p), isEmpty);
    expect(history.loading(p), isFalse);
    expect(opened.whereType<String>(), ['pm']);
    expect(launched, 0);
  });

  test(
    'rebinding an employee invalidates both desks and verified acceptance',
    () async {
      completed();
      final w = await load(prefs: bound());
      addTearDown(w.dispose);
      final pm = await select(w, 'pm');
      final p = pm.project;
      final history = w.teamDispatch.history;
      final qa = byId(w, 'reviewer');
      await history.refresh(p);
      expect(history.desks(p)[qa]?.seat, 'Q02e');
      expect(w.teamDispatch.progress(p, pm).single.accepted, 2);
      w.assignTeamRole(qa, TeamRole.ba);
      expect(w.teamDispatch.progress(p, pm), isEmpty);
      expect(history.desks(p), isEmpty);
      await history.loaded(p);
      expect(history.desks(p).keys, isNot(contains(qa)));
      final snapshot = w.teamDispatch.progress(p, pm).single;
      expect(snapshot.accepted, 0);
      expect(snapshot.received, 1);
      expect(await ask(pm), isNot(contains(conclusion)));
      expect(opened.whereType<String>(), ['pm']);
      expect(launched, 0);
    },
  );

  test('only completed unique employee deliveries count as received', () async {
    manager('pm', batch);
    worker('author', 'I05a', batch: batch, value: '执行失败', fail: true);
    worker('qa', 'Q02e', batch: batch, value: 'PRIVATE EXPECTATION');
    worker('blocked', 'B02a', batch: batch, value: '需补齐窗口', blocked: true);
    worker('duplicate1', 'B02b', batch: batch, value: '重复1');
    worker('duplicate2', 'B02b', batch: batch, value: '重复2');
    worker('missing', 'I07x0', batch: batch);
    final o = plan.orders['I07x1']!;
    message(
      'asking',
      'user',
      SessionTools.agentMessage('M01', o.brief(peers: {'I05a'}), session: 'pm'),
      note:
          '${englishLocalizations.teamNoDelegate}\n${o.instruction(review: false, canAsk: true)}\n[baocode-team:$batch]',
    );
    message(
      'asking',
      'assistant',
      jsonEncode({
        'ask': [
          {'to': 'I05a', 'question': '预约窗口是几天？'},
        ],
      }),
      stop: 'end_turn',
    );
    final w = await load();
    addTearDown(w.dispose);
    final pm = await select(w, 'pm');
    final answer = await ask(pm);
    final snapshot = w.teamDispatch.progress(pm.project, pm).single;
    expect(snapshot.received, 2);
    expect(
      snapshot.orders.where((o) => o.received).map((o) => o.order.seat),
      unorderedEquals(['I05a', 'B02a']),
    );
    expect(snapshot.qualified, 0);
    expect(answer, isNot(matches(RegExp('PRIVATE|重复1|重复2|预约窗口是几天'))));
    expect(opened.whereType<String>(), ['pm']);
    expect(launched, 0);
  });

  test('host receipt can prove skipped prerequisites but cannot manufacture an employee, disclose a review or promote a failed draft', () async {
    manager('pm', 'original');
    worker('real', 'B02a', value: '预约报告');
    worker('failed', 'B02b', value: 'FAILED DRAFT', fail: true);
    worker('spoof', 'I05a', value: 'SPOOF', forged: true);
    final packet = jsonEncode({
      'understanding': plan.understanding,
      'scope': plan.scope,
      'task': task,
      'reports': {
        for (final order in plan.orders.values)
          order.seat: {
            'objective': order.objective,
            'criterion': order.criterion,
            'source': order.source,
            'report': {
              'status': order.dependsOn.isNotEmpty ? 'skipped' : 'draft',
              'summary': 'PM PRIVATE',
            },
            'evidenceReady': order.dependsOn.isEmpty,
          },
      },
    });
    message(
      'pm',
      'user',
      SessionTools.agentMessage('AI Team', packet),
      note:
          '${englishLocalizations.teamNoDelegate}\n${englishLocalizations.teamBriefSummary}\n[baocode-team:original]',
    );
    message('pm', 'assistant', 'unconfirmed review');
    final w = await load();
    addTearDown(w.dispose);
    final pm = await select(w, 'pm');
    final answer = await ask(pm);
    expect(answer, contains('已关联 2 名员工'));
    expect(answer, contains('已回报 1'));
    expect(answer, contains('失败 1'));
    expect(answer, contains('未执行 9'));
    expect(answer, isNot(matches(RegExp('FAILED DRAFT|PM PRIVATE|SPOOF'))));
    final history = w.teamDispatch.history;
    history.desks(pm.project);
    await history.loaded(pm.project);
    expect(history.desks(pm.project).keys, isNot(contains(byId(w, 'spoof'))));
    expect(history.unverified(pm.project), 1);
    expect(w.isSpecialist(byId(w, 'spoof')), isFalse);
    expect(w.teamDispatch.enabled(pm.project), isFalse);
    expect(opened.whereType<String>(), ['pm']);
    expect(launched, 0);
  });

  testWidgets(
    'empty profile: original PM and 21 real desks; Enter reports 30 orders locally after needs_decision',
    (t) async {
      t.view.physicalSize = const Size(1440, 1150);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      late Workspace w;
      late AgentThread pm;
      await t.runAsync(() async {
        manager('pm', 'plan-turn');
        for (final (i, seat) in ids.take(21).indexed) {
          worker(
            'worker-$i',
            seat,
            rename: i == 1,
            fail: i == 2,
            blocked: i == 0,
            value: switch (i) {
              0 => '需要预约时段',
              1 => '梳理预约流程',
              2 => 'API-PRIVATE',
              3 => 'PRIVATE QA',
              4 => null,
              5 => 'token: sample-private-token',
              _ => '交付 $seat',
            },
          );
        }
        message('pm', 'user', question, note: planning());
        message(
          'pm',
          'assistant',
          '{"status":"needs_decision","question":"请提供名单"}',
        );
        message('unrelated', 'user', '普通聊天');
        w = await load();
        pm = await select(w, 'pm');
        expect(pm.session.lastReply, contains('needs_decision'));
        w.teamDispatch.history.desks(pm.project);
        await w.teamDispatch.history.loaded(pm.project);
      });
      addTearDown(w.dispose);
      final history = w.teamDispatch.history.desks(pm.project);
      expect(history, hasLength(22));
      expect(history[pm]?.seat, 'M01');
      expect(history[byId(w, 'worker-1')]?.seat, 'B02b');
      expect(history[byId(w, 'worker-3')]?.state, 'pending');
      expect(w.teamRole(pm), isNull);
      expect(w.teamDispatch.enabled(pm.project), isFalse);
      expect(w.teamDispatch.canLead(byId(w, 'worker-1')), isFalse);
      expect(opened.whereType<String>(), ['pm']);
      await t.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(),
          localizationsDelegates: const [AppLocalizations.delegate],
          home: Scaffold(
            body: Row(
              children: [
                Expanded(
                  child: ChatComposer(
                    session: pm.session,
                    draft: pm.session.draft,
                  ),
                ),
                SizedBox(
                  width: 560,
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
      for (final entry in history.entries) {
        expect(find.byKey(ValueKey(('desk', entry.key))), findsOneWidget);
        final job =
            TeamHandbook.current!.jobs[entry.value.seat.substring(0, 3)]!;
        expect(find.text('${entry.value.seat} ${job.title}'), findsOneWidget);
      }
      for (final role in TeamRole.values) {
        expect(find.byKey(ValueKey('standby-${role.name}')), findsNothing);
      }
      final editor = t.widget<MarkdownEditor>(find.byType(MarkdownEditor));
      final c = editor.controller as ComposerController;
      Future<String> enter(String text) async {
        c.replace(
          0,
          c.length,
          text,
          selection: TextSelection.collapsed(offset: text.length),
        );
        editor.focusNode!.requestFocus();
        await t.pump();
        final before = pm.session.itemCount;
        await t.runAsync(() async {
          await t.sendKeyEvent(LogicalKeyboardKey.enter);
          for (var i = 0; i < 500 && pm.session.itemCount == before; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
        });
        await t.pump();
        expect(c.text, isEmpty);
        expect(pm.session.itemCount, before + 2);
        return pm.session.lastReply!;
      }

      final answer = await enter(question);
      for (final text in ['按席位汇总已有回报', '按岗位汇总当前进度']) {
        expect(await enter(text), answer, reason: text);
      }
      for (final expected in [
        '原项目经理 **M01**',
        '30 张工单',
        '21 名员工',
        '已回报 17',
        '回报有阻塞 1',
        '失败 1',
        '待处理 1',
        '未知 10',
        '需要预约时段',
        '梳理预约流程',
        'Q02e 业务验收测试工程师',
        '业务目标 I07x25',
      ]) {
        expect(answer, contains(expected));
      }
      for (final secret in [
        'PRIVATE',
        'sample-private-token',
        'needs_decision',
        '请提供名单',
        '"jobs"',
      ]) {
        expect(answer, isNot(contains(secret)));
      }
      expect(w.teamDispatch.run(pm.project), isNull);
      expect(opened.whereType<String>(), ['pm']);
      expect(launched, 0);
      final seat = byId(w, 'worker-1');
      final desk = find.byKey(ValueKey(('desk', seat)));
      await t.ensureVisible(desk);
      await t.pump();
      await t.runAsync(() async {
        await t.tap(desk);
      });
      await t.pump();
      expect(w.current, same(seat));
      await t.runAsync(() async {
        final selected = await select(w, 'worker-1');
        expect(selected.session.lastReply, contains('梳理预约流程'));
      });
      expect(opened.whereType<String>(), ['pm', 'worker-1']);
      expect(launched, 0);
      await t.pumpWidget(const SizedBox());
    },
  );

  test('reopened profile or renamed seats: isolate managers, batches, duplicates, archives and invalid records', () async {
    manager('pm', 'wave-1');
    worker('old', 'B02a', value: 'OLD REPORT');
    manager('pm', 'wave-2');
    worker('fresh', 'B02a', batch: 'wave-2', value: '本轮交付', rename: true);
    worker('dup-1', 'B02b', value: 'DUP1');
    worker('dup-2', 'B02b', value: 'DUP2');
    worker('archived', 'I05a', value: 'ARCHIVED');
    worker('forged', 'I07x1', forged: true, value: 'FORGED');
    worker('wrong', 'I07x2', wrongTask: true, value: 'WRONG');
    worker('stale', 'I07x3', batch: 'wave-unknown', value: 'STALE');
    worker('wrong-sid', 'I07x4', sid: 'bogus', value: 'BOGUS');
    worker(
      'other-project',
      'I07x5',
      cwd: Directory('${root.path}/other/museum').createSyncPath(),
      value: 'CROSS',
    );
    worker('bad-stop', 'I07x6', stop: 'max_tokens', value: 'TRUNCATED');
    worker('qa', 'Q02e', value: 'EXPECTATION');
    worker('qa', 'Q02e', review: true, value: 'QA-REVIEW');
    manager('elsewhere', 'wave-3');
    worker('other', 'I07x7', manager: 'elsewhere', value: 'UNRELATED');
    final prefs = MemoryPreferenceStore({
      'sidebar': {
        'folders': [folder],
        'archived': ['archived'],
        'teamSpecialists': {
          folder: {'fresh': 'B02a'},
        },
        'teamRoles': {
          folder: {'fresh': 'ba'},
        },
        'teamModes': {folder: 'on-demand'},
      },
    });
    for (var i = 0; i < 2; i++) {
      final w = await load(prefs: prefs);
      final pm = await select(w, 'pm');
      final status = await ask(pm, '请汇总一下项目团队进度');
      expect(status, contains('本轮交付'));
      expect(status, contains('同席多条记录'));
      final snapshot = w.teamDispatch.progress(pm.project, pm).first;
      expect(snapshot.batch, 'wave-2');
      expect(snapshot.render(true), status);
      expect(snapshot.received, 3);
      expect(snapshot.qualified, 1);
      final qa = snapshot.orders.singleWhere((o) => o.order.seat == 'Q02e');
      expect(qa.received, isTrue);
      expect(qa.evidenceReady, isFalse);
      expect(qa.state, ProgressState.unknown);
      final english = await ask(pm, 'team status');
      expect(english, snapshot.render(false));
      expect(english, contains('Multiple records; assignment ambiguous'));
      expect(english, isNot(contains('同席多条记录')));
      expect(status, contains('已回报 2'));
      expect(status, contains('失败 1'));
      expect(
        status,
        isNot(
          matches(
            RegExp(
              'FORGED|EXPECTATION|PRIVATE|ARCHIVED|BOGUS|WRONG|CROSS|STALE|DUP|OLD|UNRELATED|TRUNCATED|QA-REVIEW',
            ),
          ),
        ),
      );
      expect(w.teamDispatch.run(pm.project), isNull);
      expect(w.teamRole(byId(w, 'fresh')), TeamRole.ba);
      expect(w.teamDispatch.history.status(pm, '分析本季度业务人员情况并安排新岗位'), isNull);
      expect(w.teamDispatch.history.status(pm, '汇总下面的人员的情况，重新派发'), isNull);
      SessionToolsSetting.current = () => false;
      final denied = await ask(pm);
      expect(denied, contains('无权读取'));
      expect(denied, isNot(contains('本轮交付')));
      SessionToolsSetting.current = () => true;
      w.dispose();
    }
    expect(launched, 0);
    expect(opened.whereType<String>().toSet(), {'pm'});
  });
}

extension on Directory {
  String createSyncPath() {
    createSync(recursive: true);
    return path;
  }
}
