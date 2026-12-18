import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart';
import 'package:baocode/team_runtime/fixed_input_executor.dart';
import 'package:baocode/team_runtime/project_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

const members = {
  TeamRole.pm: 'manager',
  TeamRole.ba: 'analyst',
  TeamRole.implementation: 'consultant',
  TeamRole.qa: 'tester',
};
const plan = TeamStep.plan,
    ba = TeamStep.requirements,
    impl = TeamStep.candidate,
    blind = TeamStep.expectation,
    review = TeamStep.review,
    summary = TeamStep.summary;
CommandId cmd(String id) => (actor: 'owner', id: id);
Matcher fails(String code) =>
    throwsA(isA<StateError>().having((e) => e.message, 'reason', code));

void main() {
  late Directory root;
  late File file;
  late ProjectStore store;
  late TeamCoordinator team;
  late FixedInputExecutor executor;
  late HttpServer server, crm;
  late List<Map<String, dynamic>> bodies;
  late List<String> requests, crmCalls;
  late String actual;
  late bool pass;
  late int serial;
  late List<ConfirmedSource> sources;
  late DateTime deadline;
  Map<String, Object?>? override;
  Completer<void>? received, release;

  int cost = 3;
  bool echo = false;
  void Function(Map<String, dynamic> value)? amend;
  void connect() {
    executor = FixedInputExecutor(
      store,
      ApiConfig(
        baseUrl: 'http://127.0.0.1:${server.port}',
        userId: 'personal-session',
        headers: const {'personal': 'private'},
      ),
    );
    team = TeamCoordinator(
      executor,
      principal: 'owner',
      model: 'local',
      maxTokens: 500,
      approvedEndpoint: executor.messagesUri,
      costOf: (r) => cost,
    );
  }

  void reopen() {
    store.close();
    store = ProjectStore.open(file, 'demo');
    connect();
  }

  TaskRef ref(TeamStep s) => store.snapshot(s.task).target;
  TeamAssignment bind(TeamStep step) =>
      team.bind(members[step.role]!, step, ref(step));
  QueuedAction queue(TeamStep s) {
    final r = bind(s).queue('run-${serial++}', reservedUnits: 8);
    return store.ready().singleWhere((t) => t.key == r.dispatchKey);
  }

  Future<String> run(TeamStep s) async => (await bind(s).execute(queue(s)))!;
  Future<void> activate() async {
    for (final s in [plan, ba]) {
      final digest = await run(s);
      team.confirm('approve-${serial++}', s, ref(s), digest);
    }
  }

  Map<String, dynamic> prompt(int i) =>
      jsonDecode(bodies[i]['messages'].single['content'] as String)
          as Map<String, dynamic>;
  Receipt send(
    TeamStep step,
    String id, {
    String issue = 'rounding',
    String? replyTo,
    DiscussionKind kind = DiscussionKind.question,
    String? source,
    DateTime? until,
  }) => bind(step).send(
    id: id,
    sourceRef: source ?? bind(step).sources().first['ref'] as String,
    issue: issue,
    text: 'MESSAGE_ANSWER',
    expected: 'clarify',
    deadline: until ?? deadline,
    kind: kind,
    replyTo: replyTo,
  );

  setUp(() async {
    final overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = overrides);
    root = Directory.systemTemp.createTempSync('r4-team-');
    file = File('${root.path}/project.db');
    store = ProjectStore.create(file, 'demo');
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    crm = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    requests = [];
    bodies = [];
    crmCalls = [];
    serial = 0;
    actual = '0.02';
    pass = false;
    override = null;
    cost = 3;
    echo = false;
    amend = null;
    received = null;
    release = null;
    deadline = DateTime.now().add(const Duration(hours: 1));
    crm.listen((req) async {
      crmCalls.add('${req.method} ${req.uri}');
      await req.response.close();
    });
    server.listen((req) async {
      requests.add('${req.method} ${req.uri} ${req.headers.value('personal')}');
      bodies.add(
        jsonDecode(await utf8.decoder.bind(req).join()) as Map<String, dynamic>,
      );
      final input = prompt(bodies.length - 1);
      final value = Map<String, dynamic>.from(input['output'] as Map);
      Map<String, dynamic> results({
        bool sealed = false,
        bool compare = false,
      }) => {
        for (final id in ['round', 'boundary'])
          id: {
            'criterion': 'AC-1',
            'unit': 'CNY',
            'precision': 2,
            'result': id == 'boundary'
                ? 2000
                : sealed
                ? 1
                : (double.parse(actual) * 100).round(),
            if (!compare)
              'derivation': id == 'round' ? 'sum then round' : '100000 * 2%',
            if (compare) ...{
              'expected': id == 'round' ? 1 : 2000,
              'passed': id == 'boundary' || pass,
              'evidence': '$id: compare with sealed integer',
            },
          },
      };
      switch (TeamStep.values.byName(input['step'] as String)) {
        case TeamStep.plan:
          value['scope'] = 'PM_ANSWER';
        case TeamStep.requirements:
          value.addAll({
            'alternatives': 'BA_ANSWER',
            'rules': 'approved aggregate rule',
            'exceptions': 'exclude cross-quarter refunds',
          });
        case TeamStep.candidate:
          value.addAll({
            'actual': results(),
            'mapping': 'IMPLEMENTATION_ONLY',
            'changes': 'group payments',
            'dependencies': 'confirmed rule',
          });
        case TeamStep.expectation:
          value['expected'] = results(sealed: true);
        case TeamStep.review:
          value.addAll({
            'candidate': input['candidate']['digest'],
            'seal': input['seal']['digest'],
            'actual': results(compare: true),
            'passed': pass,
            'evidence': 'AC-1 compare',
          });
        case TeamStep.summary:
          value.addAll({
            'review': input['review']['digest'],
            'scope': 'fixed cases only',
            'unverified': 'no environment integration',
          });
      }
      if (echo) value.addAll(input['output'] as Map<String, dynamic>);
      amend?.call(value);
      if (override != null) value.addAll(override!);
      received?.complete();
      if (release != null) await release!.future;
      final response = req.response;
      response.headers.contentType = ContentType('text', 'event-stream');
      response.write(
        'data: ${jsonEncode({
          'type': 'content_block_start',
          'content_block': {'type': 'text', 'text': jsonEncode(value)},
        })}\n\ndata: {"type":"message_stop"}\n\n',
      );
      await response.close();
    });
    connect();
    sources = [
      for (final (kind, text) in [
        (SourceKind.rule, 'round total at 2%'),
        (
          SourceKind.sample,
          jsonEncode({
            for (final id in ['round', 'boundary'])
              id: {
                'input': id == 'round' ? [25, 25] : [100000],
                'unit': 'CNY',
                'precision': 2,
                'criterion': 'AC-1',
              },
          }),
        ),
        (SourceKind.criterion, 'AC-1'),
      ])
        (
          locator: 'FILE_ANSWER/${kind.name}',
          version: 1,
          text: text,
          kind: kind,
          readers: TeamRole.values.toSet(),
        ),
      (
        locator: 'PRIVATE_FILE',
        version: 2,
        text: 'PRIVATE_ANSWER',
        kind: SourceKind.reference,
        readers: {TeamRole.ba},
      ),
      (
        locator: 'answers',
        version: 1,
        text: 'RAW_ANSWER',
        kind: SourceKind.reference,
        readers: TeamRole.values.toSet(),
      ),
    ];
    team.configure(
      revision: 1,
      members: members,
      sources: sources,
      budget: 120,
    );
  });
  tearDown(() async {
    await server.close(force: true);
    await crm.close(force: true);
    store.close();
    root.deleteSync(recursive: true);
    expect(crmCalls, isEmpty);
    expect(requests, everyElement('POST /v1/messages null'));
  });

  test('four roles on real R3 wire, isolated seal, immutable versions and retest after restart', () async {
    expect(() => queue(impl), fails('DEPENDENCY_MISSING'));
    final p = await run(plan);
    expect(() => queue(ba), fails('CONFIRMATION_REQUIRED'));
    expect(
      () => team.confirm('bad', plan, ref(plan), 'wrong'),
      fails('STALE_TARGET'),
    );
    team.confirm('plan', plan, ref(plan), p);
    final b = await run(ba);
    expect(() => queue(blind), fails('CONFIRMATION_REQUIRED'));
    team.confirm('ba', ba, ref(ba), b);
    send(ba, 'm1');
    send(impl, 'm2', replyTo: 'm1', kind: DiscussionKind.resolved);
    final candidate = queue(impl), expectation = queue(blind);
    final first = await bind(impl).execute(candidate);
    expect(() => queue(review), fails('DEPENDENCY_MISSING'));
    reopen();
    final seal = await bind(blind).execute(expectation);
    expect(prompt(1).toString(), contains('PRIVATE_ANSWER'));
    expect(prompt(2).toString(), isNot(contains('PRIVATE_ANSWER')));
    expect(prompt(3)['sources'], hasLength(3));
    expect(prompt(3).toString(), contains('[25,25]'));
    expect(prompt(2)['businessDecision']['rules'], 'approved aggregate rule');
    expect(prompt(2)['businessDecision']['digest'], b);
    expect(prompt(2)['messages'].single['text'], 'MESSAGE_ANSWER');
    expect(prompt(2).toString(), isNot(contains('BA_ANSWER')));
    for (final marker in [
      'ANSWER',
      'IMPLEMENTATION_ONLY',
      '0.02',
      'personal-session',
      first!,
      p,
      b,
    ]) {
      expect(jsonEncode(bodies[3]), isNot(contains(marker)));
    }
    for (final body in bodies) {
      expect(
        body.keys,
        unorderedEquals(['model', 'messages', 'stream', 'max_tokens']),
      );
      expect(body['messages'], hasLength(1));
    }
    expect(() => queue(blind), fails('ALREADY_SUBMITTED'));
    expect(() => bind(blind).inbox(), fails('FORBIDDEN'));
    for (var i = 0; i < 2; i++) {
      reopen();
      expect(team.inspect(blind)['digest'], seal);
      expect(team.history(blind, 1).single['author'], 'tester');
      expect(
        team.history(blind, 1).single['context'],
        contains(expectation.key),
      );
      expect(team.provenance(1).first['locator'], 'FILE_ANSWER/rule');
    }
    await run(review);
    expect(prompt(4)['candidate']['digest'], first);
    expect(prompt(4)['seal']['digest'], seal);
    expect(store.snapshot(impl.task).failures, isEmpty);
    expect(() => queue(review), fails('ALREADY_SUBMITTED'));
    expect(() => queue(summary), fails('REVIEW_REQUIRED'));
    actual = '0.01';
    pass = true;
    final fixed = await run(impl);
    await run(review);
    expect(prompt(5)['rework']['candidate'], first);
    expect(prompt(5)['rework']['version'], 1);
    expect(prompt(5)['rework']['evidence'], 'AC-1 compare');
    expect(prompt(5)['rework']['comparison']['round']['expected'], 1);
    expect(prompt(6)['candidate']['digest'], fixed);
    expect(prompt(6)['seal']['digest'], seal);
    await run(summary);
    expect(team.history(impl, 1).map((r) => r['version']), [1, 2]);
    expect(team.history(blind, 1), hasLength(1));
    expect(store.snapshot(review.task).spentUnits, 6);
    expect(requests, hasLength(8));
  });

  test(
    'wrong role, stale assignments, cross-step and unapproved routes denied',
    () async {
      expect(() => team.bind('manager', blind, ref(blind)), fails('FORBIDDEN'));
      expect(
        () => team.confirm('bad', review, ref(review), 'x'),
        fails('FORBIDDEN'),
      );
      expect(
        () => TeamCoordinator(
          executor,
          principal: 'owner',
          model: 'local',
          maxTokens: 500,
          approvedEndpoint: Uri.parse('https://unapproved.invalid/'),
          costOf: (_) => 1,
        ),
        throwsStateError,
      );
      expect(
        () => bind(plan).queue('big', reservedUnits: 121),
        fails('BUDGET_EXHAUSTED'),
      );
      final a = bind(plan), ticket = queue(plan);
      expect(a.queue('run-0', reservedUnits: 8).dispatchKey, ticket.key);
      await expectLater(bind(ba).execute(ticket), fails('STALE_TARGET'));
      executor.gate.takeOver(cmd('move'), ref(plan), 'human');
      expect(a.sources, fails('STALE_TARGET'));
      await expectLater(a.execute(ticket), fails('STALE_TARGET'));
      executor.gate.takeOver(cmd('back'), ref(plan), 'manager');
      expect(a.sources, fails('STALE_TARGET'));
      expect(requests, isEmpty);
    },
  );

  test(
    'rejected tool, path and reference proposals cannot publish or invoke CRM',
    () async {
      final outside = File('${root.path}/sample')
        ..writeAsStringSync('baseline');
      for (final bad in <Map<String, Object?>>[
        {
          'tool': {
            'method': 'POST',
            'url': 'http://127.0.0.1:${crm.port}/write',
          },
        },
        {'slot': outside.path, 'role': 'qa'},
        {
          'sources': ['../../sample'],
        },
        {
          'assignments': ['pm', 'qa'],
        },
      ]) {
        override = bad;
        await expectLater(run(plan), throwsStateError);
        expect(team.history(plan, 1), isEmpty);
        expect(store.pending(), isEmpty);
      }
      expect(outside.readAsStringSync(), 'baseline');
      expect(store.snapshot(plan.task).spentUnits, 12);
      expect(requests, hasLength(4));
    },
  );

  test('review must name the exact candidate and seal; cannot pass different actual', () async {
    await activate();
    await run(impl);
    await run(blind);
    for (final field in ['candidate', 'seal', 'actual', 'passed']) {
      override = {field: field == 'passed' ? true : 'wrong'};
      await expectLater(run(review), throwsStateError);
      expect(team.history(review, 1), isEmpty);
    }
    final stale = bind(review), ticket = queue(review);
    executor.gate.revoke(cmd('revoke'), ref(impl));
    await expectLater(stale.execute(ticket), fails('BLOCKED'));
    expect(requests, hasLength(8));
  });

  test(
    'new revision cannot reuse a prior seal, history or input ticket',
    () async {
      await activate();
      await run(impl);
      final old = await run(blind);
      final stale = bind(review), ticket = queue(review);
      team.configure(
        revision: 2,
        members: members,
        sources: [
          (
            locator: sources.first.locator,
            version: 2,
            text: 'new rule',
            kind: SourceKind.rule,
            readers: TeamRole.values.toSet(),
          ),
          ...sources.skip(1),
        ],
        budget: 120,
      );
      reopen();
      expect(store.isReady(ticket), isFalse);
      expect(
        () => team.bind('tester', review, stale.target),
        fails('STALE_TARGET'),
      );
      await activate();
      expect(() => queue(review), fails('DEPENDENCY_MISSING'));
      final fresh = await run(blind);
      expect(fresh, isNot(old));
      expect(prompt(6).toString(), contains('new rule'));
      expect(prompt(6).toString(), isNot(contains('0.02')));
      expect(team.history(blind, 1).single['digest'], old);
    },
  );

  test('changed managed bytes and symlinks fail closed', () async {
    await activate();
    await run(blind);
    await run(impl);
    final row = team.history(blind, 1).single;
    final payload = File('${file.path}.team/${row['blob']}');
    final copy = payload.copySync('${root.path}/copy');
    payload.writeAsStringSync('changed');
    expect(() => queue(review), fails('MATERIAL_INVALID'));
    payload.deleteSync();
    Link(payload.path).createSync(copy.path);
    expect(() => queue(review), fails('MATERIAL_INVALID'));
    expect(requests, hasLength(4));
  });

  test(
    'dependent revocation during transport preparation prevents HTTP',
    () async {
      await activate();
      await run(impl);
      await run(blind);
      final ticket = queue(review);
      final connecting = Completer<void>(), resume = Completer<void>();
      final client = HttpClient()
        ..connectionFactory = (uri, host, port) async {
          connecting.complete();
          await resume.future;
          return Socket.startConnect(uri.host, uri.port);
        };
      final result = HttpOverrides.runZoned(
        () => bind(review).execute(ticket),
        createHttpClient: (_) => client,
      );
      await connecting.future;
      executor.gate.revoke(cmd('revoke'), ref(impl));
      resume.complete();
      expect(await result, isNull);
      reopen();
      expect(store.pending(), isEmpty);
      expect(store.ready(), isEmpty);
      expect(requests, hasLength(4));
    },
  );

  test(
    'a blocker during an actual call charges once without publishing',
    () async {
      received = Completer<void>();
      release = Completer<void>();
      final result = expectLater(run(plan), fails('BLOCKED'));
      await received!.future;
      store.ask(cmd('block'), ref(plan), 'D1');
      release!.complete();
      await result;
      reopen();
      expect(team.history(plan, 1), isEmpty);
      expect(store.snapshot(plan.task).spentUnits, 3);
      expect(store.pending(), isEmpty);
    },
  );

  test('BA and implementation messages persist, require shared references and escalate', () {
    final private = bind(ba)
        .sources()
        .firstWhere((s) => s['text'] == 'PRIVATE_ANSWER');
    expect(
      () => send(ba, 'x', source: private['ref'] as String),
      fails('FORBIDDEN'),
    );
    final first = send(ba, 'q');
    expect(send(ba, 'q'), first);
    reopen();
    expect(bind(impl).inbox().single['text'], 'MESSAGE_ANSWER');
    expect(
      () => send(impl, 'r', replyTo: 'other', kind: DiscussionKind.unresolved),
      fails('WRONG_REFERENCE'),
    );
    send(impl, 'r', replyTo: 'q', kind: DiscussionKind.unresolved);
    send(ba, 'r2', replyTo: 'r', kind: DiscussionKind.unresolved);
    reopen();
    team.checkDeadlines();
    expect(team.escalations().single['rounds'], 2);
    expect(
      store.snapshot(ba.task).questions,
      store.snapshot(impl.task).questions,
    );
    expect(() => bind(impl), fails('BLOCKED'));
    expect(store.ready(), isEmpty);
    expect(requests, isEmpty);
  });

  test(
    'opposing waits are escalated immediately and overdue messages archived',
    () {
      send(ba, 'one');
      send(impl, 'two', issue: 'other');
      expect(team.escalations(), hasLength(2));
      for (final s in [ba, impl]) {
        for (final q in store.snapshot(s.task).questions) {
          store.answer(cmd('${s.name}-$q'), ref(s), q, 'D1');
        }
      }
      send(ba, 'three', issue: 'third');
      final db = sqlite3.open(file.path);
      try {
        db.execute("UPDATE team_thread SET deadline=0 WHERE issue='third'");
      } finally {
        db.close();
      }
      reopen();
      expect(() => bind(impl), fails('BLOCKED'));
      expect(team.escalations(), hasLength(3));
      expect(requests, isEmpty);
    },
  );
  test('prior owner messages cannot escalate against a new assignment', () {
    send(ba, 'q');
    executor.gate.takeOver(cmd('out'), ref(impl), 'human');
    executor.gate.takeOver(cmd('back'), ref(impl), 'consultant');
    final db = sqlite3.open(file.path);
    try {
      db.execute('UPDATE team_thread SET deadline=0');
    } finally {
      db.close();
    }
    reopen();
    team.checkDeadlines();
    expect(team.escalations(), isEmpty);
    expect(bind(impl).inbox(), isEmpty);
    expect(store.snapshot(ba.task).questions, isEmpty);
  });

  test(
    'two failed retests stop a third repair and preserve the seal',
    () async {
      await activate();
      final seal = await run(blind);
      for (var round = 0; round < 3; round++) {
        actual = '0.0${round + 2}';
        await run(impl);
        await run(review);
      }
      for (var i = 0; i < 2; i++) {
        reopen();
        expect(store.snapshot(impl.task).failures, {'AC-1:round': 2});
        expect(() => queue(impl), fails('BLOCKED'));
        expect(team.inspect(blind)['digest'], seal);
        expect(team.history(review, 1), hasLength(3));
      }
    },
  );

  void swap(TeamStep step) {
    executor.gate.takeOver(cmd('out-${serial++}'), ref(step), 'human');
    executor.gate.takeOver(
      cmd('back-${serial++}'),
      ref(step),
      members[step.role]!,
    );
  }

  test(
    'a paid reply survives artifact rollback and can be delivered only once',
    () async {
      final db = sqlite3.open(file.path);
      final ticket = queue(plan);
      try {
        db.execute(
          "CREATE TRIGGER reject BEFORE INSERT ON team_artifact BEGIN SELECT RAISE(ABORT,'retry'); END",
        );
        await expectLater(
          bind(plan).execute(ticket),
          throwsA(isA<SqliteException>()),
        );
        expect(store.snapshot(plan.task).spentUnits, 3);
        expect(store.pending(), isEmpty);
        expect(team.history(plan, 1), isEmpty);
        reopen();
        expect(() => queue(plan), fails('DELIVERY_PENDING'));
        expect(bind(plan).resumeDelivery, throwsA(isA<SqliteException>()));
        db.execute('DROP TRIGGER reject');
      } finally {
        db.close();
      }
      reopen();
      cost = 11;
      final digest = await bind(plan).execute(ticket);
      expect(team.inspect(plan)['digest'], digest);
      expect(bind(plan).resumeDelivery(), isNull);
      expect(await bind(plan).execute(ticket), isNull);
      expect(requests, hasLength(1));
      expect(store.snapshot(plan.task).spentUnits, 3);
    },
  );

  test(
    'overspend cancels an old queued QA ticket and survives restart',
    () async {
      team.configure(
        revision: 2,
        members: members,
        sources: sources,
        budget: 2,
      );
      cost = 0;
      QueuedAction one(TeamStep s) {
        final r = bind(s).queue('small-${serial++}', reservedUnits: 1);
        return store.ready().singleWhere((a) => a.key == r.dispatchKey);
      }

      for (final step in [plan, ba]) {
        final digest = await bind(step).execute(one(step));
        team.confirm('ok-${step.name}', step, ref(step), digest!);
      }
      final candidate = one(impl), qa = one(blind);
      cost = 3;
      await bind(impl).execute(candidate);
      expect(store.snapshot(impl.task).spentUnits, 3);
      for (var i = 0; i < 2; i++) {
        reopen();
        expect(store.isReady(qa), isFalse);
        expect(store.snapshot(blind.task).reservedUnits, 0);
        expect(await bind(blind).execute(qa), isNull);
        expect(() => one(blind), fails('BUDGET_EXHAUSTED'));
      }
      expect(requests, hasLength(3));
    },
  );

  test('final gate includes its reservation exactly once and rechecks spending after claim', () async {
    await activate();
    final ticket = queue(impl);
    final db = sqlite3.open(file.path);
    try {
      db.execute(
        "CREATE TRIGGER overspend AFTER INSERT ON model_call BEGIN UPDATE action SET spent=119 WHERE task='team.plan'; END",
      );
      expect(await bind(impl).execute(ticket), isNull);
      expect(store.snapshot(impl.task).reservedUnits, 0);
      expect(store.pending(), isEmpty);
      expect(requests, hasLength(2));
    } finally {
      db.close();
    }
  });

  test(
    'overrun leaves another genuinely started call reserved until settlement',
    () async {
      await activate();
      final one = queue(impl), other = queue(blind);
      received = Completer<void>();
      release = Completer<void>();
      final wait = release!;
      final running = bind(blind).execute(other);
      await received!.future;
      received = null;
      release = null;
      cost = 133;
      await bind(impl).execute(one);
      expect(store.pending().single.target.task, blind.task);
      expect(store.snapshot(blind.task).reservedUnits, 8);
      cost = 4;
      wait.complete();
      expect(await running, isNotNull);
      expect(store.snapshot(blind.task).spentUnits, 4);
      expect(store.snapshot(blind.task).reservedUnits, 0);
      expect(() => queue(review), fails('BUDGET_EXHAUSTED'));
    },
  );

  test('replacement candidate and reseal invalidate queued reviews and preserve version history', () async {
    await activate();
    final first = await run(impl);
    final sealed = await run(blind);
    final old = queue(review);
    swap(impl);
    reopen();
    expect(store.isReady(old), isFalse);
    expect(store.snapshot(review.task).reservedUnits, 0);
    expect(await bind(review).execute(old), isNull);
    expect(team.inspect(blind)['digest'], sealed);
    actual = '0.01';
    pass = true;
    final second = await run(impl);
    expect(second, isNot(first));
    final next = queue(review);
    swap(blind);
    expect(store.isReady(next), isFalse);
    final newSeal = await run(blind);
    expect(newSeal, isNot(sealed));
    await run(review);
    final oldSummary = queue(summary);
    swap(impl);
    expect(store.isReady(oldSummary), isFalse);
    expect(store.snapshot(summary.task).reservedUnits, 0);
    expect(() => queue(summary), fails('DEPENDENCY_MISSING'));
    await run(impl);
    await run(review);
    await run(summary);
    expect(team.history(blind, 1).map((r) => r['version']), [1, 2]);
    expect(team.history(impl, 1).map((r) => r['version']), [1, 2, 3]);
    expect(team.history(review, 1).map((r) => r['version']), [1, 2]);
    expect((team.inspect(review)['body'] as Map)['seal'], newSeal);
  });

  test(
    'upstream reassignment fences a running review, late cost retained once',
    () async {
      await activate();
      await run(impl);
      await run(blind);
      received = Completer<void>();
      release = Completer<void>();
      final pending = bind(review).execute(queue(review));
      await received!.future;
      final other = ProjectStore.open(file, 'demo');
      try {
        other.reassign(cmd('other'), ref(impl), 'human');
      } finally {
        other.close();
      }
      expect(store.pending().single.state, 'stopping');
      release!.complete();
      expect(await pending, isNull);
      expect(store.pending(), isEmpty);
      expect(store.snapshot(review.task).spentUnits, 3);
      expect(team.history(review, 1), isEmpty);
    },
  );

  test('echoes, invalid samples, mismatched evidence and missing cases cannot pass', () async {
    final sample = sources[1];
    for (final invalid in [
      '{}',
      '0.25',
      '{"x":{"input":["25"],"criterion":"AC-1","unit":"CNY","precision":2}}',
    ]) {
      expect(
        () => team.configure(
          revision: 2,
          members: members,
          sources: [
            sources.first,
            (
              locator: sample.locator,
              kind: sample.kind,
              readers: sample.readers,
              version: 2,
              text: invalid,
            ),
            ...sources.skip(2),
          ],
          budget: 120,
        ),
        fails('INVALID_SAMPLE'),
      );
    }
    echo = true;
    await expectLater(run(plan), throwsStateError);
    echo = false;
    await activate();
    for (final step in [impl, blind]) {
      override = {step == impl ? 'actual' : 'expected': 'string'};
      await expectLater(run(step), throwsStateError);
      override = null;
      amend = (v) =>
          (v[step == impl ? 'actual' : 'expected'] as Map).remove('boundary');
      await expectLater(run(step), throwsStateError);
      amend = null;
      await run(step);
    }
    for (final (key, bad) in [
      ('unit', 'USD'),
      ('precision', 3),
      ('criterion', 'wrong'),
      ('expected', 2),
      ('result', '2'),
      ('passed', true),
    ]) {
      amend = (v) => v['actual']['round'][key] = bad;
      await expectLater(run(review), throwsStateError);
    }
    expect(team.history(review, 1), isEmpty);
    expect(() => queue(summary), fails('DEPENDENCY_MISSING'));
    expect(store.snapshot(impl.task).failures, isEmpty);
  });

  test(
    'missing case proofs are tracked independently and consecutively',
    () async {
      await activate();
      await run(impl);
      await run(blind);
      for (final id in ['round', 'boundary', 'round', 'round']) {
        amend = (value) => (value['actual'][id] as Map).remove('evidence');
        await expectLater(
          run(review),
          fails('MISSING_EVIDENCE:AC-1:$id:evidence'),
        );
        reopen();
      }
      expect(
        store.snapshot(review.task).questions.single,
        startsWith('MISSING_EVIDENCE:AC-1:round:evidence'),
      );
      expect(() => queue(review), fails('BLOCKED'));
      expect(requests, hasLength(8));
    },
  );

  test(
    'same missing evidence twice is durable and replay is not a submission',
    () async {
      await activate();
      await run(impl);
      await run(blind);
      await run(review);
      actual = '0.03';
      await run(impl);
      override = {'evidence': ''};
      final ticket = queue(review);
      await expectLater(
        bind(review).execute(ticket),
        fails('MISSING_EVIDENCE:review'),
      );
      expect(await bind(review).execute(ticket), isNull);
      expect(store.snapshot(review.task).questions, isEmpty);
      swap(review);
      reopen();
      await expectLater(run(review), fails('MISSING_EVIDENCE:review'));
      swap(review);
      reopen();
      expect(
        store.snapshot(review.task).questions.single,
        startsWith('MISSING_EVIDENCE:review'),
      );
      expect(() => queue(review), fails('BLOCKED'));
      expect(store.snapshot(impl.task).failures, isEmpty);
      expect(requests, hasLength(8));
    },
  );

  test(
    'two unchanged corrections survive handoff and ignore layout whitespace',
    () async {
      await activate();
      await run(impl);
      await run(blind);
      await run(review);
      expect(store.snapshot(impl.task).failures, isEmpty);
      override = {'mapping': '  IMPLEMENTATION_ONLY  '};
      await run(impl);
      override = null;
      await run(review);
      swap(impl);
      reopen();
      await run(impl);
      swap(impl);
      reopen();
      expect(
        store.snapshot(impl.task).questions.single,
        startsWith('noChange'),
      );
      expect(store.snapshot(impl.task).failures, {'AC-1:round': 1});
      expect(() => queue(impl), fails('BLOCKED'));
      expect(() => queue(review), fails('BLOCKED'));
      expect(requests, hasLength(8));
    },
  );

  test(
    'live deadline blocks queued work without another send or manual check',
    () async {
      await activate();
      send(
        ba,
        'timeout',
        until: DateTime.now().add(const Duration(milliseconds: 250)),
      );
      final ticket = queue(impl);
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(team.escalations().single['issue'], 'rounding');
      expect(store.snapshot(impl.task).reservedUnits, 0);
      expect(store.isReady(ticket), isFalse);
      reopen();
      expect(() => queue(impl), fails('BLOCKED'));
      expect(requests, hasLength(2));
    },
  );

  test(
    'deadline expiring at the final gate commits escalation before dispatch',
    () async {
      await activate();
      send(ba, 'timeout');
      final ticket = queue(impl);
      final db = sqlite3.open(file.path);
      try {
        db.execute(
          "CREATE TRIGGER expire AFTER INSERT ON model_call BEGIN UPDATE team_thread SET deadline=0; END",
        );
        expect(await bind(impl).execute(ticket), isNull);
        expect(team.escalations(), hasLength(1));
        expect(store.pending(), isEmpty);
        expect(store.snapshot(impl.task).reservedUnits, 0);
        expect(requests, hasLength(2));
      } finally {
        db.close();
      }
    },
  );

  test('version 4 migration preserves messages, splits a repeated issue by participant epochs', () {
    send(ba, 'legacy');
    final db = sqlite3.open(file.path);
    try {
      db.execute('''
        PRAGMA foreign_keys=OFF;
        CREATE TABLE legacy(id TEXT PRIMARY KEY,revision INTEGER NOT NULL,source TEXT NOT NULL,issue TEXT NOT NULL,deadline INTEGER NOT NULL,state TEXT NOT NULL,rounds INTEGER NOT NULL,waiting TEXT,UNIQUE(revision,source,issue));
        INSERT INTO legacy SELECT id,revision,source,issue,deadline,state,rounds,waiting FROM team_thread;
        DROP TABLE team_thread;
        ALTER TABLE legacy RENAME TO team_thread;
        DROP TABLE team_delivery;
        DROP TABLE team_attempt;
        PRAGMA user_version=4;
      ''');
      reopen();
      expect(db.userVersion, 5);
      expect(bind(impl).inbox().single['id'], 'legacy');
      swap(impl);
      send(ba, 'new');
      expect(bind(impl).inbox().single['id'], 'new');
      expect(
        () => send(
          impl,
          'wrong',
          replyTo: 'legacy',
          kind: DiscussionKind.resolved,
        ),
        fails('WRONG_REFERENCE'),
      );
      send(impl, 'reply', replyTo: 'new', kind: DiscussionKind.resolved);
      db.execute("UPDATE team_thread SET deadline=0 WHERE state='archived'");
      reopen();
      expect(team.escalations(), isEmpty);
      expect(bind(ba).inbox().single['id'], 'reply');
      expect(db.select('SELECT * FROM team_thread'), hasLength(2));
      expect(db.select('SELECT * FROM team_message'), hasLength(3));
      expect(db.select('PRAGMA foreign_key_check'), isEmpty);
    } finally {
      db.close();
    }
  });

  test(
    'registered seal metadata substitution is rejected even in history',
    () async {
      await activate();
      await run(blind);
      final db = sqlite3.open(file.path);
      try {
        db.execute(
          "UPDATE team_artifact SET author='consultant' WHERE task=?",
          [blind.task],
        );
      } finally {
        db.close();
      }
      reopen();
      expect(() => team.history(blind, 1), fails('MATERIAL_INVALID'));
      expect(() => team.inspect(blind), throwsStateError);
    },
  );
}
