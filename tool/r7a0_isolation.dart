// R7a-0, round 2. Local fixtures only. Run from the workspace root:
// dart --packages=.dart_tool/package_config.json tool/r7a0_isolation.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart';

void verify(bool value, String caseName) {
  if (!value) throw StateError(caseName);
}

// Deliberately no real Keychain bridge. A process restart discards all leases.
typedef Lease = ({Object host, int epoch, int until, String value});

class Fixture {
  final _host = Object();
  var epoch = 0;
  var now = 0;
  var value = 'synthetic-a';
  var frozen = false;
  Lease? _current;

  Lease issue() {
    if (frozen) throw StateError('frozen');
    return _current = (
      host: _host,
      epoch: ++epoch,
      until: now + 10,
      value: value,
    );
  }

  void invalidate() {
    frozen = true;
    ++epoch;
    _current = null;
  }

  Future<void> replace(String next, Future<void> writeReady) async {
    invalidate();
    final version = epoch;
    await writeReady;
    if (version != epoch) return;
    value = next;
    frozen = false;
  }

  bool commit(Lease ticket, String observed, void Function() send) {
    if (frozen ||
        ticket != _current ||
        ticket.host != _host ||
        ticket.epoch != epoch ||
        now >= ticket.until ||
        ticket.value != observed) {
      return false;
    }
    _current = null;
    send();
    return true;
  }
}

Future<void> epochs() async {
  final f = Fixture();
  var sends = 0;
  bool trySend(Lease t) => f.commit(t, f.value, () => sends++);
  final before = f.issue();
  final pause = Completer<void>();
  final pending = f.replace('synthetic-b', pause.future);
  verify(!trySend(before) && f.frozen, 'freeze before async write');
  pause.complete();
  await pending;
  await f.replace('synthetic-a', Future.value());
  verify(!trySend(before), 'managed ABA');
  final stale = f.issue();
  final old = Completer<void>();
  final first = f.replace('stale', old.future);
  await f.replace('latest', Future.value());
  old.complete();
  await first;
  verify(f.value == 'latest' && !trySend(stale), 'late completion');
  final expiry = f.issue();
  f.now = expiry.until;
  verify(!trySend(expiry), 'expiry equality');
  final restart = f.issue();
  final other = Fixture()..value = f.value;
  other.issue();
  verify(!other.commit(restart, other.value, () => sends++), 'restart');
  final lock = f.issue();
  f.invalidate();
  verify(!trySend(lock) && sends == 0, 'lifecycle invalidation');
  final external = other.issue();
  other.value = 'outside';
  verify(
    !other.commit(external, other.value, () => sends++),
    'external change',
  );
  final unobserved = other.issue();
  final saved = other.value;
  other.value = 'outside-2';
  other.value = saved;
  verify(
    other.commit(unobserved, other.value, () => sends++),
    'external ABA counterexample',
  );
  verify(
    !other.commit(unobserved, other.value, () => sends++) && sends == 1,
    'one shot',
  );
  stdout.writeln(
    'Epoch fixture: managed changes fenced; external ABA still indistinguishable; replay denied',
  );
}

// Test-only sentinel, installed only in this standalone probe process.
class Sentinel extends HttpOverrides {
  int calls = 0;
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    ++calls;
    throw StateError('sentinel');
  }
}

class LocalFactory extends HttpOverrides {
  int connections = 0;
  final int port;
  LocalFactory(this.port);

  HttpClient open() {
    final client = super.createHttpClient(null);
    client.findProxy = (_) => 'DIRECT';
    client.connectionFactory = (uri, proxy, proxyPort) {
      verify(
        uri.scheme == 'http' &&
            uri.host == '127.0.0.1' &&
            uri.port == port &&
            proxy == null &&
            proxyPort == null,
        'loopback only',
      );
      ++connections;
      return Socket.startConnect(InternetAddress.loopbackIPv4, port);
    };
    return client;
  }
}

