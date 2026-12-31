import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../models/model_provider.dart';
import '../../models/model_providers.dart';
import '../../models/secret_store.dart';
import '../../models/upstream.dart';
import '../../network/plugin_proxy.dart';
import '../../settings/user_settings.dart';
import '../channel_setup.dart';
import 'account_api.dart';
import 'channel_endpoint.dart';
import 'login_window.dart';
import 'newapi_adapter.dart';
import 'sub2api_adapter.dart';

export 'channel_endpoint.dart';

/// Lists the models a key reaches, as Settings → Models does.
typedef AccountModelLister = Future<List<RemoteModel>> Function(
  ModelProvider provider,
  String? key,
);

/// Where the channel build keeps the account: the session in the
/// keychain, the rest (whose account, the key in use) where it likes.
abstract interface class ChannelAccountStore {
  Future<String?> readCredential();

  /// Null forgets it.
  Future<void> writeCredential(String? credential);

  /// What [ChannelAccount] keeps besides: null when nothing.
  Map<String, Object?>? get state;
  set state(Map<String, Object?>? state);

  ChannelEntry? get entry;
  set entry(ChannelEntry? entry);
}

/// Kept for the run only (under test).
class MemoryChannelAccountStore implements ChannelAccountStore {
  String? credential;

  @override
  Map<String, Object?>? state;

  @override
  ChannelEntry? entry;

  @override
  Future<String?> readCredential() async => credential;

  @override
  Future<void> writeCredential(String? credential) async =>
      this.credential = credential;
}

/// The session in [secrets] (the system's keychain), the rest in the app's
/// global storage.
class GlobalChannelAccountStore implements ChannelAccountStore {
  GlobalChannelAccountStore(this.storage, {this._secrets});

  final GlobalStorage storage;
  final SecretStore? _secrets;

  SecretStore get secrets => _secrets ?? SecretStore.instance;

  static const credentialId = 'channel.account.session';
  static const stateKey = 'channel.account';
  static const entryKey = 'channel.entry';

  @override
  Future<String?> readCredential() async {
    try {
      return await secrets.read(credentialId);
    } on SecretStoreException catch (error) {
      debugPrint('Channel session not read: $error');
      return null;
    }
  }

  @override
  Future<void> writeCredential(String? credential) async {
    try {
      if (credential == null) {
        await secrets.delete(credentialId);
      } else {
        await secrets.write(credentialId, credential);
      }
    } on SecretStoreException catch (error) {
      debugPrint('Channel session not kept: $error');
    }
  }

  @override
  Map<String, Object?>? get state => switch (storage.get<Object>(stateKey)) {
    final Map<String, Object?> state => state,
    _ => null,
  };

  @override
  set state(Map<String, Object?>? state) => _set(stateKey, state);

  @override
  ChannelEntry? get entry => switch (storage.get<Object>(entryKey)) {
    {'id': final String id, 'json': final Object? json} && final Map entry => (
      id: id,
      json: json,
      logo: switch (entry['logo']) {
        final String logo => _bytes(logo),
        _ => null,
      },
    ),
    _ => null,
  };

  static Uint8List? _bytes(String base64) {
    try {
      return base64Decode(base64);
    } on FormatException {
      return null;
    }
  }

  @override
  set entry(ChannelEntry? entry) => _set(
    entryKey,
    entry == null
        ? null
        : {
            'id': entry.id,
            'json': entry.json,
            if (entry.logo case final logo?) 'logo': base64Encode(logo),
          },
  );

  void _set(String key, Object? value) => unawaited(
    storage.set(key, value).catchError((Object error) {
      debugPrint('$key not kept: $error');
    }),
  );
}

/// Opens a login window of its own.
typedef LoginWindowOpener = LoginWindow Function();

/// The channel build's account: the user signed in to their channel's
/// site ([site]), with separate keys for chat and dedicated image models.
class ChannelAccount extends ChangeNotifier {
  ChannelAccount({
    required this.site,
    required this.channelName,
    required this.store,
    required this.send,
    required this.listModels,
    ModelProviders Function()? providers,
    LoginWindowOpener? openWindow,
    this.pollInterval = const Duration(seconds: 1),
  }) : _providers = providers ?? (() => ModelProviders.current),
       _openWindow = openWindow ?? ChannelLoginWindow.new;

