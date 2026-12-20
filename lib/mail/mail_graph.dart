import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../models/codex/codex_oauth.dart' show CodexPkce, codexState;
import '../workspace/editor_launcher.dart' show openExternal;
import 'mail_mime.dart';
import 'mail_models.dart';

typedef _Json = Map<String, dynamic>;
typedef PersistGraphRefresh = Future<void> Function(String);
typedef _Response = ({int status, _Json data});
const _invalid = MailException(MailFailure.invalidResponse);
const _credentials = MailException(MailFailure.credentials);
const _network = MailException(MailFailure.network);
const _cancelled = MailException(MailFailure.cancelled);
const _scope =
    'offline_access https://graph.microsoft.com/Mail.Read https://graph.microsoft.com/User.Read';
const _folders = ['v1.0', 'me', 'mailFolders'];
const _fields =
    'id,receivedDateTime,subject,from,body,bodyPreview,isRead,flag,hasAttachments';
const _prefer =
    'IdType="ImmutableId", outlook.body-content-type="text", odata.maxpagesize=25';

/// Testable browser boundary. Open [authorize] with a loopback redirect and
/// deliver the query of the callback accepted for this state, never a token.
typedef MailBrowser = Future<({String code, Uri redirect})> Function(
  Uri authorize,
);

class GraphInbox {
  GraphInbox({http.Client? client, this._browser, DateTime Function()? now})
    : _client = client ?? http.Client(),
      _now = now ?? DateTime.now;

  final http.Client _client;
  final MailBrowser? _browser;
  final DateTime Function() _now;
  final _access = <String, ({String token, DateTime until})>{};
  final _signIns = <Completer<String?>>{};
  bool _disposed = false;

  void forget(String id) => _access.remove(id);
  void dispose() {
    _disposed = true;
    _client.close();
    _access.clear();
    for (final signIn in _signIns) {
      if (!signIn.isCompleted) signIn.complete(null);
    }
  }

  Future<({String code, Uri redirect})> _login(Uri authorize) async {
    final callback = Completer<String?>();
    final servers = <HttpServer>[];
    _signIns.add(callback);
    try {
      final ipv4 = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      servers.add(ipv4);
      final redirect = Uri(
        scheme: 'http',
        host: 'localhost',
        port: ipv4.port,
        path: '/',
      );
      try {
        servers.add(
          await HttpServer.bind(
            InternetAddress.loopbackIPv6,
            ipv4.port,
            v6Only: true,
          ),
        );
      } on SocketException {
        // IPv4-only desktops are supported too.
      }
      for (final server in servers) {
        server.listen(
          (request) async {
            final response = request.response;
            try {
              final query = request.uri.queryParametersAll;
              final state = query['state'];
              final codes = query['code'];
              final accept =
                  !callback.isCompleted &&
                  request.method == 'GET' &&
                  request.headers.value(HttpHeaders.hostHeader) ==
                      redirect.authority &&
                  request.uri.path == redirect.path &&
                  state?.length == 1 &&
                  state!.single == authorize.queryParameters['state'] &&
                  (query.containsKey('error') || codes?.length == 1);
              response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
              response.headers.set('Referrer-Policy', 'no-referrer');
              response.headers.contentType = ContentType.text;
              if (!accept) {
                response.statusCode = HttpStatus.badRequest;
              } else {
                response.write(
                  'Return to BaoCode. You can now close this tab.',
                );
                callback.complete(
                  query.containsKey('error') ? null : codes!.single,
                );
              }
              await response.close();
            } catch (_) {
              // Malformed or abandoned requests must not cancel the actual login.
            }
          },
          onError: (Object _) {
            if (!callback.isCompleted) callback.complete(null);
          },
        );
      }
      if (_disposed) throw _cancelled;
      final uri = authorize.replace(
        queryParameters: {
          ...authorize.queryParameters,
          'redirect_uri': '$redirect',
        },
      );
      if (!await openExternal('$uri').timeout(const Duration(seconds: 20))) {
        throw const MailException(MailFailure.configuration);
      }
      final code = await callback.future.timeout(
        const Duration(minutes: 4),
        onTimeout: () => null,
      );
      if (code == null || code.isEmpty) throw _cancelled;
      return (code: code, redirect: redirect);
    } finally {
      _signIns.remove(callback);
      for (final server in servers) {
        await server.close(force: true);
      }
    }
  }

