import 'dart:async';
import 'dart:io';

import 'package:baocode/kernel/plugins/plugin_process_io.dart'
    show verifyPluginProxy;
import 'package:baocode/network/network_proxy_io.dart';
import 'package:baocode/network/plugin_proxy.dart';
import 'package:baocode/network/proxy_settings.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  setUpAll(() => HttpOverrides.global = null);
  late PluginProxyController controller;
  final owner = Object();
  final other = Object();
  final proof = 'a' * 64;
  setUp(() {
    controller = PluginProxyController()..consent = (_, _, _, _) async => true;
    addTearDown(controller.dispose);
  });

  Future<Map<String, Object?>> call(
    String action, {
    Object? caller,
    bool allowed = true,
    String? lease,
    int port = 8080,
    String? token,
    DateTime? expiry,
    bool real = false,
  }) => controller.request(
    caller: caller ?? owner,
    pluginId: 'test',
    params: {
      'action': action,
      'nodeId': 'node-a',
      'port': port,
      'leaseId': lease,
      'expiresAt': (expiry ?? DateTime.now().add(const Duration(minutes: 2)))
          .toUtc()
          .toIso8601String(),
      'proof': token ?? proof,
    },
    allowed: () => allowed,
    verify: real ? verifyPluginProxy : (_, _) async {},
  );

  test(
    'local listener proof, HTTP routing, loopback bypass and restoration',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((r) {
        if (r.uri.path == '/.well-known/morning-mist-proxy') {
          r.response.statusCode = 204;
          r.response.headers.set('X-Morning-Mist-Proof', proof);
        } else {
          r.response.write('routed');
        }
        unawaited(r.response.close());
      });
      final proxy = NetworkProxy(
        system: () async =>
            ProxyRoute.manual(const ProxyServer('localhost', 7890)),
      )..followPlugin(controller);
      await expectLater(
        call('activate', port: server.port, token: 'b' * 64, real: true),
        throwsStateError,
      );
      expect(controller.route, isNull);
      final result = await call('activate', port: server.port, real: true);
      expect((await proxy.resolve()).https?.port, server.port);
      expect(proxy.findProxy(Uri.parse('http://localhost/')), 'DIRECT');
      expect(
        (await proxy.environment())['HTTP_PROXY'],
        contains('127.0.0.1:${server.port}'),
      );
      final client = HttpClient()..findProxy = proxy.findProxy;
      addTearDown(() => client.close(force: true));
      final request = await client.getUrl(
        Uri.parse('http://test.invalid/ping'),
      );
      expect(
        await (await request.close()).expand((b) => b).toList(),
        'routed'.codeUnits,
      );
      await call('deactivate', lease: result['leaseId'] as String);
      expect((await proxy.resolve()).https?.port, 7890);
    },
  );

  test(
    'manifest, approval, unconfigured authorization and parameter checks',
    () async {
      await expectLater(call('activate', allowed: false), throwsStateError);
      await expectLater(
        call('authorize'),
        throwsA(
          predicate(
            (e) => e.toString().contains('NETWORK_AUTH_NOT_CONFIGURED'),
          ),
        ),
      );
      await expectLater(call('activate', port: 0), throwsFormatException);
      await expectLater(
        call('activate', expiry: DateTime.now()),
        throwsFormatException,
      );
      controller.consent = (_, _, _, _) async => false;
      await expectLater(call('activate'), throwsStateError);
      expect(controller.route, isNull);
    },
  );

  test(
    'other peers cannot inspect nodes, take over or revoke a lease',
    () async {
      final id = (await call('activate'))['leaseId'] as String;
      expect(await call('state', caller: other), {
        'active': true,
        'ownedByCaller': false,
      });
      await expectLater(call('activate', caller: other), throwsStateError);
      await expectLater(
        call('deactivate', caller: other, lease: id),
        throwsStateError,
      );
      final next = (await call('activate'))['leaseId'] as String;
      await expectLater(call('deactivate', lease: id), throwsStateError);
      await call('deactivate', lease: next);
      await call('deactivate', lease: next);
      expect(controller.route, isNull);
    },
  );

  test('a late approval after sign-out cannot enable routing', () async {
    final consent = Completer<bool>();
    controller.consent = (_, _, _, _) => consent.future;
    final pending = call('activate');
    controller.clear();
    consent.complete(true);
    await expectLater(pending, throwsStateError);
    expect(controller.route, isNull);
  });

  test('expired leases are released', () async {
    await call(
      'activate',
      expiry: DateTime.now().add(const Duration(milliseconds: 100)),
    );
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(controller.route, isNull);
  });
}
