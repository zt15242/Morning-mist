import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:baocode/team_runtime/ledger_identity.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

import 'ledger_message_process.dart' show MessageFixture, MessageBudget;

// Count accepted TCP sockets independently of requests, including those for
// which the client revoked its grant after postUrl and sent no HTTP at all.
final class _Listener extends Stream<Socket> implements ServerSocket {
  _Listener(this.server);
  final ServerSocket server;
  int accepted = 0;
  final connected = Completer<void>();
  @override
  InternetAddress get address => server.address;
  @override
  int get port => server.port;
  @override
  Future<ServerSocket> close() => server.close();
  @override
  StreamSubscription<Socket> listen(
    void Function(Socket)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => server.listen(
    (s) {
      accepted++;
      if (!connected.isCompleted) connected.complete();
      onData!(s);
    },
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );
}

final class _Override extends HttpOverrides {
  int calls = 0;
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    calls++;
    throw StateError('unexpected override');
  }
}

String _frames({
  String model = LiveProposalCodec.model,
  String text = '{"ref":"S1","result":true}',
  String reason = 'end_turn',
  bool tail = true,
  Object? output = 3,
  String block = 'text',
  int index = 0,
  String tier = 'standard',
}) {
  final events = [
    {
      'type': 'message_start',
      'message': {
        'id': 'msg',
        'model': model,
        'type': 'message',
        'role': 'assistant',
        'content': [],
        'usage': {
          'input_tokens': 2,
          'output_tokens': 1,
          'cache_read_input_tokens': 0,
          'cache_creation_input_tokens': 0,
          'service_tier': tier,
        },
      },
    },
    {'type': 'ping'},
    {
      'type': 'content_block_start',
      'index': index,
      'content_block': {'type': block, 'text': ''},
    },
    {
      'type': 'content_block_delta',
      'index': 0,
      'delta': {'type': 'text_delta', 'text': text},
    },
    {'type': 'content_block_stop', 'index': 0},
    {
      'type': 'message_delta',
      'delta': {'stop_reason': reason, 'stop_sequence': null},
      'usage': {'output_tokens': ?output},
    },
    if (tail) {'type': 'message_stop'},
  ];
  return events
      .map((e) => 'event: ${e['type']}\ndata: ${jsonEncode(e)}\n\n')
      .join();
}

