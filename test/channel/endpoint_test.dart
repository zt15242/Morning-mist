import 'dart:async';
import 'dart:io';

import 'package:baocode/channel/account/channel_account.dart';
import 'package:baocode/channel/channel_gate.dart';
import 'package:baocode/channel/channel_setup.dart';
import 'package:baocode/l10n/l10n.dart';
import 'package:baocode/models/image_api.dart';
import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/models/upstream.dart';
import 'package:baocode/settings/pages/channel_endpoint_settings.dart';
import 'package:baocode/settings/user_settings.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

import 'account_fakes.dart';

void main() {
  const primary = ChannelEndpoint.primary;
  const direct = ChannelEndpoint.direct;
  final site = ChannelInfo.parse(ChannelGate.defaultEntry.json, 'zh')!.account!;

  group('Channel endpoints', () {
    late FakeSite panel;
    late ModelProviders providers;
    late MemoryChannelAccountStore store;
    late List<Uri> catalogs;
    late List<RemoteModel> models;

    setUp(() {
      panel = sub2apiSite();
      providers = ModelProviders.memory();
      store = MemoryChannelAccountStore()..credential = 'rt0';
      catalogs = [];
      models = const [RemoteModel('gpt-5')];
    });

    Future<ChannelAccount> load({ChannelAccountSite? custom}) async {
      final account = ChannelAccount(
        site: custom ?? site,
        channelName: 'Morning Mist',
        store: store,
        send: panel.send,
        listModels: (provider, _) async {
          catalogs.add(UpstreamUrls.models(provider).first);
          return models;
        },
        providers: () => providers,
      );
      addTearDown(account.dispose);
      await account.load();
      return account;
    }

    const config = 'GET /api/v1/settings/public';
    const hk = {'name': '香港节点', 'endpoint': 'https://hk.example/'};

    test(
      'public sync follows a new route and retains it across renames',
      () async {
        final account = await load();
        await account.settle();
        models = const [RemoteModel('gpt-image-1')];
        await account.use(account.keys!.single);
        panel.routes[config] = (_) => sub({
          'custom_endpoints': [direct.toJson(), hk],
        });
        final sync = account.refreshEndpoints();
        expect(account.refreshEndpoints(), same(sync));
        final nodes = await sync;
        expect(nodes.map((node) => node.name), ['', '非橙云', '香港节点']);
        expect(panel.sent.last.url.origin, primary.baseUrl);
        expect(panel.sent.last.headers.containsKey('Authorization'), isFalse);
        expect(panel.sent.last.json, isNull);
        expect(account.endpoint, primary);
        await account.selectEndpoint(nodes.last);
        expect(account.provider!.baseUrl, 'https://hk.example');
        expect(imagesBase(account.imageProvider!), 'https://hk.example/v1');
        final reopened = await load();
        expect(reopened.endpoint.name, '香港节点');
        panel.routes[config] = (_) => sub({
          'custom_endpoints': [
            {...hk, 'name': '香港 2'},
            direct.toJson(),
          ],
        });
        await reopened.refreshEndpoints();
        expect(reopened.endpoint.name, '香港 2');
        await reopened.refresh();
        await reopened.use(reopened.keys!.single);
        expect(catalogs.last.origin, 'https://hk.example');
        expect(panel.sent.last.url.origin, primary.baseUrl);
      },
    );

    test('network and schema failures keep selected node, removal resets both routes', () async {
      final account = await load();
      await account.settle();
      models = const [RemoteModel('gpt-image-1')];
      await account.use(account.keys!.single);
      panel.routes[config] = (_) => sub({
        'custom_endpoints': [hk],
      });
      final added = (await account.refreshEndpoints()).last;
      await account.selectEndpoint(added);
      panel.routes[config] = (_) => throw const SocketException('offline');
      await account.refreshEndpoints();
      expect(account.endpointSyncFailed, isTrue);
      expect(account.endpoint, added);
      expect(account.error, isNull);
      panel.routes[config] = (_) => sub({});
      await account.refreshEndpoints();
      expect(account.endpoint, added);
      panel.routes[config] = (_) => sub({'custom_endpoints': []});
      await account.refreshEndpoints();
      expect(account.endpointSyncFailed, isFalse);
      expect(account.endpoints, [primary]);
      await account.selectEndpoint(added);
      expect(account.provider!.baseUrl, primary.baseUrl);
      expect(account.imageProvider!.baseUrl, primary.baseUrl);
    });

    test(
      'only named HTTPS origins appear, without duplicate or address labels',
      () {
        final parsed = ChannelEndpoint.parse([
          null,
          hk,
          {...hk, 'endpoint': 'https://HK.EXAMPLE:443'},
          {
            ...hk,
            'name': 'hidden.example',
            'endpoint': 'https://hidden.example',
          },
          for (final raw in [
            'http://test.example',
            'https://user:pass@test.example',
            'https://test.example?secret=x',
            'https://127.0.0.1',
            'https://test.example/#x',
            'https://localhost',
            primary.baseUrl,
          ])
            {...hk, 'endpoint': raw},
        ]);
        expect(parsed.map((node) => node.baseUrl), [
          primary.baseUrl,
          'https://hk.example',
        ]);
      },
    );

    testWidgets(
      'open settings picks up additions on timer and manual refresh',
      (tester) async {
        final account = await load();
        var published = [direct.toJson()];
        panel.routes[config] = (_) => sub({'custom_endpoints': published});
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ListenableBuilder(
                listenable: account,
                builder: (_, _) => ChannelEndpointSettings(
                  endpoints: account.endpoints,
                  refreshEndpoints: account.refreshEndpoints,
                  syncFailed: account.endpointSyncFailed,
                  selected: account.endpoint,
                  onSelected: account.selectEndpoint,
                  probe: (_) async => const Duration(milliseconds: 12),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('香港节点'), findsNothing);
        published = [direct.toJson(), hk];
        await tester.pump(const Duration(seconds: 30));
        await tester.pumpAndSettle();
        expect(find.textContaining('香港节点   12 ms'), findsOneWidget);
        expect(find.textContaining('hk.example'), findsNothing);
        await tester.tap(find.textContaining('香港节点'));
        await tester.pumpAndSettle();
        expect(account.endpoint.name, '香港节点');
        published = [
          {...hk, 'name': '改名后'},
        ];
        await tester.tap(find.text('Refresh and test'));
        await tester.pumpAndSettle();
        expect(find.textContaining('改名后   12 ms'), findsOneWidget);
        expect(account.endpoint.name, '改名后');
        expect(panel.paths.where((path) => path == config), hasLength(3));
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    test(
      'both routes change together, preserving keys, models and account origin',
      () async {
        final account = await load();
        await account.settle();
        expect(account.error, isNull);
        expect(account.endpoint, primary);
        expect(catalogs.single.origin, primary.baseUrl);
        final fingerprint = account.provider!.launchFingerprint;
        final defaultModel = providers.defaultModel;
        const other = ModelProvider(
          id: 'other',
          name: 'Unrelated',
          baseUrl: 'https://other.example',
        );
        await providers.save(other);
        models = const [RemoteModel('gpt-image-1')];
        await account.use(account.keys!.single);
        await account.setDefaultImageModel('gpt-image-1');
        await providers.setKey(ChannelAccount.imageProviderId, 'image-secret');
        final chatKey = await providers.key(ChannelAccount.providerId);
        final calls = panel.sent.length;
        await account.selectEndpoint(direct);
        expect(account.error, isNull);
        expect(panel.sent, hasLength(calls));
        expect(account.endpoint, direct);
        expect(account.provider!.launchFingerprint, isNot(fingerprint));
        expect(
          UpstreamUrls.endpoint(account.provider!)!.origin,
          direct.baseUrl,
        );
        expect(imagesBase(account.imageProvider!), '${direct.baseUrl}/v1');
        expect(await providers.key(ChannelAccount.providerId), chatKey);
        expect(
          await providers.key(ChannelAccount.imageProviderId),
          'image-secret',
        );
        expect(providers.defaultModel, defaultModel);
        expect(account.defaultImageModel, 'gpt-image-1');
        expect(providers.provider('other')!.baseUrl, other.baseUrl);

        final reopened = await load();
        expect(reopened.endpoint, direct);
        await reopened.refresh();
        models = const [RemoteModel('gpt-5')];
        await reopened.use(reopened.keys!.single);
        expect(catalogs.last.origin, direct.baseUrl);
        expect(
          panel.sent.map((call) => call.url.origin),
          everyElement(site.url.origin),
        );
        await reopened.selectEndpoint(primary);
        expect(reopened.provider!.baseUrl, primary.baseUrl);
        expect(reopened.imageProvider!.baseUrl, primary.baseUrl);
      },
    );

    test(
      'selection works before a first key and with just an image key',
      () async {
        final account = await load();
        await account.selectEndpoint(direct);
        final reopened = await load();
        models = const [RemoteModel('gpt-image-1')];
        await reopened.settle();
        expect(reopened.provider, isNull);
        expect(catalogs.single.origin, direct.baseUrl);
        expect(reopened.imageProvider!.baseUrl, direct.baseUrl);
        await reopened.selectEndpoint(primary);
        expect(reopened.imageProvider!.baseUrl, primary.baseUrl);
      },
    );

    test('a fresh settings reader uses the saved route', () async {
      final directory = await Directory.systemTemp.createTemp('endpoint-');
      addTearDown(() => directory.delete(recursive: true));
      final path = '${directory.path}/settings.json';
      final settings = UserSettings(path);
      addTearDown(settings.dispose);
      providers = ModelProviders.settings(settings);
      addTearDown(providers.dispose);
      await providers.save(
        ModelProvider(
          id: ChannelAccount.providerId,
          name: 'Test',
          baseUrl: primary.baseUrl,
        ),
      );
      final account = await load();
      await account.selectEndpoint(direct);
      final reloaded = UserSettings(path);
      addTearDown(reloaded.dispose);
      await reloaded.load();
      providers = ModelProviders.settings(reloaded);
      addTearDown(providers.dispose);
      final reopened = await load();
      expect(reopened.endpoint, direct);
      expect(UpstreamUrls.endpoint(reopened.provider!)!.origin, direct.baseUrl);
    });

    test('absolute overrides cannot bypass a selected endpoint', () {
      final routed = direct.route(
        const ModelProvider(
          id: ChannelAccount.providerId,
          name: 'Test',
          modelsUrl: 'https://old.example/models',
          endpointUrl: 'https://old.example/messages',
          models: [
            ProviderModel(id: 'test', endpointUrl: 'https://old.example/test'),
          ],
        ),
      );
      expect(UpstreamUrls.models(routed).first.origin, direct.baseUrl);
      expect(routed.endpointOf(routed.models.single), isNull);
      expect(UpstreamUrls.endpoint(routed)!.origin, direct.baseUrl);
    });

    test('a different account site keeps its own API origin', () async {
      final custom = ChannelAccountSite(
        type: ChannelAccountType.sub2api,
        url: Uri.parse('https://other.example'),
        apiUrl: Uri.parse('https://api.example'),
      );
      final account = await load(custom: custom);
      expect(account.supportsEndpoints, isFalse);
      await account.selectEndpoint(direct);
      await account.settle();
      expect(catalogs.single.origin, custom.apiUrl.origin);
    });

    test('failed write restores the route and reports an error', () async {
      final original = ModelProvider(
        id: ChannelAccount.providerId,
        name: 'Test',
        baseUrl: primary.baseUrl,
      );
      providers = ModelProviders(
        read: (key) =>
            key == ModelProviders.providersKey ? [original.toJson()] : null,
        write: (_, _) async => throw StateError('cannot write'),
      );
      final account = await load();
      await account.selectEndpoint(direct);
      expect(account.error, isA<StateError>());
      expect(account.endpoint, primary);
      expect(account.provider!.baseUrl, primary.baseUrl);
    });
  });

  testWidgets('named endpoints show ms, refresh and stop after disposal', (
    tester,
  ) async {
    var probes = 0;
    ChannelEndpoint? picked;
    final waiting = Completer<Duration?>();
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('zh'),
        localizationsDelegates: const [
          AppLocalizations.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: SizedBox(
            width: 320,
            child: ChannelEndpointSettings(
              endpoints: ChannelEndpoint.fallback,
              refreshEndpoints: () async => ChannelEndpoint.fallback,
              syncFailed: false,
              selected: primary,
              onSelected: (value) => picked = value,
              probe: (uri) async {
                probes++;
                if (uri.origin == primary.baseUrl) {
                  return const Duration(milliseconds: 31);
                }
                if (probes == 2) return waiting.future;
                throw SocketException(uri.host);
              },
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.textContaining('HTTPS 建连耗时'), findsOneWidget);
    expect(find.textContaining('API 端点（默认）   31 ms'), findsOneWidget);
    expect(find.textContaining('非橙云   检测中'), findsOneWidget);
    await tester.pump(const Duration(seconds: 30));
    expect(probes, 2);
    waiting.complete(const Duration(microseconds: 250));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('非橙云   <1 ms'));
    expect(picked, direct);
    await tester.tap(find.text('刷新节点并测速'));
    await tester.pumpAndSettle();
    expect(probes, 4);
    expect(find.textContaining('无法连接'), findsOneWidget);
    for (final node in ChannelEndpoint.fallback) {
      expect(find.textContaining(Uri.parse(node.baseUrl).host), findsNothing);
    }
    await tester.pump(const Duration(seconds: 30));
    expect(probes, 6);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 30));
    expect(probes, 6);
  });
}
