import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart';
import 'package:baocode/team_runtime/fixed_input_executor.dart';
import 'package:baocode/team_runtime/project_store.dart';
import 'package:flutter_test/flutter_test.dart';

import 'crash_process.dart';

const _start =
    'data: {"type":"message_start","message":{"usage":{"input_tokens":9,"output_tokens":1,"cache_read_input_tokens":4}}}\n\n';
const _finish = '''
data: {"type":"content_block_start","content_block":{"type":"text","text":"A"}}

data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"B"}}

data: {"type":"message_delta","usage":{"output_tokens":3}}

data: {"type":"message_stop"}

''';

void main() {
  const ref = (task: 'T05', revision: 1, epoch: 1);
  CommandId cmd(String id) => (actor: 'host', id: id);
  final input = FixedInput('核对样例\n"42"', model: 'fixed', maxTokens: 64);
  late Directory root;
  late File file;
  late ProjectStore store;
  late HttpServer server;
  late ApiConfig route;
  late FixedInputExecutor executor;
  late QueuedAction ticket;
  late List<String> requests;
  late List<String> bodies;
  late Completer<void> received;
  late String mode;

  void reopen() {
    store.close();
    store = ProjectStore.open(file, 'demo');
    executor = FixedInputExecutor(store, route);
  }

  Receipt queue({int ordinal = 1, TaskRef target = ref}) => store.enqueue(
    cmd('queue-$ordinal'),
    target,
    run: 'run',
    ordinal: ordinal,
    requestDigest: executor.requestDigest(
      input,
      target,
      run: 'run',
      ordinal: ordinal,
    ),
    reservedUnits: 30,
  );

  setUp(() async {
    final overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = overrides);
    root = Directory.systemTemp.createTempSync('team-fixed-');
    file = File('${root.path}/project.db');
    store = ProjectStore.create(file, 'demo');
    requests = [];
    bodies = [];
    received = Completer<void>();
    mode = 'ok';
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      // Count every path and verb, including any implicit follow-up.
      requests.add('${request.method} ${request.uri}');
      bodies.add(await utf8.decoder.bind(request).join());
      if (!received.isCompleted) received.complete();
      final response = request.response;
      response.headers.set('request-id', 'receipt-1');
      if (requests.length == 1 && mode == 'retry') {
        response.statusCode = 529;
        response.headers.set('retry-after', '0');
        response.headers.set('x-should-retry', 'true');
      } else if (requests.length == 1 && mode == 'redirect') {
        response.statusCode = HttpStatus.seeOther;
        response.headers.set('location', '/other');
      } else if (mode == 'hold') {
        // No response headers until the client has been interrupted.
        return;
      } else {
        response.headers.contentType = ContentType('text', 'event-stream');
        response.write(_start);
        if (requests.length == 1 && mode == 'error') {
          response.write(
            'data: {"type":"error","error":{"type":"overloaded_error"}}\n\n',
          );
        } else if (requests.length != 1 || mode != 'truncated') {
          response.write(_finish);
        }
      }
      await response.close();
    });
    route = ApiConfig(
      baseUrl: 'http://127.0.0.1:${server.port}',
      userId: 'ordinary-session',
      headers: const {'x-extra': 'ordinary-header'},
      maxRetries: 4,
    );
    executor = FixedInputExecutor(store, route);
    store.createTask(
      cmd('create'),
      ref.task,
      owner: 'AI',
      inputDigest: input.inputDigest,
    );
    queue();
    ticket = store.ready().single;
  });
  tearDown(() async {
    await server.close(force: true);
    store.close();
    root.deleteSync(recursive: true);
  });

  test('concurrent copies send just the fixed body, return usage and await settlement', () async {
    final replies = await Future.wait(
      List.generate(4, (_) => executor.execute(ticket, input)),
    );
    final reply = replies.nonNulls.single;
    expect(requests, ['POST /v1/messages']);
    expect(jsonDecode(bodies.single), {
      'model': 'fixed',
      'messages': [
        {'role': 'user', 'content': input.text},
      ],
      'max_tokens': 64,
      'stream': true,
    });
    expect(reply.text, 'AB');
    expect(reply.requestId, 'receipt-1');
    expect(reply.usage, {
      'input_tokens': 9,
      'output_tokens': 3,
      'cache_read_input_tokens': 4,
    });
    expect(store.pending().single.id, reply.callId);
    expect(store.snapshot(ref.task).reservedUnits, 30);
    executor.gate.settle(reply.callId, cost: 7, resultRef: 'accepted');
    reopen();
    expect(store.snapshot(ref.task).resultRef, 'accepted');
    expect(store.snapshot(ref.task).spentUnits, 7);
    expect(await executor.execute(ticket, input), isNull);
    expect(requests, hasLength(1));
  });

  test(
    'changed input, route, model or output cap never reaches HTTP',
    () async {
      for (final changed in [
        FixedInput('${input.text}!', model: 'fixed', maxTokens: 64),
        FixedInput(input.text, model: 'different', maxTokens: 64),
        FixedInput(input.text, model: 'fixed', maxTokens: 65),
      ]) {
        await expectLater(executor.execute(ticket, changed), throwsStateError);
      }
      final other = FixedInputExecutor(
        store,
        ApiConfig(baseUrl: '${route.baseUrl}/other'),
      );
      await expectLater(other.execute(ticket, input), throwsStateError);
      expect(requests, isEmpty);
      expect(store.pending(), isEmpty);
      expect(store.ready().single, ticket);
    },
  );

  for (final action in ['takeover', 'revoke', 'interrupt']) {
    test(
      '$action during postUrl preparation prevents even the first request',
      () async {
        final connecting = Completer<void>();
        final resume = Completer<void>();
        final client = HttpClient()
          ..connectionFactory = (uri, host, port) async {
            connecting.complete();
            await resume.future;
            return Socket.startConnect(uri.host, uri.port);
          };
        final result = HttpOverrides.runZoned(
          () => executor.execute(ticket, input),
          createHttpClient: (_) => client,
        );
        await connecting.future;
        final other = ProjectStore.open(file, 'demo');
        try {
          final gate = StartGate(other, executor);
          switch (action) {
            case 'takeover':
              gate.takeOver(cmd('move'), ref, 'human');
            case 'revoke':
              gate.revoke(cmd('revoke'), ref);
            case 'interrupt':
              gate.interrupt(cmd('stop'), ticket);
          }
        } finally {
          other.close();
          resume.complete();
        }
        expect(await result, isNull);
        for (var i = 0; i < 2; i++) {
          reopen();
          expect(store.ready(), isEmpty);
          expect(store.pending(), isEmpty);
          expect(store.snapshot(ref.task).reservedUnits, 0);
          expect(await executor.execute(ticket, input), isNull);
        }
        if (action == 'revoke') {
          executor.gate.takeOver(cmd('move'), ref, 'human');
          expect(
            () => queue(ordinal: 2, target: store.snapshot(ref.task).target),
            throwsStateError,
          );
        } else if (action == 'interrupt') {
          queue(ordinal: 2);
          executor.gate.interrupt(cmd('stop'), ticket);
          expect(store.ready().single.ordinal, 2);
        }
        expect(requests, isEmpty);
      },
    );

    test(
      '$action aborts the in-flight request and fences late results',
      () async {
        mode = 'hold';
        final result = expectLater(
          executor.execute(ticket, input),
          throwsA(isA<Cancelled>()),
        );
        await received.future;
        final id = store.pending().single.id;
        switch (action) {
          case 'takeover':
            executor.gate.takeOver(cmd('move'), ref, 'human');
          case 'revoke':
            executor.gate.revoke(cmd('revoke'), ref);
          case 'interrupt':
            executor.gate.interrupt(cmd('stop'), ticket);
        }
        await result;
        for (var i = 0; i < 2; i++) {
          reopen();
          expect(store.pending().single.state, 'stopping');
          expect(store.snapshot(ref.task).reservedUnits, 30);
          expect(await executor.execute(ticket, input), isNull);
        }
        executor.gate.settle(id, cost: 8, resultRef: 'late');
        expect(store.snapshot(ref.task).resultRef, isNull);
        expect(store.snapshot(ref.task).spentUnits, 8);
        expect(requests, ['POST /v1/messages']);
      },
    );
  }

  for (final fault in ['retry', 'redirect', 'error', 'truncated']) {
    test(
      '$fault does not cause another request or release unknown cost',
      () async {
        mode = fault;
        await expectLater(
          executor.execute(ticket, input),
          throwsA(isA<ApiError>()),
        );
        final id = store.pending().single.id;
        for (var i = 0; i < 2; i++) {
          reopen();
          expect(store.pending().single.id, id);
          expect(store.snapshot(ref.task).reservedUnits, 30);
          expect(store.ready(), isEmpty);
          expect(await executor.execute(ticket, input), isNull);
        }
        expect(requests, ['POST /v1/messages']);
      },
    );
  }

  test(
    'executor process exits after receipt; two restarts never resend',
    () async {
      final result = await runCrashProbe([
        'test/team_runtime/crash_after_request.dart',
        file.path,
        '${server.port}',
        input.text,
        input.model,
        '${input.maxTokens}',
      ]);
      expect(result.exitCode, 77, reason: '${result.stdout}\n${result.stderr}');
      for (var i = 0; i < 2; i++) {
        reopen();
        expect(store.pending().single.state, 'running');
        expect(store.snapshot(ref.task).reservedUnits, 30);
        expect(store.ready(), isEmpty);
        expect(queue().dispatchKey, ticket.key);
        expect(await executor.execute(ticket, input), isNull);
      }
      expect(requests, ['POST /v1/messages']);
    },
  );
}