  Future<void> connect(MailAccount account, PersistGraphRefresh persist) async {
    final pkce = CodexPkce.generate();
    final authorize = Uri.https(
      'login.microsoftonline.com',
      '/common/oauth2/v2.0/authorize',
      {
        'client_id': account.clientId,
        'response_type': 'code',
        'response_mode': 'query',
        'prompt': 'select_account',
        'scope': _scope,
        'state': codexState(),
        'code_challenge': pkce.challenge,
        'code_challenge_method': 'S256',
      },
    );
    final result = await (_browser ?? _login)(authorize);
    final tokens = await _token(account, {
      'grant_type': 'authorization_code',
      'code': result.code,
      'redirect_uri': '${result.redirect}',
      'code_verifier': pkce.verifier,
    });
    // User.Read is for this one profile check. A browser can have several
    // signed-in accounts; login_hint alone would not bind the right mailbox.
    final me = await _send(
      Uri.https('graph.microsoft.com', '/v1.0/me', {
        r'$select': 'mail,userPrincipalName',
      }),
      access: tokens.access,
    );
    _requireOk(me);
    if (![me.data['mail'], me.data['userPrincipalName']]
        .whereType<String>()
        .any((value) => value.trim().toLowerCase() == account.email)) {
      throw _credentials;
    }
    if (tokens.refresh == null) throw _credentials;
    await persist(tokens.refresh!);
    if (_disposed) throw _cancelled;
    _access[account.id] = (token: tokens.access, until: tokens.until);
  }

  Future<({String access, String? refresh, DateTime until})> _token(
    MailAccount account,
    Map<String, String> form,
  ) async {
    final result = await _send(
      Uri.https('login.microsoftonline.com', '/common/oauth2/v2.0/token'),
      form: {'client_id': account.clientId, 'scope': _scope, ...form},
    );
    if (result.status == 400 || result.status == 401) {
      switch (result.data['error']) {
        case 'invalid_client':
        case 'unauthorized_client':
        case 'invalid_scope':
        case 'invalid_request':
          throw const MailException(MailFailure.configuration);
        case 'temporarily_unavailable':
        case 'server_error':
          throw _network;
        default:
          throw _credentials;
      }
    }
    _requireOk(result);
    final access = result.data['access_token'];
    final refresh = result.data['refresh_token'];
    final seconds = result.data['expires_in'];
    if (access is! String ||
        access.isEmpty ||
        seconds is! int ||
        seconds < 1 ||
        (refresh != null && (refresh is! String || refresh.isEmpty))) {
      throw _invalid;
    }
    return (
      access: access,
      refresh: refresh as String?,
      until: _now().add(Duration(seconds: seconds - 60)),
    );
  }

  Future<_Response> _send(
    Uri uri, {
    String? access,
    Map<String, String>? form,
  }) async {
    if (_disposed) throw _cancelled;
    final abort = Completer<void>();
    final request = http.AbortableRequest(
      form == null ? 'GET' : 'POST',
      uri,
      abortTrigger: abort.future,
    )..followRedirects = false;
    if (form != null) request.bodyFields = form;
    if (access != null) {
      request.headers['Authorization'] = 'Bearer $access';
      request.headers['Prefer'] = _prefer;
    }
    Future<_Response> run() async {
      final response = await _client.send(request);
      final status = response.statusCode;
      if (status >= 500 || status == 429 || status == 408) throw _network;
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in response.stream) {
        if (bytes.length + chunk.length > 8 * 1024 * 1024) throw _invalid;
        bytes.add(chunk);
      }
      if (_disposed) throw _cancelled;
      if (status != 200 && status != 400 && status != 401) {
        return (status: status, data: <String, dynamic>{});
      }
      try {
        final json = jsonDecode(utf8.decode(bytes.takeBytes()));
        if (json is _Json) return (status: status, data: json);
      } on FormatException {
        if (status != 200) return (status: status, data: <String, dynamic>{});
      }
      throw _invalid;
    }

