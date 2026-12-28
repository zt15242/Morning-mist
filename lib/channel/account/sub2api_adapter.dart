import 'dart:async';
import 'dart:math';

import 'account_api.dart';
import 'channel_endpoint.dart';
import 'login_window.dart';

/// sub2api (github.com/Wei-Shaw/sub2api): its pages keep the session in
/// local storage, a refresh token (`refresh_token`) with a short-lived
/// access token, traded at `/api/v1/auth/refresh` for a new pair. The app
/// keeps the refresh token, read from the login window's page, and trades
/// it as the pages do; each trade gives the next.
///
/// Balances are in US dollars; keys are listed whole, each with its group
/// (whose platform says what models it is for).
class Sub2ApiAdapter extends AccountAdapter {
  Sub2ApiAdapter({
    required super.site,
    required super.send,
    required super.credential,
    super.onCredential,
    super.now,
    Random? random,
  }) : _random = random ?? Random.secure();

  final Random _random;
  String? _access;
  DateTime _accessUntil = DateTime.fromMillisecondsSinceEpoch(0);
  Future<String>? _refreshing;
  int _sessionEpoch = 0;
  final _rawKeys = <String, String>{};

  Uri _url(String path, [Map<String, String>? query]) =>
      site.url.replace(path: '/api/v1$path', queryParameters: query);

  /// Public configuration is read directly from the account site without
  /// a bearer token, even if a different model endpoint is in use.
  Future<List<ChannelEndpoint>> endpoints() async {
    final data = _data(
      await send(
        'GET',
        _url('/settings/public'),
        headers: const {'Cache-Control': 'no-cache'},
      ),
    );
    return ChannelEndpoint.parse(data is Map ? data['custom_endpoints'] : null);
  }

  /// Signs in with the site's API. Returns a temporary token when a second
  /// factor is required; otherwise keeps the refresh credential.
  Future<String?> signInWithPassword({
    required String email,
    required String password,
    String? temporaryToken,
    String? code,
  }) async {
    final data = _data(
      await send(
        'POST',
        _url(temporaryToken == null ? '/auth/login' : '/auth/login/2fa'),
        json: temporaryToken == null
            ? {'email': email, 'password': password}
            : {'temp_token': temporaryToken, 'totp_code': code},
      ),
    );
    if (data case {'requires_2fa': true, 'temp_token': final String token}
        when token.isNotEmpty) {
      return token;
    }
    if (data case {'refresh_token': final String refresh}
        when refresh.isNotEmpty) {
      _resetSession();
      if (data case {'access_token': final String token}
          when token.isNotEmpty) {
        _keepAccess(token, data);
      }
      renewed(refresh);
      return null;
    }
    throw const AccountError('The server did not return a refresh token.');
  }

  @override
  Future<String?> signedIn(LoginWindow window) async {
    final token = await window.evaluate(
      "localStorage.getItem('refresh_token')",
    );
    if (token is String && token.isNotEmpty) return token;
    final auth = await window.evaluate("localStorage.getItem('auth_token')");
    if (auth is String && auth.isNotEmpty) return auth;
    return null;
  }

  /// Account setup and background device sync share a rotating refresh token.
  /// Only one request may exchange it, including when several calls get 401.
  Future<String> _token({String? rejected}) async {
    final refresh = credential;
    if (refresh == null) throw const AccountSignedOut();
    if (_refreshing case final pending?) return pending;
    if (_access case final token?
        when token != rejected &&
            _accessUntil.isAfter(now().add(const Duration(minutes: 1)))) {
      return token;
    }
    final pending = _refresh(refresh, _sessionEpoch);
    _refreshing = pending;
    try {
      return await pending;
    } finally {
      if (identical(_refreshing, pending)) _refreshing = null;
    }
  }

  Future<String> _refresh(String refresh, int epoch) async {
    final response = await send(
      'POST',
      _url('/auth/refresh'),
      json: {'refresh_token': refresh},
    );
    if (epoch != _sessionEpoch || credential != refresh) {
      throw const AccountSignedOut();
    }
    if (response.status == 401 || response.status == 403) {
      forget();
      throw const AccountSignedOut();
    }
    final data = _data(response);
    final token = switch (data) {
      {'access_token': final String token} when token.isNotEmpty => token,
      _ => throw const AccountError('no access token'),
    };
    _keepAccess(token, data);
    if (data case {'refresh_token': final String next} when next.isNotEmpty) {
      renewed(next);
    }
    return token;
  }

  void _keepAccess(String token, Object? data) {
    _access = token;
    _accessUntil = now().add(switch (data) {
      {'expires_in': final num seconds} => Duration(seconds: seconds.toInt()),
      _ => const Duration(minutes: 5),
    });
  }

  void _resetSession() {
    _sessionEpoch++;
    _access = null;
    _refreshing = null;
    _rawKeys.clear();
  }

