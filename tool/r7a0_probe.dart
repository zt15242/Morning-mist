// R7a-0 offline evidence only. Run from the workspace root with:
// dart --packages=.dart_tool/package_config.json tool/r7a0_probe.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart';

void check(bool condition, String label) {
  if (!condition) throw StateError(label);
}

// Synthetic micro-units. Rates are per million tokens. Round each component
// up independently, then apply the minimum. Only for the small vectors below.
int charge(int input, int output, int cached, int tier) {
  int part(int n, int rate) => (n * rate * tier + 999999) ~/ 1000000;
  final amount =
      2 + part(input, 1500000) + part(output, 3250000) + part(cached, 250000);
  return amount < 5 ? 5 : amount;
}

void prices() {
  // 10 input tokens including 2 envelope tokens, 4 output tokens,
  // up to 2 extra cache tokens, two possible service tiers, failure fee 7.
  final upper = charge(10, 4, 2, 2);
  final after = charge(3, 1, 1, 1);
  check(upper == 59 && after == 12, 'hand calculation');
  check(charge(0, 0, 0, 1) == 5, 'minimum');
  var cases = 0;
  for (var i = 0; i <= 10; i++) {
    for (var o = 0; o <= 4; o++) {
      for (var c = 0; c <= 2; c++) {
        for (final t in [1, 2]) {
          final value = charge(i, o, c, t);
          check(value <= upper && 7 <= upper, 'initial bound');
          cases++;
        }
      }
    }
  }
  check(charge(3, 1, 1, 2) == 19, 'tier cannot be assumed');
  check(charge(11, 4, 2, 2) > upper, 'unbounded envelope counterexample');
  check(charge(1, 1, 1, 1) == 9, 'component rounding');
  stdout.writeln(
    'Synthetic: $cases combinations, U0=$upper, U1=$after, '
    'tier 2=19, extra input=${charge(11, 4, 2, 2)}. No provider proof.',
  );
}

Future<void> lockProbe() async {
  final dir = await Directory.systemTemp.createTemp('r7a0-');
  final file = File('${dir.path}/writer')..createSync(exclusive: true);
  final args = [
    '--packages=${File('.dart_tool/package_config.json').absolute.path}',
    Platform.script.toFilePath(),
    file.path,
  ];
  Future<Process> start() => Process.start(Platform.resolvedExecutable, args);
  final owner = await start();
  var stopped = false;
  try {
    final ready = owner.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter());
    check(
      await ready.first.timeout(const Duration(seconds: 15)) == 'locked',
      'owner',
    );
    final contender = await start();
    final result = await contender.exitCode.timeout(
      const Duration(seconds: 15),
      onTimeout: () {
        contender.kill();
        return -1;
      },
    );
    check(result == 23, 'concurrent writer acquired lock');
    check(owner.kill(ProcessSignal.sigkill), 'stop scratch owner');
    await owner.exitCode;
    stopped = true;
    final next = file.openSync(mode: FileMode.append);
    try {
      next.lockSync(FileLock.exclusive);
    } finally {
      next.closeSync();
    }
    check(file.readAsStringSync() == 'starting', 'crash marker missing');
    stdout.writeln(
      'Writer: second process denied; after owner exit lock acquired and starting retained',
    );
  } finally {
    if (!stopped) {
      owner.kill();
      await owner.exitCode;
    }
    await dir.delete(recursive: true);
  }
}

class ProxyProbe extends HttpOverrides {
  var created = 0;
  var proxyLookups = 0;

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    created++;
    return super.createHttpClient(context)
      ..findProxy = (_) {
        proxyLookups++;
        return 'PROXY 127.0.0.1:1';
      };
  }
}

