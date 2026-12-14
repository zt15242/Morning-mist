import 'dart:io';

import 'package:baocode/network/https_latency.dart';
import 'package:baocode/network/proxy_settings.dart';
import 'package:flutter_test/flutter_test.dart';

const _direct = ProxyRoute.direct();
const _fixtures = 'test/network/fixtures';

void main() {
  // Use real loopback sockets instead of Flutter's stub HTTP client.
  setUpAll(() => HttpOverrides.global = null);

  test('median rejects isolated successes and ignores a slow outlier', () {
    const fast = Duration(milliseconds: 70);
    const middle = Duration(milliseconds: 180);
    const slow = Duration(milliseconds: 1500);
    expect(medianLatency([slow, middle, fast]), middle);
    expect(medianLatency([fast, middle]), const Duration(milliseconds: 125));
    expect(medianLatency([fast]), isNull);
    expect(medianLatency([]), isNull);
  });

  test(
    'waits for three verified TLS handshakes and sends no HTTP bytes',
    () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      final context = SecurityContext()
        ..useCertificateChain('$_fixtures/server.pem')
        ..usePrivateKey('$_fixtures/server.key');
      final trusted = SecurityContext()
        ..setTrustedCertificates('$_fixtures/ca.pem');
      final totals = <Future<int>>[];
      const delay = Duration(milliseconds: 80);
      server.listen((socket) {
        totals.add(() async {
          await Future<void>.delayed(delay);
          final tls = await SecureSocket.secureServer(socket, context);
          try {
            return await tls.fold<int>(0, (n, data) => n + data.length);
          } finally {
            tls.destroy();
          }
        }());
      });
      final latency = await httpsLatency(
        Uri.parse('https://127.0.0.1:${server.port}'),
        route: _direct,
        context: trusted,
      );
      expect(latency, greaterThanOrEqualTo(delay));
      expect(await Future.wait(totals).timeout(const Duration(seconds: 2)), [
        0,
        0,
        0,
      ]);
    },
  );

  test('an untrusted TLS certificate is not a successful connection', () async {
    final server = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      SecurityContext()
        ..useCertificateChain('$_fixtures/server.pem')
        ..usePrivateKey('$_fixtures/server.key'),
    );
    addTearDown(() => server.close(force: true));
    server.listen((_) => fail('unexpected request'));
    final latency = await httpsLatency(
      Uri.parse('https://127.0.0.1:${server.port}'),
      route: _direct,
      context: SecurityContext(),
    );
    expect(latency, isNull);
  });

  test('a TCP listener that never speaks TLS times out', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final sockets = <Socket>[];
    addTearDown(() async {
      for (final socket in sockets) {
        socket.destroy();
      }
      await server.close();
    });
    server.listen(sockets.add);
    final url = Uri.parse('https://127.0.0.1:${server.port}');
    expect(
      await httpsLatency(
        url,
        route: _direct,
        context: SecurityContext(),
        timeout: const Duration(milliseconds: 100),
      ).timeout(const Duration(seconds: 3)),
      isNull,
    );
    expect(sockets, hasLength(3));
    expect(await httpsLatency(url.replace(scheme: 'http')), isNull);
  });
}