void main() {
  late MessageFixture auth;
  late Directory dir;
  late OfflineLedger db;
  late _Listener tcp;
  late HttpServer server;
  late Completer<void> receivedBody;
  late int incomplete;
  late List<
    ({
      String method,
      String path,
      Map<String, List<String>> headers,
      List<int> bytes,
    })
  >
  requests;
  late Future<void> Function(HttpResponse) respond;
  late OfflineMessage pm;
  late BudgetPreview first;
  final end = DateTime.utc(2027);
  BigInt n(int x) => BigInt.from(x);
  late MessageBudget budget;
  void limit(int amount, {String? project, String? batch, String? parent}) =>
      budget.limit(amount, project: project, batch: batch, parent: parent);
  BudgetPreview preview(
    OfflineMessage msg,
    String id, {
    String p = 'a',
    String batch = 'trial',
    String? trial,
    int amount = 20,
    bool independent = true,
  }) => budget.preview(
    msg,
    id,
    p: p,
    batch: batch,
    trial: trial,
    amount: amount,
    independent: independent,
  );
  Future<void> send() => db.sendMessage(first, pm);
  void reopen() {
    db.close();
    auth.hook = null;
    auth.messageHook = null;
    db = OfflineLedger.open(dir, auth);
    pm = db.previewMessage(MessageTask.plan);
  }

  void twice(void Function() check) {
    for (var i = 0; i < 2; i++) {
      reopen();
      check();
    }
  }

  void frames(String s) {
    respond = (r) async {
      r.write(s);
    };
  }

  Future<void> requirements(String reply) async {
    await send();
    final ba = db.previewMessage(MessageTask.requirements);
    expect(preview(ba, 'ba', batch: 'base').canReserve, isFalse);
    auth.plans.add(db.messagePosition('pm').evidence!);
    frames(reply);
    await db.sendMessage(preview(ba, 'ba', batch: 'base'), ba);
  }

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('r7b-');
    auth = MessageFixture(await OfflineLoopback.bind());
    tcp = _Listener(auth.receiver.listener);
    server = HttpServer.listenOn(tcp);
    requests = [];
    receivedBody = Completer<void>();
    incomplete = 0;
    frames(_frames());
    server.listen((req) async {
      final headers = <String, List<String>>{};
      req.headers.forEach((key, values) => headers[key] = values);
      final bytes = <int>[];
      requests.add((
        method: req.method,
        path: req.uri.toString(),
        headers: headers,
        bytes: bytes,
      ));
      try {
        await for (final chunk in req) {
          bytes.addAll(chunk);
        }
      } on IOException {
        incomplete++;
        return;
      } finally {
        if (!receivedBody.isCompleted) receivedBody.complete();
      }
      final response = req.response;
      response.headers
        ..set('request-id', 'req_${requests.length}')
        ..contentType = ContentType('text', 'event-stream');
      try {
        await respond(response);
        await response.close();
      } on IOException {
        /* deliberate abort */
      }
    });
    db = OfflineLedger.create(dir, auth, {'a', 'b', 'c'});
    budget = MessageBudget(auth, () => db);
    limit(100);
    for (final p in db.projects.keys) {
      limit(80, project: p);
      limit(80, project: p, batch: 'trial');
    }
    limit(80, project: 'a', batch: 'base');
    pm = db.previewMessage(MessageTask.plan);
    first = preview(pm, 'pm');
  });
  tearDown(() async {
    db.close();
    await server.close(force: true);
    await auth.receiver.listener.close();
    dir.deleteSync(recursive: true);
  });

  test('C6/C7 only explicit approval reaches exact wire, no override, replays or stale boot', () async {
    final global = _Override(), zone = _Override();
    expect((tcp.accepted, auth.leases), (0, 0));
    auth.grants.clear();
    await expectLater(send(), throwsStateError);
    auth.grants.add(first.approval.digest);
    await expectLater(
      db.sendMessage(first, db.previewMessage(MessageTask.requirements)),
      throwsStateError,
    );
    expect((tcp.accepted, auth.leases), (0, 0));
    expect(() => pm.bytes.add(0), throwsUnsupportedError);
    HttpOverrides.global = global;
    try {
      await HttpOverrides.runWithHttpOverrides(
        () => Future.wait([send(), send()]),
        zone,
      );
    } finally {
      HttpOverrides.global = null;
    }
    expect((global.calls, zone.calls, auth.leases, auth.checks), (0, 0, 1, 1));
    final r = requests.single;
    expect((r.method, r.path), ('POST', '/v1/messages?beta=true'));
    expect(r.bytes, pm.bytes);
    expect(
      r.headers.keys,
      unorderedEquals([
        'host',
        'user-agent',
        'content-type',
        'anthropic-version',
        'x-api-key',
        'accept-encoding',
        'transfer-encoding',
      ]),
    );
    expect(r.headers['x-api-key'], ['offline-placeholder']);
    expect(r.headers['host'], ['127.0.0.1:${server.port}']);
    expect(r.headers['anthropic-version'], ['2023-06-01']);
    final body = jsonDecode(utf8.decode(r.bytes)) as Map;
    expect(body.keys, ['model', 'messages', 'max_tokens', 'stream']);
    expect((body['messages'] as List).single['role'], 'user');
    twice(() {
      final m = db.messagePosition('pm');
      expect(
        (m.outcome, m.delivered, m.canRegenerate, m.request),
        (MessageOutcome.accepted, true, false, 'req_1'),
      );
      expect(db.replayMessage('pm'), isFalse);
      expect(db.dispatchPosition('pm').postings, 1);
      expect(db.pricing.positions.values.single.estimate, n(2));
      expect(db.pricing.held, n(2));
    });
    await send();
    expect((requests.length, tcp.accepted), (1, 1));
  });
  for (final (label, reply, terminal, known, eligible) in [
    ('end', _frames(), true, true, false),
    ('max', _frames(reason: 'max_tokens'), true, true, true),
    (
      'missing usage',
      _frames(reason: 'max_tokens', output: null),
      true,
      false,
      false,
    ),
    (
      'missing stop',
      _frames(reason: 'max_tokens', tail: false),
      false,
      false,
      false,
    ),
    ('refusal', _frames(reason: 'refusal'), true, true, false),
    ('wrong model', _frames(model: 'alias'), false, false, false),
    ('decreasing', _frames(output: 0), true, false, false),
    ('fractional', _frames(output: 3.0), true, false, false),
    ('wrong tier', _frames(tier: 'extra'), true, false, false),
    ('over cap', _frames(output: 129), true, false, false),
    (
      'format',
      _frames(text: '{"ref":"S1","ref":"S1","result":false}'),
      true,
      true,
      true,
    ),
    (
      'wrong ref',
      _frames(text: '{"ref":"S2","result":true}'),
      true,
      true,
      true,
    ),
    ('fence', _frames(text: '```json{} ```'), true, true, true),
  ]) {
    test('D8 $label: terminal / charge / delivery / regeneration', () async {
      await requirements(reply);
      twice(() {
        final p = db.dispatchPosition('ba'), m = db.messagePosition('ba');
        expect((p.terminal, p.seated, p.postings), (terminal, !terminal, 1));
        expect(
          db.pricing.positions.values
              .singleWhere((p) => p.quote.attempt == 'attempt-ba')
              .estimate,
          known ? n(2) : null,
        );
        expect((m.delivered, m.canRegenerate), (label == 'end', eligible));
        expect(m.usage, contains('input_tokens'));
        expect(requests.length, 2);
      });
      final ba = db.previewMessage(MessageTask.requirements);
      limit(20, project: 'a', batch: 'other');
      await expectLater(
        db.sendMessage(preview(ba, 'fake', batch: 'other'), ba),
        throwsStateError,
      );
      if (!eligible) {
        expect(
          () => limit(20, project: 'a', batch: 'retry', parent: 'ba'),
          throwsStateError,
        );
      }
      expect(requests.length, 2);
    });
  }
  for (final success in [true, false]) {
    test(
      'D8 explicit regeneration once, parent and both charges retained success=$success',
      () async {
        await requirements(_frames(reason: 'max_tokens'));
        final parent = db.dispatchPosition('ba');
        reopen();
        limit(20, project: 'a', batch: 'retry', parent: 'ba');
        expect(requests.length, 2);
        final msg = db.previewMessage(MessageTask.requirements);
        final v = preview(msg, 'retry', batch: 'retry');
        final t = jsonDecode(v.approval.reviewText);
        expect(t['regeneration']['attempt'], 'attempt-ba');
        expect(t['regeneration']['failure'], db.messagePosition('ba').evidence);
        frames(_frames(reason: success ? 'end_turn' : 'max_tokens'));
        await Future.wait([db.sendMessage(v, msg), db.sendMessage(v, msg)]);
        twice(() {
          expect(requests.length, 3);
          expect(requests[2].bytes, requests[1].bytes);
          expect(db.dispatchPosition('retry').call, isNot(parent.call));
          expect(db.messagePosition('retry').delivered, success);
          expect(db.messagePosition('ba').canRegenerate, isFalse);
          expect(db.messagePosition('retry').canRegenerate, isFalse);
          expect(db.pricing.held, n(6));
          expect(
            () => limit(20, project: 'a', batch: 'more', parent: 'retry'),
            throwsStateError,
          );
        });
      },
    );
  }
  for (final step in DispatchStep.values) {
    for (final after in [false, true]) {
      test('D3 receiver ${step.name} after=$after twice', () async {
        var hit = false;
        auth.hook = (s, committed) {
          if (step == DispatchStep.notStarted &&
              s == DispatchStep.consumed &&
              committed) {
            auth.valid = false;
          }
          if (s == step && after == committed) {
            hit = true;
            throw StateError('power loss');
          }
        };
        await expectLater(send(), throwsA(anything));
        expect(hit, isTrue);
        final exists = step != DispatchStep.reserved || after;
        final armed =
            step.index > DispatchStep.prepared.index ||
            (step == DispatchStep.prepared && after);
        final consumed =
            step.index > DispatchStep.starting.index ||
            (step == DispatchStep.starting && after);
        final unsent = !armed || (step == DispatchStep.notStarted && after);
        final received =
            step.index >= DispatchStep.running.index &&
            step != DispatchStep.notStarted;
        final terminal =
            step.index > DispatchStep.evidence.index ||
            (step == DispatchStep.evidence && after);
        // Let the independent server drain the synchronous submission when B
        // itself throws. The application must not retry to obtain this count.
        if (step.index >= DispatchStep.starting.index) {
          await tcp.connected.future.timeout(const Duration(seconds: 2));
        }
        if (received) {
          await receivedBody.future.timeout(const Duration(seconds: 2));
          final raw = requests.single.bytes;
          expect(raw, pm.bytes.take(raw.length));
          if (step != DispatchStep.running) expect(incomplete, 0);
          if (incomplete == 0) expect(raw, pm.bytes);
        }
        for (var pass = 0; pass < 2; pass++) {
          reopen();
          if (!exists) {
            expect(db.pricing.positions, isEmpty);
            await expectLater(send(), throwsStateError);
          } else {
            final p = db.dispatchPosition('pm');
            expect(
              (p.reserved, p.consumed, p.seated, p.unsent, p.terminal),
              (
                !unsent && !consumed,
                consumed,
                !terminal && !unsent,
                unsent,
                terminal,
              ),
            );
            expect(
              p.held,
              n(
                unsent
                    ? 0
                    : terminal
                    ? 2
                    : 20,
              ),
            );
            expect(p.postings, terminal || unsent ? 1 : 0);
            expect(
              db.budgetPosition('pm').attempts,
              consumed || !unsent ? 1 : 0,
            );
            await send();
            if (terminal) {
              expect(db.replayMessage('pm'), pass == 0);
            }
          }
          expect(requests.length, received ? 1 : 0);
          expect(
            tcp.accepted,
            step.index >= DispatchStep.starting.index ? 1 : 0,
          );
        }
      });
    }
  }
  for (final after in [false, true]) {
    for (final step in [MessageStep.headers, MessageStep.delivery]) {
      test('C5 recover $step after=$after', () async {
        auth.messageHook = (s, c) {
          if (step == s && after == c) throw StateError('lost');
        };
        await expectLater(send(), throwsStateError);
        for (var i = 0; i < 2; i++) {
          reopen();
          expect(
            db.replayMessage('pm'),
            step == MessageStep.delivery && !after && i == 0,
          );
          expect(
            db.dispatchPosition('pm').postings,
            step == MessageStep.headers ? 0 : 1,
          );
          expect(
            db.messagePosition('pm').delivered,
            step == MessageStep.delivery,
          );
          expect(requests.length, 1);
        }
      });
    }
  }
  for (final condition in [
    'lease',
    'revoked',
    'expired',
    'takeover',
    'budget',
    'interrupt',
    'closed',
  ]) {
    test('A7 $condition during ready cannot send even after dequeue', () async {
      final ready = Completer<void>(), resume = Completer<void>();
      auth.ready = () {
        ready.complete();
        return resume.future;
      };
      final running = send();
      await ready.future;
      await tcp.connected.future.timeout(const Duration(seconds: 2));
      expect(requests, isEmpty);
      expect(tcp.accepted, 1);
      switch (condition) {
        case 'lease':
          auth.valid = false;
        case 'revoked':
          auth.grants.clear();
        case 'expired':
          auth.trustedUtc = auth.trustedUtc.add(const Duration(seconds: 30));
        case 'takeover':
          auth.dependencies = false;
        case 'budget':
          limit(19, project: 'a');
        case 'interrupt':
          expect(db.interruptMessage(db.dispatchKey(first)), isTrue);
        case 'closed':
          db.close();
      }
      resume.complete();
      await running;
      twice(() {
        expect(requests, isEmpty);
        final p = db.dispatchPosition('pm');
        expect(p.consumed, isFalse);
        expect(p.held, n(condition == 'closed' ? 20 : 0));
      });
    });
  }
  for (final key in ['grant', 'lease', 'epoch', 'risk', 'stop']) {
    test('C6 takeover between A and B: $key', () async {
      auth.hook = (s, c) {
        if (s != DispatchStep.consumed || !c) return;
        switch (key) {
          case 'grant':
            auth.grants.clear();
          case 'lease':
            auth.valid = false;
          case 'epoch':
            auth.dependencies = false;
          case 'risk':
            auth.riskPolicy = DispatchRiskPolicy(
              amount: n(0),
              count: 0,
              concurrent: 0,
              owner: 'owner',
              reason: 'freeze',
              expires: end,
              version: 1,
            );
          case 'stop':
            db.interruptMessage(db.dispatchKey(first));
        }
      };
      await expectLater(send(), throwsA(anything));
      await tcp.connected.future.timeout(const Duration(seconds: 2));
      twice(() {
        expect((tcp.accepted, requests.length), (1, 0));
        final p = db.dispatchPosition('pm');
        expect(
          (p.unsent, p.consumed, p.seated, p.held),
          (true, true, false, n(0)),
        );
        expect(db.budgetPosition('pm').attempts, 1);
      });
    });
  }
  for (final status in [301, 307, 308, 401, 429, 500, 529]) {
    test('HTTP $status never follows or retries', () async {
      respond = (r) async {
        r.statusCode = status;
        r.headers
          ..set('location', '${auth.receiver.uri}/follow')
          ..set('retry-after', '0');
        r.write('discard');
      };
      await send();
      twice(() {
        final p = db.dispatchPosition('pm');
        expect((p.seated, p.terminal, p.held), (true, false, n(20)));
        expect(db.messagePosition('pm').status, status);
        expect((tcp.accepted, requests.length), (1, 1));
      });
    });
  }
  for (final (label, body) in <(String, List<int>)>[
    ('malformed utf8', [255]),
    ('bad JSON', 'data: {\n\n'.codeUnits),
    (
      'duplicate key',
      'data: {"type":"ping","ty\\u0070e":"ping"}\n\n'.codeUnits,
    ),
    ('depth', ('data: ${'[' * 20}${']' * 20}\n\n').codeUnits),
    ('surplus event', (_frames() + _frames()).codeUnits),
    ('frame count', ('data: {"type":"ping"}\n\n' * 1025 + _frames()).codeUnits),
    ('text', _frames(text: 'X' * 32769).codeUnits),
    ('body', (' ' * 262145).codeUnits),
    ('block', _frames(block: 'thinking').codeUnits),
    ('index', _frames(index: 1).codeUnits),
    ('error', 'data: {"type":"error"}\n\n'.codeUnits),
  ]) {
    test('strict rejection $label', () async {
      respond = (r) async {
        r.add(body);
      };
      await send();
      twice(() {
        expect(db.messagePosition('pm').outcome, MessageOutcome.protocol);
        expect(db.dispatchPosition('pm').seated, isTrue);
        expect(requests.length, 1);
      });
    });
  }
  void policy(int r, int k, int c) {
    final rule = DispatchRiskPolicy(
      amount: n(r),
      count: k,
      concurrent: c,
      owner: 'owner',
      reason: 'exception',
      expires: end,
      version: 1,
    );
    auth.riskPolicy = rule;
    auth.approved.add(rule.digestFor(db));
  }

  BudgetApproval isolate(String id) => db.proposeIsolation(
    id,
    owner: 'owner',
    reason: 'fixture',
    stopEvidence: 'isolated',
  );
  void approve(String id) {
    final a = isolate(id);
    auth.approved.add(a.digest);
    auth.proof.add(a.digest);
    db.isolateDispatch(a);
  }

  test('A2/B2 independent unknowns R40 K2 C3 and late terminal', () async {
    frames(_frames(tail: false));
    await send();
    expect(() => isolate('pm'), throwsStateError);
    policy(19, 2, 3);
    expect(() => isolate('pm'), throwsStateError);
    policy(40, 2, 3);
    final unsigned = isolate('pm');
    auth.approved.add(unsigned.digest);
    expect(() => db.isolateDispatch(unsigned), throwsStateError);
    approve('pm');
    reopen();
    expect(preview(pm, 'b', p: 'b', independent: false).canReserve, isFalse);
    await db.sendMessage(preview(pm, 'b', p: 'b'), pm);
    policy(40, 1, 3);
    expect(() => isolate('b'), throwsStateError);
    policy(40, 2, 3);
    approve('b');
    policy(40, 2, 2);
    expect(preview(pm, 'c', p: 'c').canReserve, isFalse);
    policy(40, 2, 3);
    await db.sendMessage(preview(pm, 'c', p: 'c'), pm);
    expect(() => isolate('c'), throwsStateError);
    final quote = db.pricing.positions.values
        .singleWhere((x) => x.quote.attempt == 'attempt-pm')
        .quote;
    final late = db.usageFact(
      quote,
      call: db.dispatchPosition('pm').call!,
      version: 2,
      evidence: 'late',
      model: LiveProposalCodec.model,
      tier: 'standard',
      chargedAt: auth.trustedUtc,
      counts: null,
      terminal: true,
    );
    auth.prices.add(late.digest);
    db.postDispatchEvidence('pm', late);
    db.postDispatchEvidence('pm', late);
    twice(() {
      expect((requests.length, tcp.accepted), (3, 3));
      expect(db.pricing.held, n(60));
      expect(db.dispatchPosition('pm').postings, 3);
      expect(db.dispatchPosition('pm').isolated, isFalse);
      expect(db.dispatchPosition('b').isolated, isTrue);
      expect(db.dispatchPosition('c').seated, isTrue);
      expect(db.replayMessage('pm'), isFalse);
    });
  });
  test(
    'A2/C6 competing host, process exit after POST, two recoveries',
    () async {
      final other = Directory.systemTemp.createTempSync('r7b-process-');
      final process = await Process.start('dart', [
        '--enable-asserts',
        '--packages=.dart_tool/package_config.json',
        'test/team_runtime/ledger_message_process.dart',
        other.path,
      ]);
      final errors = process.stderr.transform(utf8.decoder).join();
      try {
        final record = jsonDecode(
          await process.stdout
              .transform(utf8.decoder)
              .transform(const LineSplitter())
              .first
              .timeout(const Duration(seconds: 15)),
        );
        expect(record['requests'], 1);
        expect(record['method'], 'POST');
        expect(record['bytes'], pm.bytes);
        final next = MessageFixture(auth.receiver)
          ..raw = record['registry'] as String;
        next.approved.addAll((record['approved'] as List).cast<String>());
        next.prices.addAll((record['prices'] as List).cast<String>());
        expect(() => OfflineLedger.open(other, next), throwsStateError);
        process.stdin.writeln('exit');
        expect(await process.exitCode, 71, reason: await errors);
        db.close();
        auth = next;
        budget = MessageBudget(auth, () => db)..serial = 100;
        for (var i = 0; i < 2; i++) {
          db = OfflineLedger.open(other, auth);
          final pos = db.dispatchPosition('crash');
          expect((pos.consumed, pos.seated, pos.held), (true, true, n(20)));
          pm = db.previewMessage(MessageTask.plan);
          expect(preview(pm, 'b', p: 'b').canReserve, isFalse);
          expect(requests, isEmpty);
          if (i == 0) db.close();
        }
        policy(40, 1, 2);
        approve('crash');
        await db.sendMessage(preview(pm, 'b', p: 'b'), pm);
        expect(requests.length, 1);
        expect(db.dispatchPosition('crash').isolated, isTrue);
        db.close();
      } finally {
        await process.stdin.close();
        other.deleteSync(recursive: true);
      }
    },
  );
  test('B4 first holds 80, admits 20 not 21', () async {
    first = preview(pm, 'pm', amount: 80);
    frames(_frames(output: null));
    await send();
    expect(preview(pm, 'b', p: 'b', amount: 21).canReserve, isFalse);
    await db.sendMessage(preview(pm, 'b', p: 'b'), pm);
    twice(() {
      expect(db.pricing.held, n(100));
      expect(requests.length, 2);
    });
  });
  test('C6 replacing the owner file after A cannot enter B', () async {
    final owner = File('${dir.path}/owner.db');
    final copy = File('${dir.path}/owner-copy.db');
    owner.copySync(copy.path);
    auth.hook = (step, after) {
      if (step == DispatchStep.consumed && after) {
        owner.renameSync('${dir.path}/retired.db');
        copy.renameSync(owner.path);
      }
    };
    await expectLater(send(), throwsA(anything));
    await tcp.connected.future.timeout(const Duration(seconds: 2));
    expect(requests, isEmpty);
    db.close();
    owner.deleteSync();
    File('${dir.path}/retired.db').renameSync(owner.path);
    twice(() {
      expect(db.dispatchPosition('pm').held, n(20));
      expect(db.dispatchPosition('pm').consumed, isTrue);
      expect(requests, isEmpty);
    });
  });
  test('C6 stale boot and foreign preview cannot even subscribe', () async {
    final old = pm;
    reopen();
    await expectLater(db.sendMessage(first, old), throwsStateError);
    await expectLater(send(), throwsStateError);
    final extra = sqlite3.open('${dir.path}/owner.db');
    extra.close();
    expect(() => OfflineLedger.open(dir, auth), throwsStateError);
    expect((tcp.accepted, auth.leases), (0, 0));
    expect(db.pricing.positions, isEmpty);
  });
  test('A7 locked source before preparation opens no connection', () async {
    auth.valid = false;
    await send();
    twice(() {
      expect((tcp.accepted, requests.length, auth.checks), (0, 0, 0));
      expect(db.dispatchPosition('pm').unsent, isTrue);
      expect(db.budgetPosition('pm').attempts, 0);
    });
  });
  test('late reply after dependency change only posts billing', () async {
    respond = (r) async {
      auth.dependencies = false;
      r.write(_frames());
    };
    await send();
    twice(() {
      expect(db.dispatchPosition('pm').terminal, isTrue);
      expect(db.pricing.held, n(2));
      expect(db.replayMessage('pm'), isFalse);
      expect(requests.length, 1);
    });
  });
  test('reused response id cannot terminate another project', () async {
    await send();
    respond = (r) async {
      r.headers.set('request-id', 'req_1');
      r.write(_frames());
    };
    await db.sendMessage(preview(pm, 'b', p: 'b'), pm);
    twice(() {
      expect(db.dispatchPosition('b').seated, isTrue);
      expect(db.messagePosition('b').delivered, isFalse);
      expect(db.dispatchPosition('b').held, n(20));
      expect(requests.length, 2);
    });
  });
  test('lost project A after confirmed consumption never repaired', () async {
    auth.hook = (step, after) {
      if (step == DispatchStep.consumed && after) throw StateError('lost');
    };
    await expectLater(send(), throwsA(anything));
    final path = '${dir.path}/project-${db.projects['a']}.db';
    db.close();
    final peer = sqlite3.open(path);
    peer.execute("DELETE FROM request_event WHERE kind='starting'");
    peer.close();
    for (var i = 0; i < 2; i++) {
      expect(() => OfflineLedger.open(dir, auth), throwsStateError);
      expect(() => OfflineLedger.rebuild(dir, auth), throwsStateError);
      expect(requests, isEmpty);
    }
  });
  for (final kind in ['targeted', 'first', 'idle', 'total']) {
    test('interrupt $kind after request; never grant second seat', () async {
      final received = Completer<void>(), finish = Completer<void>();
      respond = (r) async {
        if (kind == 'idle') {
          r.write('data: {"type":"ping"}\n\n');
          await r.flush();
        }
        received.complete();
        await finish.future;
      };
      const brief = Duration(milliseconds: 150), long = Duration(seconds: 5);
      final run = db.sendMessage(
        first,
        pm,
        limits: MessageLimits(
          first: kind == 'first' ? brief : long,
          idle: kind == 'idle' ? brief : long,
          total: kind == 'total' ? brief : long,
        ),
      );
      await received.future;
      policy(40, 2, 3);
      expect(() => isolate('pm'), throwsStateError);
      expect(preview(pm, 'b', p: 'b').canReserve, isFalse);
      expect(db.interruptMessage('wrong'), isFalse);
      if (kind == 'targeted') {
        expect(db.interruptMessage(db.dispatchKey(first)), isTrue);
      }
      await run.timeout(const Duration(seconds: 2));
      finish.complete();
      twice(() {
        expect(db.dispatchPosition('pm').seated, isTrue);
        expect(db.pricing.held, n(20));
        expect(requests.length, 1);
      });
    });
  }
  test('PM truncation ends the trial even after reopening', () async {
    frames(_frames(reason: 'max_tokens'));
    await send();
    twice(() {
      expect(db.messagePosition('pm').canRegenerate, isFalse);
      expect(
        preview(pm, 'again', p: 'b', trial: 'trial-a').canReserve,
        isFalse,
      );
      expect(preview(pm, 'again', trial: 'fresh').canReserve, isFalse);
      expect(requests.length, 1);
    });
  });
}