  @override
  void forget() {
    _resetSession();
    super.forget();
  }

  /// [response]'s `data`, if it succeeded.
  Object? _data(AccountResponse response) {
    final json = response.json;
    if (response.ok && json is Map && json['code'] == 0) return json['data'];
    final message = json is Map ? json['message'] : null;
    throw AccountError(
      message is String && message.isNotEmpty
          ? message
          : 'HTTP ${response.status}',
    );
  }

  /// [method] [path] with the access token; once again with a fresh one
  /// should it have ended meanwhile.
  Future<Object?> _call(
    String method,
    String path, {
    Map<String, String>? query,
    Map<String, String> headers = const {},
    Object? json,
  }) async {
    final epoch = _sessionEpoch;
    String? rejected;
    for (var attempt = 0; ; attempt++) {
      final token = await _token(rejected: rejected);
      if (epoch != _sessionEpoch) throw const AccountSignedOut();
      final response = await send(
        method,
        _url(path, query),
        headers: {...headers, 'Authorization': 'Bearer $token'},
        json: json,
      );
      if (epoch != _sessionEpoch) throw const AccountSignedOut();
      if (response.status == 401 && attempt == 0) {
        rejected = token;
        continue;
      }
      if (response.status == 401) {
        if (_access == token) forget();
        throw const AccountSignedOut();
      }
      return _data(response);
    }
  }

  /// Calls Sub2API's account-scoped Morning Mist mobile-control proxy.
  /// Unlike the account site's own API, the proxy returns the service's JSON
  /// directly and may require a short-lived mobile-account session.
  Future<AccountResponse> mobileAccountRequest(
    String method,
    String path, {
    String? mobileAccountToken,
    Map<String, String> headers = const {},
    Object? json,
  }) async {
    if (!path.startsWith('/') || path.startsWith('//')) {
      throw ArgumentError.value(path, 'path', 'must be an absolute API path');
    }
    final route = Uri.parse(path);
    final epoch = _sessionEpoch;
    String? rejected;
    for (var attempt = 0; ; attempt++) {
      final token = await _token(rejected: rejected);
      if (epoch != _sessionEpoch) throw const AccountSignedOut();
      final response = await send(
        method,
        site.url.replace(
          path: '/api/v1/user/mobile-account${route.path}',
          queryParameters: route.queryParameters,
        ),
        headers: {
          ...headers,
          'Authorization': 'Bearer $token',
          'X-Mobile-Account-Token': ?mobileAccountToken,
        },
        json: json,
      );
      if (epoch != _sessionEpoch) throw const AccountSignedOut();
      if (response.status == 401 && attempt == 0) {
        rejected = token;
        continue;
      }
      return response;
    }
  }

  @override
  Future<AccountProfile> profile() async {
    final me = await _call('GET', '/auth/me');
    if (me is! Map) throw const AccountError('no user');
    String? text(Object? value) =>
        value is String && value.trim().isNotEmpty ? value.trim() : null;
    final email = text(me['email']);
    final balance = me['balance'];
    return AccountProfile(
      name: email ?? text(me['username']) ?? '',
      email: email,
      balance: balance is num ? balance.toDouble() : null,
    );
  }

  @override
  Future<List<AccountKey>> keys() async {
    final data = await _call(
      'GET',
      '/keys',
      query: {'page': '1', 'page_size': '100'},
    );
    return [
      for (final item in _items(data))
        if (item case {'id': final num id, 'key': final String key})
          () {
            final idStr = '${id.toInt()}';
            _rawKeys[idStr] = key;
            return AccountKey(
              id: idStr,
              name: switch (item['name']) {
                final String name when name.trim().isNotEmpty => name.trim(),
                _ => '#$idStr',
              },
              masked: AccountKey.mask(key),
              platform: switch (item['group']) {
                {'platform': final String platform} when platform.isNotEmpty =>
                  platform,
                _ => null,
              },
            );
          }(),
    ];
  }

  static List<Object?> _items(Object? data) => switch (data) {
    {'items': final List<Object?> items} => items,
    final List<Object?> items => items,
    _ => const [],
  };

  @override
  Future<String> reveal(AccountKey key) async {
    try {
      final data = await _call('GET', '/keys/${key.id}');
      if (data case {'key': final String whole} when whole.isNotEmpty) {
        return whole;
      }
    } on Object {
      // Fallback to cache if available
    }
    if (_rawKeys[key.id] case final cached?
        when cached.isNotEmpty &&
            !cached.contains('…') &&
            !cached.contains('***')) {
      return cached;
    }
    throw const AccountError('no key');
  }

  @override
  Future<List<AccountGroup>> groups() async {
    String? text(Object? value) =>
        value is String && value.trim().isNotEmpty ? value.trim() : null;
    return [
      for (final group in _items(await _call('GET', '/groups/available')))
        if (group case {'id': final num id})
          AccountGroup(
            id: '${id.toInt()}',
            name: text(group['name']) ?? '#${id.toInt()}',
            description: text(group['description']),
            rate: switch (group['rate_multiplier']) {
              final num rate => rate.toDouble(),
              _ => null,
            },
            platform: text(group['platform']),
          ),
    ];
  }