Future<void> transport() async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final uri = Uri.parse('http://127.0.0.1:${server.port}/v1/messages');
  final local = LocalFactory(server.port);
  final global = Sentinel();
  final zone = Sentinel();
  final wires = <String>[];
  const body = {
    'model': 'fixture',
    'messages': [
      {'role': 'user', 'content': 'local'},
    ],
    'max_tokens': 4,
    'stream': true,
  };
  server.listen((request) async {
    final text = await utf8.decoder.bind(request).join();
    wires.add('${request.method} ${request.uri.path} $text');
    request.response.headers.contentType = ContentType('text', 'event-stream');
    request.response.write(
      'event: message_stop\ndata: {"type":"message_stop"}\n\n',
    );
    await request.response.close();
  });
  void control(Sentinel target) {
    try {
      HttpClient().close(force: true);
    } on StateError catch (e) {
      if (e.message == 'sentinel' && target.calls == 1) return;
      rethrow;
    }
    throw StateError('sentinel not active');
  }

  HttpOverrides.global = global;
  try {
    control(global);
    await HttpOverrides.runWithHttpOverrides(() async {
      control(zone);
      final client = AnthropicClient(
        ApiConfig(baseUrl: uri.origin, apiKey: 'synthetic', maxRetries: 0),
        httpClient: local.open,
      );
      final f = Fixture();
      for (final invalidate in [true, false]) {
        final lease = f.issue();
        await client
            .streamOnce(
              const ModelRequest(body),
              cancel: CancelToken(),
              commit: (send) {
                if (invalidate) f.invalidate();
                verify(
                  f.commit(lease, f.value, send) != invalidate,
                  'commit result',
                );
              },
            )
            .drain<void>();
        if (invalidate) {
          verify(wires.isEmpty, 'revoked before handoff');
          await f.replace('synthetic-a', Future.value());
        }
      }
      // Prototype the async gap missing in streamOnce; no product code changed.
      for (final action in ['rotate', 'expire', 'invalidate', 'ok']) {
        final fixture = Fixture();
        final lease = fixture.issue();
        final io = local.open();
        try {
          final post = await io.postUrl(uri);
          post.done.ignore();
          post.followRedirects = false;
          final observed = await Future<String>(() => fixture.value);
          if (action == 'rotate') {
            await fixture.replace('synthetic-b', Future.value());
            await fixture.replace('synthetic-a', Future.value());
          }
          if (action == 'expire') fixture.now = lease.until;
          if (action == 'invalidate') fixture.invalidate();
          Future<HttpClientResponse>? response;
          final sent = fixture.commit(lease, observed, () {
            post.add(utf8.encode(jsonEncode(body)));
            response = post.close();
          });
          if (!sent) post.abort();
          verify(sent == (action == 'ok'), 'after recheck: $action');
          if (sent) await (await response!).drain<void>();
        } finally {
          io.close(force: true);
        }
      }
    }, zone).timeout(const Duration(seconds: 15));
  } finally {
    HttpOverrides.global = null;
    await server.close(force: true);
  }
  verify(global.calls == 1 && zone.calls == 1, 'factory interception');
  verify(
    local.connections == 6 &&
        wires.length == 2 &&
        wires.every((w) => w == 'POST /v1/messages ${jsonEncode(body)}'),
    'wire counts or bytes',
  );
  stdout.writeln(
    'Loopback: global and zone controls active, isolated factory intercepted 0; 6 connections, 4 denied, 2 exact POSTs',
  );
}

// Synthetic fees only. No defaults for missing contract dimensions.
void billing() {
  final max = BigInt.from(9223372036854775807);
  BigInt? bound({
    int? input,
    int? output,
    int? cache,
    int? tier,
    int? failed,
    bool? extrasExcluded,
    bool? current,
  }) {
    if (input == null ||
        output == null ||
        cache == null ||
        tier == null ||
        failed == null ||
        extrasExcluded != true ||
        current != true ||
        input < 0 ||
        output < 0 ||
        cache < 0 ||
        failed < 0 ||
        ![1, 2].contains(tier)) {
      return null;
    }
    BigInt part(int n, int quarters) =>
        (BigInt.from(n) * BigInt.from(quarters * tier) + BigInt.from(3)) ~/
        BigInt.from(4);
    final total =
        BigInt.two + part(input, 6) + part(output, 13) + part(cache, 1);
    final result = [
      total,
      BigInt.from(5),
      BigInt.from(failed),
    ].reduce((a, b) => a > b ? a : b);
    return result > max ? null : result;
  }

  BigInt? sample(String omit) => bound(
    input: omit == 'input' ? null : 10,
    output: omit == 'output' ? null : 4,
    cache: omit == 'cache' ? null : 2,
    tier: omit == 'tier' ? null : 2,
    failed: omit == 'failure' ? null : 7,
    extrasExcluded: omit != 'extras',
    current: omit != 'expiry',
  );
  verify(
    bound() == null && sample('full') == BigInt.from(59),
    'unverified vs synthetic',
  );
  for (final missing in [
    'input',
    'output',
    'cache',
    'tier',
    'failure',
    'extras',
    'expiry',
  ]) {
    verify(sample(missing) == null, 'missing $missing');
  }
  BigInt? actual(int? c, int? t) => bound(
    input: 3,
    output: 1,
    cache: c,
    tier: t,
    failed: 7,
    extrasExcluded: true,
    current: true,
  );
  verify(
    actual(1, 1) == BigInt.from(12) &&
        actual(1, 2) == BigInt.from(19) &&
        actual(0, 1) == BigInt.from(11),
    'tier and zero',
  );
  verify(
    actual(null, 1) == null &&
        actual(1, null) == null &&
        actual(-1, 1) == null &&
        actual(1, 3) == null,
    'missing or invalid',
  );
  verify(
    bound(
          input: max.toInt(),
          output: 4,
          cache: 2,
          tier: 2,
          failed: 7,
          extrasExcluded: true,
          current: true,
        ) ==
        null,
    'SQLite overflow',
  );
  stdout.writeln(
    'Synthetic billing: 7 omissions blocked, overflow blocked, U0=59, tier U1=12/19, explicit zero=11; real contract unavailable',
  );
}

Future<void> main() async {
  billing();
  await epochs();
  await transport();
}