  /// The app's, once the channel build knows its channel's site.
  static ChannelAccount? current;

  static const providerId = 'channel';
  static const imageProviderId = 'channel-image';

  /// The key made for the user when they have none.
  static const keyName = 'Morning Mist';

  final ChannelAccountSite site;

  /// The channel's, as the upstream's name.
  final String channelName;
  final ChannelAccountStore store;
  final AccountSend send;
  final AccountModelLister listModels;
  final ModelProviders Function() _providers;
  final LoginWindowOpener _openWindow;

  /// How often the login window is asked whether the user has signed in.
  final Duration pollInterval;

  late final AccountAdapter _adapter = switch (site.type) {
    ChannelAccountType.newApi => NewApiAdapter(
      site: site,
      send: send,
      credential: null,
      onCredential: _keepCredential,
    ),
    ChannelAccountType.sub2api => Sub2ApiAdapter(
      site: site,
      send: send,
      credential: null,
      onCredential: _keepCredential,
    ),
  };

  ModelProviders get providers => _providers();

  bool _loaded = false;
  AccountProfile? _profile;
  List<AccountKey>? _keys;
  AccountKey? _inUse;
  AccountKey? _imageInUse;
  bool _busy = false;
  bool _signingIn = false;
  Object? _error;

  /// Signed in: a session kept.
  bool get signedIn => _adapter.credential != null;

  /// As last read (kept between runs).
  AccountProfile? get profile => _profile;

  /// As last read this run; null till then.
  List<AccountKey>? get keys => _keys;

  /// The key the app calls the models with.
  AccountKey? get inUse => _inUse;
  AccountKey? get imageInUse => _imageInUse;

  /// Reading or changing something on the site.
  bool get busy => _busy;

  /// The login window is open.
  bool get signingIn => _signingIn;

  /// What last went wrong, till something goes right.
  Object? get error => _error;

  /// The upstream the key in use is kept as, if it is.
  ModelProvider? get provider => providers.provider(providerId);
  ModelProvider? get imageProvider => providers.provider(imageProviderId);

  bool get supportsEndpoints =>
      site.type == ChannelAccountType.sub2api &&
      site.url.origin == ChannelEndpoint.primary.baseUrl &&
      UpstreamUrls.parse(site.apiUrl.toString())?.toString() ==
          ChannelEndpoint.primary.baseUrl;

  List<ChannelEndpoint> _endpoints = ChannelEndpoint.fallback;
  List<ChannelEndpoint> get endpoints => _endpoints;
  String _preferredUrl = ChannelEndpoint.primary.baseUrl;
  bool _endpointSyncFailed = false;
  bool get endpointSyncFailed => _endpointSyncFailed;
  Future<List<ChannelEndpoint>>? _syncingEndpoints;

  // Keep the route stable across renames and reordering, including changes
  // from another window. Before the first key, use the account preference.
  ChannelEndpoint get endpoint {
    final url = (provider ?? imageProvider)?.baseUrl ?? _preferredUrl;
    final base = UpstreamUrls.parse(url)?.toString();
    return _endpoints.where((node) => node.baseUrl == base).firstOrNull ??
        ChannelEndpoint.primary;
  }

  Future<List<ChannelEndpoint>> refreshEndpoints() {
    if (!supportsEndpoints || !signedIn) return Future.value(_endpoints);
    return _syncingEndpoints ??= _fetchEndpoints().whenComplete(
      () => _syncingEndpoints = null,
    );
  }