    try {
      return await run().timeout(const Duration(seconds: 30));
    } on http.ClientException {
      throw _disposed ? _cancelled : _network;
    } on TimeoutException {
      throw _network;
    } finally {
      if (!abort.isCompleted) abort.complete();
    }
  }

  static void _requireOk(_Response response) {
    if (response.status == 401 || response.status == 403) throw _credentials;
    if (response.status != 200) throw _invalid;
  }

  // Treat cached links and server-issued links alike as untrusted. Never send
  // a bearer to a redirect, another origin, or a non-delta Graph endpoint.
  static Uri? _deltaLink(Object? raw) {
    if (raw is! String || raw.isEmpty || raw.length > 65536) return null;
    final uri = Uri.tryParse(raw);
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.authority != 'graph.microsoft.com' ||
        uri.hasFragment ||
        !uri.hasQuery ||
        !uri.path.toLowerCase().startsWith('/v1.0/') ||
        !RegExp(
          r'/messages/(?:microsoft\.graph\.)?delta/?$',
          caseSensitive: false,
        ).hasMatch(uri.path)) {
      return null;
    }
    return uri;
  }

  Future<Future<_Response> Function(Uri)> _reader(
    MailAccount account,
    String refresh,
    PersistGraphRefresh persist,
  ) async {
    Future<String> renew() async {
      final tokens = await _token(account, {
        'grant_type': 'refresh_token',
        'refresh_token': refresh,
      });
      if (tokens.refresh != null && tokens.refresh != refresh) {
        await persist(tokens.refresh!);
        refresh = tokens.refresh!;
      }
      if (_disposed) throw _cancelled;
      _access[account.id] = (token: tokens.access, until: tokens.until);
      return tokens.access;
    }

    final cached = _access[account.id];
    var token = cached != null && cached.until.isAfter(_now())
        ? cached.token
        : await renew();
    Future<_Response> get(Uri uri) async {
      var reply = await _send(uri, access: token);
      if (reply.status == 401) {
        forget(account.id);
        token = await renew();
        reply = await _send(uri, access: token);
      }
      return reply;
    }

    return get;
  }

  Future<List<MailFolder>> listFolders(
    MailAccount account,
    String refresh,
    PersistGraphRefresh persist,
  ) async {
    final get = await _reader(account, refresh, persist);
    Uri endpoint(List<String> path, String fields) => Uri(
      scheme: 'https',
      host: 'graph.microsoft.com',
      pathSegments: [..._folders, ...path],
      queryParameters: {r'$select': fields},
    );
    // Folder display names are localized and can be renamed. Use Graph's
    // well-known identifiers to recognize non-incoming folders in any locale.
    final special = <String, String>{};
    for (final key in [
      'inbox',
      'sentitems',
      'drafts',
      'deleteditems',
      'junkemail',
      'outbox',
    ]) {
      final response = await get(endpoint([key], 'id'));
      if (response.status == 404 && key != 'inbox') continue;
      _requireOk(response);
      final id = response.data['id'];
      if (id is! String || id.isEmpty) throw _invalid;
      special[id] = key;
    }
    final result = <MailFolder>[MailFolder.primary];
    final visited = <String>{};
    final pending = <({String? parent, String path, bool incoming})>[
      (parent: null, path: '', incoming: true),
    ];
    while (pending.isNotEmpty) {
      final group = pending.removeLast();
      final first = endpoint([
        if (group.parent case final id?) ...[id, 'childFolders'],
      ], 'id,displayName,childFolderCount');
      Uri? page = first;
      final seen = <Uri>{};
      while (page != null) {
        if (page.origin != first.origin ||
            page.authority != first.authority ||
            page.path.toLowerCase() != first.path.toLowerCase() ||
            page.hasFragment ||
            !seen.add(page)) {
          throw _invalid;
        }
        final response = await get(page);
        _requireOk(response);
        final rows = response.data['value'];
        if (rows is! List) throw _invalid;
        for (final row in rows) {
          if (row is! _Json) throw _invalid;
          final id = row['id'];
          final name = row['displayName'];
          final children = row['childFolderCount'];
          if (id is! String ||
              id.isEmpty ||
              id == '.' ||
              id == '..' ||
              name is! String ||
              name.isEmpty ||
              children is! int ||
              children < 0 ||
              !visited.add(id)) {
            throw _invalid;
          }
          final path = '${group.path}${mailHeader(name)}';
          final inbox = special[id] == 'inbox';
          final incoming = group.incoming && !special.containsKey(id) || inbox;
          if (!inbox) {
            result.add(MailFolder(id: id, name: path, incoming: incoming));
          }
          if (children > 0) {
            pending.add((parent: id, path: '$path / ', incoming: incoming));
          }
        }
        final next = response.data['@odata.nextLink'];
        page = next == null
            ? null
            : (next is String ? Uri.tryParse(next) : null) ?? (throw _invalid);
      }
    }
    return result;
  }

  Future<MailPage> sync(
    MailAccount account,
    String refresh,
    PersistGraphRefresh persist, {
    String folderId = 'inbox',
  }) async {
    final get = await _reader(account, refresh, persist);
    final messages = [..._folders, folderId, 'messages'];

    // A filtered messages/delta baseline stops at 5,000 messages. Walk the
    // uncapped metadata delta, fetching bodies only inside the requested range.
    final initial = Uri(
      scheme: 'https',
      host: 'graph.microsoft.com',
      pathSegments: [...messages, 'delta'],
      queryParameters: {r'$select': 'id,receivedDateTime,isRead,flag'},
    );
    Uri? resume;
    if (account.cursor != null) {
      try {
        final state = jsonDecode(account.cursor!);
        if (state is _Json &&
            state['account'] == account.id &&
            (state['folder'] ?? 'inbox') == folderId &&
            state['days'] == account.days) {
          resume = _deltaLink(state['graph']);
        }
      } on FormatException {
        /* rebuild below */
      }
    }
    var reset = account.cursor != null && resume == null;
    var response = await get(resume ?? initial);
    final error = response.data['error'];
    final errorCode = error is _Json ? '${error['code']}'.toLowerCase() : '';
    if (resume != null &&
        (response.status == 410 ||
            response.status == 404 ||
            (response.status == 400 &&
                (errorCode.contains('syncstate') ||
                    errorCode.contains('deltatoken') ||
                    errorCode.contains('skiptoken') ||
                    errorCode.contains('resync'))))) {
      reset = true;
      resume = null;
      response = await get(initial);
    }
    _requireOk(response);
    final data = response.data;
    final rows = data['value'];
    final more = data['@odata.nextLink'] != null;
    final next = _deltaLink(
      data['@odata.nextLink'] ?? data['@odata.deltaLink'],
    );
    if (rows is! List || next == null || (more && next == resume)) {
      throw _invalid;
    }
    final cutoff = _now().toUtc().subtract(Duration(days: account.days));
    final updated = <String, MailMessage>{};
    final removed = <String>{};
    for (final row in rows) {
      if (row is! _Json || row['id'] is! String) throw _invalid;
      final id = row['id'] as String;
      if (id.isEmpty || id == '.' || id == '..') throw _invalid;
      updated.remove(id);
      removed.remove(id);
      if (row.containsKey('@removed')) {
        removed.add(id);
        continue;
      }
      final when = DateTime.tryParse('${row['receivedDateTime']}');
      if (when != null && when.isBefore(cutoff)) continue;
      final detail = await get(
        Uri(
          scheme: 'https',
          host: 'graph.microsoft.com',
          pathSegments: [...messages, id],
          queryParameters: {
            r'$select': _fields,
            r'$expand': r'attachments($select=name)',
          },
        ),
      );
      if (detail.status == 404) {
        // Moved/deleted between reading the change and fetching the item.
        removed.add(id);
        continue;
      }
      _requireOk(detail);
      final item = detail.data;
      final date = DateTime.tryParse('${item['receivedDateTime']}');
      if (date == null || item['id'] != id) throw _invalid;
      if (date.isBefore(cutoff)) continue;
      final address = item['from']?['emailAddress'];
      final body = item['body'];
      final names = item['attachments'];
      updated[id] = MailMessage(
        id: id,
        accountId: account.id,
        received: date.toUtc(),
        sender: mailHeader(address?['address'] ?? ''),
        name: mailHeader(address?['name'] ?? ''),
        subject: mailHeader(item['subject'] ?? ''),
        body: mailText(
          body?['content'] ?? item['bodyPreview'] ?? '',
          isHtml: '${body?['contentType']}'.toLowerCase() == 'html',
        ),
        unread: item['isRead'] != true,
        starred: item['flag']?['flagStatus'] == 'flagged',
        attachments: names is List
            ? [
                for (final file in names.take(100))
                  if (file is _Json && file['name'] is String)
                    mailFilename(file['name']),
              ]
            : const [],
        // Graph's from/emailAddress is not evidence of sender authentication.
        verified: false,
      );
    }
    return MailPage(
      messages: updated.values.toList(),
      removedIds: removed.toList(),
      more: more,
      reset: reset,
      cursor: jsonEncode({
        'account': account.id,
        'days': account.days,
        'folder': folderId,
        'graph': '$next',
      }),
    );
  }
}