Future<void> loopback() async {
  final address = InternetAddress.loopbackIPv4;
  final server = await HttpServer.bind(address, 0);
  var requests = 0;
  var connections = 0;
  var gates = 0;
  final proxy = ProxyProbe();
  final received = Completer<String>();
  server.listen((request) async {
    requests++;
    check(
      request.method == 'POST' && request.uri.path == '/v1/messages',
      'unexpected request',
    );
    final body = await utf8.decoder.bind(request).join();
    request.response.headers.contentType = ContentType('text', 'event-stream');
    request.response.write(
      'event: message_stop\ndata: {"type":"message_stop"}\n\n',
    );
    await request.response.close();
    if (!received.isCompleted) received.complete(body);
  });
  const body = {
    'model': 'fixture',
    'stream': true,
    'max_tokens': 4,
    'messages': [
      {'role': 'user', 'content': 'test'},
    ],
  };
  try {
    await HttpOverrides.runWithHttpOverrides(() async {
      final client = AnthropicClient(
        ApiConfig(
          baseUrl: 'http://127.0.0.1:${server.port}',
          apiKey: 'synthetic',
          maxRetries: 0,
        ),
        httpClient: () {
          final transport = HttpClient();
          transport.findProxy = (_) => 'DIRECT';
          transport.connectionFactory = (uri, proxyHost, proxyPort) {
            check(
              uri.host == address.address &&
                  uri.port == server.port &&
                  proxyHost == null,
              'non-local route',
            );
            connections++;
            return Socket.startConnect(address, server.port);
          };
          return transport;
        },
      );
      var generation = 1;
      Future<void> attempt({
        required bool approved,
        required bool revoke,
      }) async {
        if (!approved) return;
        final ticket = generation;
        await client
            .streamOnce(
              const ModelRequest(body),
              cancel: CancelToken(),
              commit: (send) {
                gates++;
                check(connections == gates, 'gate must follow connection');
                if (revoke) generation++;
                if (ticket == generation) send();
              },
            )
            .drain<void>();
      }

      await attempt(approved: false, revoke: false);
      check(connections == 0 && proxy.created == 0, 'unauthorized preparation');
      await attempt(approved: true, revoke: true);
      check(gates == 1 && requests == 0, 'revoked request');
      await attempt(approved: true, revoke: false);
      final actual = await received.future;
      // The client promotes model and messages, then preserves the order of
      // the remaining keys. The authorization digest must cover these bytes.
      final expected = jsonEncode({
        'model': body['model'],
        'messages': body['messages'],
        'stream': true,
        'max_tokens': body['max_tokens'],
      });
      check(actual == expected && actual != jsonEncode(body), 'wire bytes');
    }, proxy).timeout(const Duration(seconds: 10));
  } finally {
    await server.close(force: true);
  }
  check(
    requests == 1 && gates == 2 && connections == 2,
    'unexpected request count',
  );
  check(proxy.created == 2 && proxy.proxyLookups == 0, 'proxy override');
  stdout.writeln(
    'Loopback: $connections connections, $gates gates, $requests POST; '
    'override factories=${proxy.created}, proxy lookups=${proxy.proxyLookups}',
  );
}

Future<void> main(List<String> args) async {
  if (args.isNotEmpty) {
    final file = File(args.single);
    final root = Directory.systemTemp.resolveSymbolicLinksSync();
    final canonical = file.resolveSymbolicLinksSync();
    check(
      RegExp('^${RegExp.escape(root)}/r7a0-[a-zA-Z0-9_-]+/writer\$')
              .hasMatch(canonical) &&
          FileSystemEntity.typeSync(file.path, followLinks: false) ==
              FileSystemEntityType.file,
      'invalid scratch lock path',
    );
    final lock = file.openSync(mode: FileMode.append);
    try {
      lock.lockSync(FileLock.exclusive);
    } on FileSystemException {
      lock.closeSync();
      exit(23);
    }
    lock.writeStringSync('starting');
    lock.flushSync();
    stdout.writeln('locked');
    await stdin.drain<void>().timeout(const Duration(seconds: 30));
    lock.closeSync();
    return;
  }
  prices();
  await Future.wait([lockProbe(), loopback()]);
}