  Future<List<ChannelEndpoint>> _fetchEndpoints() async {
    try {
      final adapter = _adapter as Sub2ApiAdapter;
      final next = await adapter.endpoints().timeout(
        const Duration(seconds: 8),
      );
      if (!signedIn) return _endpoints;
      if (listEquals(next, _endpoints) && !_endpointSyncFailed) {
        return _endpoints;
      }
      // Only an authoritative removal can move a user back to the built-in
      // origin. Never redirect a key just because a name is reused.
      if (!next.any((node) => node.baseUrl == endpoint.baseUrl)) {
        if (busy) return _endpoints;
        await selectEndpoint(ChannelEndpoint.primary);
        if (!signedIn || endpoint != ChannelEndpoint.primary) return _endpoints;
      }
      _endpoints = next;
      _endpointSyncFailed = false;
      _save();
    } on Exception {
      // A failed public lookup must not affect account auth or model keys.
      if (!signedIn || _endpointSyncFailed) return _endpoints;
      _endpointSyncFailed = true;
    }
    notifyListeners();
    return _endpoints;
  }

  Future<void> selectEndpoint(ChannelEndpoint value) async {
    if (!supportsEndpoints ||
        !signedIn ||
        busy ||
        !_endpoints.contains(value)) {
      return;
    }
    await _run(() async {
      final updates = [
        if (provider case final chat?) value.route(chat),
        if (imageProvider case final image?) value.route(image),
      ];
      if (updates.isNotEmpty) await providers.saveAll(updates);
      _preferredUrl = value.baseUrl;
      _save();
    });
  }

  /// Whether the saved key and upstream disagree about the API protocol.
  bool get needsProviderSync {
    final key = _inUse;
    if (!signedIn || key == null) return false;
    final currentProvider = provider;
    return currentProvider == null ||
        currentProvider.protocol != _adapter.protocolFor(key);
  }