  Future<AccountRechargeOptions> rechargeOptions() async {
    final data = await _call('GET', '/payment/checkout-info');
    if (data is! Map) throw const AccountError('no recharge options');
    double? limit(Object? value) => switch (value) {
      final num amount when amount > 0 => amount.toDouble(),
      _ => null,
    };
    final methods = data['methods'];
    final available = <AccountRechargeMethod>[];
    if (methods is Map) {
      for (final entry in methods.entries) {
        final id = entry.key;
        final method = entry.value;
        if (id is! String || method is! Map || method['available'] == false) {
          continue;
        }
        available.add(
          AccountRechargeMethod(
            id: id,
            name: switch (method['display_name']) {
              final String name when name.trim().isNotEmpty => name.trim(),
              _ => id,
            },
            minAmount: limit(method['single_min']),
            maxAmount: limit(method['single_max']),
          ),
        );
      }
    }
    return AccountRechargeOptions(
      methods: available,
      minAmount: limit(data['global_min']),
      maxAmount: limit(data['global_max']),
    );
  }

  Future<AccountRechargeOrder> createRechargeOrder({
    required double amount,
    required String paymentType,
  }) async {
    final data = await _call(
      'POST',
      '/payment/orders',
      json: {
        'amount': amount,
        'payment_type': paymentType,
        'order_type': 'balance',
        'payment_source': 'hosted_redirect',
        'is_mobile': false,
        'return_url': '${site.url}/payment/result',
      },
    );
    if (data is! Map || data['order_id'] == null) {
      throw const AccountError('the recharge order was not created');
    }
    String? text(Object? value) =>
        value is String && value.trim().isNotEmpty ? value.trim() : null;
    final resumeToken = text(data['resume_token']);
    final orderId = '${data['order_id']}';
    final outTradeNo = text(data['out_trade_no']);
    final clientSecret = text(data['client_secret']);
    final intentId = text(data['intent_id']);
    final responseType = text(data['payment_type']);
    final paymentUrl = switch (text(data['pay_url'])) {
      final url? => url,
      _
          when clientSecret != null &&
              intentId != null &&
              responseType == 'airwallex' =>
        site.url
            .replace(
              path: '/payment/airwallex',
              queryParameters: {
                'order_id': orderId,
                'out_trade_no': ?outTradeNo,
                'resume_token': ?resumeToken,
              },
            )
            .toString(),
      _ when clientSecret != null =>
        site.url
            .replace(
              path: '/payment/stripe',
              queryParameters: {
                'order_id': orderId,
                'resume_token': ?resumeToken,
              },
            )
            .toString(),
      _ => null,
    };
    return AccountRechargeOrder(
      id: orderId,
      amount: (data['pay_amount'] as num?)?.toDouble() ?? amount,
      qrCode: text(data['qr_code']),
      payUrl: paymentUrl,
      resumeToken: resumeToken,
      outTradeNo: outTradeNo,
    );
  }

  Future<bool> rechargeCompleted(String outTradeNo) async {
    final data = await _call(
      'POST',
      '/payment/orders/verify',
      json: {'out_trade_no': outTradeNo},
    );
    if (data is! Map) return false;
    return switch (data['status']) {
      'COMPLETED' => true,
      _ => false,
    };
  }

  @override
  Future<AccountKey> create(String name, {AccountGroup? group}) async {
    // A key without a group reaches no models: without one picked, the
    // first group the user may use, Anthropic's first (BaoCode speaks it
    // best).
    if (group == null) {
      final groups = await this.groups();
      group =
          groups.where((g) => g.platform == 'anthropic').firstOrNull ??
          groups.firstOrNull;
    }
    await _call(
      'POST',
      '/keys',
      // Its pages send one with each write; the site wants it.
      headers: {'Idempotency-Key': _idempotencyKey()},
      json: {'name': name, 'group_id': ?int.tryParse(group?.id ?? '')},
    );
    final made = await keys();
    // Listed newest first.
    return made.firstWhere(
      (key) => key.name == name,
      orElse: () => made.isEmpty
          ? throw const AccountError('the key was not made')
          : made.first,
    );
  }

  String _idempotencyKey() => [
    for (var i = 0; i < 16; i++)
      _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ].join();

  @override
  Future<void> signOut() async {
    final refresh = credential;
    if (refresh != null) {
      try {
        await send(
          'POST',
          _url('/auth/logout'),
          headers: {
            if (_access case final access?) 'Authorization': 'Bearer $access',
          },
          json: {'refresh_token': refresh},
        );
      } on Object {
        // Forgotten here all the same; it ends on the site in time.
      }
    }
    forget();
  }
}