  /// What was kept: the session and whose it is. Once.
  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    final state = store.state;
    // Another site's (the channel's moved): not this one's to use.
    if (state != null && state['site'] != '${site.url}') {
      store.state = null;
      await store.writeCredential(null);
      notifyListeners();
      return;
    }
    _adapter.credential = await store.readCredential();
    if (state != null) {
      _profile = AccountProfile.fromJson(state['profile']);
      _inUse = _keyFromJson(state['key']);
      _imageInUse = _keyFromJson(state['imageKey']);
      if (supportsEndpoints) {
        if (state['endpoints'] case final List cached) {
          try {
            _endpoints = ChannelEndpoint.parse(cached);
          } on FormatException {
            _endpoints = ChannelEndpoint.fallback;
          }
        }
        _preferredUrl = switch (state['endpoint']) {
          'direct' => ChannelEndpoint.direct.baseUrl,
          final String url => url,
          _ => ChannelEndpoint.primary.baseUrl,
        };
      }
    }
    if (signedIn && _inUse != null && !needsProviderSync) {
      final upstream = provider!;
      await _normalizeSavedCatalog(upstream);
      await _migrateImageKey();
    }
    notifyListeners();
  }

  void _keepCredential(String? credential) {
    unawaited(store.writeCredential(credential));
    if (credential == null) _signedOut();
  }

  /// Forgets all but the site: signed out (here, or by it).
  void _signedOut() {
    if (identical(current, this)) pluginProxy.clear();
    _profile = null;
    _keys = null;
    _inUse = null;
    _imageInUse = null;
    _preferredUrl = ChannelEndpoint.primary.baseUrl;
    _endpoints = ChannelEndpoint.fallback;
    _endpointSyncFailed = false;
    store.state = null;
    notifyListeners();
  }

  void _save() {
    store.state = {
      'site': '${site.url}',
      'profile': ?_profile?.toJson(),
      'key': ?_keyToJson(_inUse),
      'imageKey': ?_keyToJson(_imageInUse),
      if (supportsEndpoints) ...{
        'endpoint': endpoint.baseUrl,
        'endpoints': [for (final node in _endpoints.skip(1)) node.toJson()],
      },
    };
  }

  static Map<String, Object?>? _keyToJson(AccountKey? key) => key == null
      ? null
      : {
          'id': key.id,
          'name': key.name,
          'masked': key.masked,
          'platform': key.platform,
        };

  static AccountKey? _keyFromJson(Object? json) => switch (json) {
    {
      'id': final String id,
      'name': final String name,
      'masked': final String masked,
    } =>
      AccountKey(
        id: id,
        name: name,
        masked: masked,
        platform: json['platform'] as String?,
      ),
    _ => null,
  };

  /// Authenticates with the native form. A non-null result asks for 2FA.
  Future<String?> signInWithPassword({
    required String email,
    required String password,
    String? temporaryToken,
    String? code,
  }) async {
    if (_signingIn) throw const AccountError('Sign-in already in progress');
    final adapter = _adapter;
    if (adapter is! Sub2ApiAdapter) {
      throw const AccountError('Password sign-in is unavailable');
    }
    _signingIn = true;
    _error = null;
    notifyListeners();
    try {
      final pending = await adapter.signInWithPassword(
        email: email,
        password: password,
        temporaryToken: temporaryToken,
        code: code,
      );
      if (pending == null) {
        _save();
        await settle();
      }
      return pending;
    } finally {
      _signingIn = false;
      notifyListeners();
    }
  }

  /// Opens the login window on the site and waits for the user to sign in
  /// there (or close it): whether they did. Once signed in, their account
  /// is read, and a key put to use: the one in use before, else their
  /// first, else one made for them.
  Future<bool> signIn({required String title}) async {
    if (_signingIn) return false;
    _signingIn = true;
    _error = null;
    notifyListeners();
    final window = _openWindow();
    try {
      await window.open(_adapter.loginUrl, title: title);
      var closed = false;
      unawaited(window.closed.then((_) => closed = true));
      String? credential;
      while (!closed && credential == null) {
        await Future.any([Future<void>.delayed(pollInterval), window.closed]);
        if (closed) break;
        try {
          credential = await _adapter.signedIn(window);
        } on Object {
          // A page between two, say: asked again in a moment.
        }
      }
      if (credential == null) return false;
      unawaited(window.close().catchError((Object _) {}));
      _adapter.renewed(credential);
      _save();
      await settle();
      return signedIn;
    } on Object catch (error) {
      _error = error;
      unawaited(window.close().catchError((Object _) {}));
      return false;
    } finally {
      _signingIn = false;
      notifyListeners();
    }
  }

  /// The account read, and a key in use: the one before if it is still
  /// there, else the first, else one made.
  Future<void> settle() async {
    await refresh();
    if (!signedIn || (_inUse == null && _imageInUse != null)) return;
    final keys = _keys ?? const [];
    final kept = keys.where((key) => key.id == _inUse?.id).firstOrNull;
    final currentProvider = provider;
    if (kept != null &&
        currentProvider != null &&
        currentProvider.protocol == _adapter.protocolFor(kept)) {
      await _normalizeSavedCatalog(currentProvider);
      return;
    }
    final key = kept ?? keys.firstOrNull ?? await create(keyName);
    if (key != null) await use(key);
  }

  /// Older channel clients disabled image models and kept unavailable
  /// models enabled when switching keys.
  Future<void> _normalizeSavedCatalog(ModelProvider currentProvider) async {
    bool enabled(ProviderModel model) =>
        !model.missing && (model.enabled || model.kind.generatesImages);
    if (!currentProvider.models.any(
      (model) => enabled(model) != model.enabled,
    )) {
      return;
    }
    await providers.save(
      currentProvider.copyWith(
        models: [
          for (final model in currentProvider.models)
            model.copyWith(enabled: enabled(model)),
        ],
      ),
    );
  }

  /// Calls Sub2API's account-scoped mobile-control API. A missing session or
  /// a non-Sub2API account is reported without changing the account session.
  Future<AccountResponse> mobileAccountRequest(
    String method,
    String path, {
    String? mobileAccountToken,
    Map<String, String> headers = const {},
    Object? json,
  }) async {
    if (_adapter case final Sub2ApiAdapter adapter) {
      if (!signedIn) throw const AccountSignedOut();
      return adapter.mobileAccountRequest(
        method,
        path,
        mobileAccountToken: mobileAccountToken,
        headers: headers,
        json: json,
      );
    }
    throw const AccountError('mobile account service requires Sub2API');
  }

  /// Reads the account and its keys again.
  Future<void> refresh() => _run(() async {
    final profile = await _adapter.profile();
    final keys = await _adapter.keys();
    _profile = profile;
    _keys = keys;
    AccountKey? fromList(AccountKey? key) =>
        keys.where((item) => item.id == key?.id).firstOrNull ?? key;
    _inUse = fromList(_inUse);
    _imageInUse = fromList(_imageInUse);
    _save();
  });

  /// The groups a key may be made in; none when they could not be read
  /// (what went wrong kept, as [error]).
  Future<List<AccountGroup>> groups() async {
    try {
      return await _adapter.groups();
    } on AccountSignedOut {
      return const [];
    } on Object catch (error) {
      _error = error;
      notifyListeners();
      return const [];
    }
  }

  bool get supportsRecharge => _adapter is Sub2ApiAdapter;

  Future<AccountRechargeOptions> rechargeOptions() async {
    final adapter = _adapter;
    if (adapter is! Sub2ApiAdapter) {
      throw const AccountError('recharge is unavailable');
    }
    _busy = true;
    _error = null;
    notifyListeners();
    try {
      return await adapter.rechargeOptions();
    } on AccountSignedOut {
      _error = null;
      rethrow;
    } on Object catch (error) {
      _error = error;
      rethrow;
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  Future<AccountRechargeOrder?> createRechargeOrder({
    required double amount,
    required String paymentType,
  }) async {
    final adapter = _adapter;
    if (adapter is! Sub2ApiAdapter) return null;
    AccountRechargeOrder? order;
    await _run(() async {
      order = await adapter.createRechargeOrder(
        amount: amount,
        paymentType: paymentType,
      );
    });
    return order;
  }

  Future<bool> rechargeCompleted(String outTradeNo) async {
    final adapter = _adapter;
    if (adapter is! Sub2ApiAdapter) return false;
    return adapter.rechargeCompleted(outTradeNo);
  }

  /// Makes a key named [name], in [group] (one the site picks, without):
  /// the one made; null when it could not be.
  Future<AccountKey?> create(String name, {AccountGroup? group}) async {
    AccountKey? made;
    await _run(() async {
      made = await _adapter.create(name, group: group);
      _keys = await _adapter.keys();
    });
    return made;
  }

  /// Calls the models with [key]: kept as the app's upstream, the models
  /// it reaches listed, new conversations' model one of them.
  Future<void> use(AccountKey key) => _run(() async {
    final providers = this.providers;
    final whole = await _adapter.reveal(key);
    final protocol = _adapter.protocolFor(key);
    final node = supportsEndpoints ? endpoint : null;
    final baseUrl = node?.baseUrl ?? site.apiUrl.toString();
    final listed = await listModels(
      ModelProvider(
        id: providerId,
        name: channelName,
        protocol: protocol,
        baseUrl: baseUrl,
      ),
      whole,
    );
    if (listed.isEmpty) {
      throw const AccountError('The key does not reach any models.');
    }
    final imageOnly = listed.every(
      (model) => (model.kind ?? guessModelKind(model.id)).generatesImages,
    );
    final id = imageOnly ? imageProviderId : providerId;
    final before = providers.provider(id);
    var upstream = (before ?? ModelProvider(id: id, name: channelName))
        .copyWith(
          name: channelName,
          protocol: protocol,
          baseUrl: baseUrl,
          enabled: true,
        );
    final models = mergeModelList(
      before?.protocol == protocol ? before!.models : const [],
      listed,
      enable: {for (final model in listed) model.id},
    );
    upstream = upstream.copyWith(
      models: [
        for (final model in models)
          if (model.missing) model.copyWith(enabled: false) else model,
      ],
    );
    if (node != null) upstream = node.route(upstream);
    if (imageOnly) {
      await _saveImageKey(key, whole, upstream);
      _save();
      return;
    }
    final main = _defaultOf(upstream, providers.defaultModel);
    if (main != null) {
      upstream = upstream.copyWith(
        roles: upstream.roles.copyWith('main', main),
      );
    }
    await providers.setKey(providerId, whole);
    await providers.save(upstream);
    // The channel's models only, not Claude Code's as set up here.
    if (!providers.builtinHidden) await providers.setBuiltinHidden(true);
    if (main != null && parseModelRef(providers.defaultModel)?.model != main) {
      await providers.setDefaultModel(modelRef(providerId, main));
    }
    _inUse = key;
    _save();
  });

  Future<void> _saveImageKey(
    AccountKey key,
    String secret,
    ModelProvider upstream,
  ) async {
    await providers.setKey(imageProviderId, secret);
    await providers.save(upstream);
    _imageInUse = key;
  }

  /// Moves the image-only key stored in the old, shared slot.
  Future<void> _migrateImageKey() async {
    final key = _inUse;
    final chat = provider;
    if (key == null ||
        chat == null ||
        chat.enabledModels.isNotEmpty ||
        chat.imageModels.isEmpty) {
      return;
    }
    final secret = await providers.key(providerId);
    if (secret == null || secret.isEmpty) return;
    if (_imageInUse == null || imageProvider == null) {
      await _saveImageKey(
        key,
        secret,
        ModelProvider(
          id: imageProviderId,
          name: chat.name,
          protocol: chat.protocol,
          baseUrl: chat.baseUrl,
          models: chat.imageModels,
        ),
      );
      if (parseModelRef(providers.imageModel) case (
        provider: providerId,
        :final model,
      )) {
        await providers.setImageModel(modelRef(imageProviderId, model));
      }
    }
    await providers.save(chat.copyWith(enabled: false, models: const []));
    _inUse = null;
    _save();
  }

  /// New conversations' model of [upstream]'s: the one before if it still
  /// has it, else a Sonnet, else a Claude, else its first.
  static String? _defaultOf(ModelProvider upstream, String? before) {
    final models = upstream.enabledModels;
    if (models.isEmpty) return null;
    final kept = parseModelRef(before);
    if (kept != null &&
        kept.provider == providerId &&
        models.any((model) => model.id == kept.model)) {
      return kept.model;
    }
    bool named(ProviderModel model, String word) =>
        model.id.toLowerCase().contains(word);
    return (models.where((m) => named(m, 'sonnet')).firstOrNull ??
            models.where((m) => named(m, 'claude')).firstOrNull ??
            models.first)
        .id;
  }

  /// The models the key in use reaches.
  List<ProviderModel> get models => provider?.enabledModels ?? const [];

  /// New conversations' model, of [models].
  String? get defaultModel => switch (parseModelRef(providers.defaultModel)) {
    (provider: providerId, :final model) => model,
    _ => null,
  };

  Future<void> setDefaultModel(String model) async {
    await providers.setDefaultModel(modelRef(providerId, model));
    if (provider case final upstream?) {
      await providers.save(
        upstream.copyWith(roles: upstream.roles.copyWith('main', model)),
      );
    }
    notifyListeners();
  }

  ModelProvider? get _imageUpstream => imageProvider ?? provider;

  List<ProviderModel> get imageModels =>
      _imageUpstream?.imageModels ?? const [];

  String? get defaultImageModel =>
      switch (parseModelRef(providers.imageModel)) {
        (:final provider, :final model) when provider == _imageUpstream?.id =>
          model,
        _ => null,
      };

  Future<void> setDefaultImageModel(String? model) async {
    final upstream = _imageUpstream;
    if (upstream == null ||
        (model != null && !imageModels.any((entry) => entry.id == model)))
      return;
    await providers.setImageModel(
      model == null ? null : modelRef(upstream.id, model),
    );
    notifyListeners();
  }

  /// Signs out, on the site too: the key in use no longer called.
  Future<void> signOut() async {
    _busy = true;
    notifyListeners();
    try {
      await _adapter.signOut();
      await providers.remove(providerId);
      await providers.remove(imageProviderId);
    } finally {
      _busy = false;
      _signedOut();
    }
  }

  Future<void> _run(Future<void> Function() work) async {
    _busy = true;
    notifyListeners();
    try {
      await work();
      _error = null;
    } on AccountSignedOut {
      // Forgotten by [AccountAdapter.forget] already.
      _error = null;
    } on Object catch (error) {
      _error = error;
    } finally {
      _busy = false;
      notifyListeners();
    }
  }
}
