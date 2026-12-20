import 'dart:async';
import 'dart:convert';

import 'package:baocode/mail/mail_gateway.dart';
import 'package:baocode/mail/mail_graph.dart';
import 'package:baocode/mail/mail_imap.dart';
import 'package:baocode/mail/mail_mime.dart';
import 'package:baocode/mail/mail_models.dart';
import 'package:baocode/mail/mail_vault.dart';
import 'package:baocode/models/codex/codex_oauth.dart' show CodexPkce;
import 'package:baocode/models/secret_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _address = 'person@example.test';
const _clientId = '20000000-0000-4000-8000-000000000000';
const _account = MailAccount(
  id: 'test',
  provider: MailProvider.qq,
  email: _address,
);
const _graphAccount = MailAccount(
  id: 'ms',
  provider: MailProvider.microsoft,
  email: _address,
  clientId: _clientId,
);
const _delta =
    'https://graph.microsoft.com/v1.0/me/mailFolders/inbox/messages/delta';
const _resume = '$_delta?%24skiptoken=abc%2B123';
const _done = '$_delta?%24deltatoken=end';
DateTime _now() => DateTime.utc(2026, 12, 18);
Matcher _reason(MailFailure failure) => throwsA(
  isA<MailException>().having((error) => error.reason, 'reason', failure),
);

class _BrokenStore extends MemorySecretStore {
  @override
  Future<String?> read(String id) => throw StateError('private storage error');
}

// A scripted byte stream, not a local TCP server. Split both the protocol and
// the UTF-8 literal over arbitrary packet boundaries.
class _ImapServer {
  int validity = 71;
  Set<int> uids = {1};
  Set<int> flagged = {};
  bool reject = false;
  bool silent = false;
  String listing = '* LIST () "/" INBOX\r\n';
  final extraBody = <int, String>{};
  final hosts = <String>[];
  final commands = <String>[];
  int closed = 0;
  final payload =
      'From: "Alice" <alerts@example.test>\r\n'
      'Subject: =?GB2312?B?xOO6ww==?=\r\n'
      'Authentication-Results: example.test; dmarc=pass\r\n'
      'Date: Fri, 01 Jan 1999 00:00:00 +0000\r\n'
      'Content-Type: text/plain; charset=UTF-8\r\n\r\n'
      '收件正文\r\nA4 OK not a response\r\n* BYE';

  Future<ImapWire> dial(String host, int port) async {
    hosts.add('$host:$port');
    final input = StreamController<List<int>>();
    void reply(String response) {
      final data = utf8.encode(response);
      for (var i = 0; i < data.length; i += 7) {
        input.add(data.sublist(i, (i + 7).clamp(0, data.length)));
      }
    }

    if (!silent) reply('* OK ready\r\n');
    return (
      input: input.stream,
      close: () {
        closed++;
        unawaited(input.close());
      },
      send: (bytes) {
        final line = ascii.decode(bytes).trimRight();
        final tag = line.split(' ').first;
        final command = line.substring(tag.length + 1);
        commands.add(command);
        if (command.startsWith('LOGIN ')) {
          if (reject) {
            reply('$tag NO private error\r\n');
            return;
          }
        } else if (command == 'LIST "" "*"') {
          reply(listing);
        } else if (command == 'EXAMINE INBOX' ||
            command.startsWith('EXAMINE "')) {
          reply(
            '* ${uids.length} EXISTS\r\n* OK [UIDVALIDITY $validity] valid\r\n',
          );
        } else if (command.startsWith('UID SEARCH ')) {
          final ids = command.contains(' FLAGGED ') ? flagged : uids;
          reply('* SEARCH ${ids.join(' ')}\r\n');
        } else if (command.startsWith('UID FETCH ')) {
          final ids = command.split(' ')[2].split(',').map(int.parse);
          for (final uid in ids) {
            final flags = flagged.contains(uid) ? r'\Flagged' : '';
            final date = uid == 100 ? '17-Nov-2026' : '17-Dec-2026';
            final message = payload + (extraBody[uid] ?? '');
            reply(
              '* 7 FETCH (FLAGS ($flags) INTERNALDATE "$date 09:01:02 +0800" '
              'BODY[]<0> {${utf8.encode(message).length}}\r\n$message UID $uid)\r\n',
            );
          }
        } else {
          throw StateError('not a read command');
        }
        reply('$tag OK done\r\n');
      },
    );
  }
}

http.Response _json(Object data, [int status = 200]) =>
    http.Response.bytes(utf8.encode(jsonEncode(data)), status);
http.Response _tokens([String refresh = 'new-refresh']) => _json({
  'access_token': 'temporary-access',
  'expires_in': 3600,
  'refresh_token': refresh,
});

void main() {
  test('Graph pages localized folders and syncs child messages with a scoped cursor', () async {
    final calls = <Uri>[];
    final graph = GraphInbox(
      now: _now,
      client: MockClient((request) async {
        if (request.method == 'POST') return _tokens();
        final uri = request.url;
        calls.add(uri);
        const root = '/v1.0/me/mailFolders';
        if (uri.path == root) {
          if (uri.queryParameters.containsKey('page')) {
            return _json({
              'value': [
                {
                  'id': 'folder-sentitems',
                  'displayName': '已发送',
                  'childFolderCount': 0,
                },
              ],
            });
          }
          return _json({
            'value': [
              {
                'id': 'folder-inbox',
                'displayName': '收件箱',
                'childFolderCount': 1,
              },
              {'id': 'empty', 'displayName': '空分组', 'childFolderCount': 0},
            ],
            '@odata.nextLink':
                'https://graph.microsoft.com/v1.0/me/mailFolders?page=2',
          });
        }
        if (uri.pathSegments.length == 4) {
          return _json({'id': 'folder-${uri.pathSegments.last}'});
        }
        if (uri.path == '$root/folder-inbox/childFolders') {
          return _json({
            'value': [
              {'id': 'child', 'displayName': '项目告警', 'childFolderCount': 0},
            ],
          });
        }
        if (uri.path == '$root/child/messages/delta') {
          return _json({
            'value': [
              {'id': 'saved'},
            ],
            '@odata.deltaLink': 'https://graph.microsoft.com/v1.0/me/mailFolders/child/messages/delta?token=a',
          });
        }
        expect(uri.path, '$root/child/messages/saved');
        return _json({
          'id': 'saved',
          'subject': 'hello',
          'receivedDateTime': '2026-12-17T12:30:00Z',
        });
      }),
    );
    addTearDown(graph.dispose);
    Future<void> save(String _) async {}
    final folders = await graph.listFolders(_graphAccount, 'synthetic', save);
    expect(folders.where((f) => f.inbox).single.id, 'inbox');
    expect(folders.singleWhere((f) => f.id == 'child').name, '收件箱 / 项目告警');
    expect(folders.singleWhere((f) => f.id == 'empty').incoming, isTrue);
    expect(folders.singleWhere((f) => f.name == '已发送').incoming, isFalse);
    final page = await graph.sync(
      _graphAccount,
      'synthetic',
      save,
      folderId: 'child',
    );
    expect(page.messages.single.subject, 'hello');
    await graph.sync(
      _graphAccount.copyWith(cursor: page.cursor),
      'synthetic',
      save,
      folderId: 'child',
    );
    expect(calls[calls.length - 2].queryParameters['token'], 'a');
  });

  test(
    'mail vault fails closed before login, never exposes backend errors',
    () async {
      final server = _ImapServer();
      final gateway = DesktopMailGateway(
        vault: MailVault(store: _BrokenStore()),
        imap: ImapInbox(dial: server.dial),
      );
      addTearDown(gateway.dispose);
      await expectLater(
        gateway.connect(
          provider: MailProvider.qq,
          email: _address,
          credential: 'fake-code',
          clientId: '',
        ),
        _reason(MailFailure.storage),
      );
      expect(server.hosts, isEmpty);
    },
  );

  test('desktop gateway validates, connects to fixed TLS hosts and removes credentials', () async {
    final server = _ImapServer();
    final vault = MailVault(store: MemorySecretStore());
    final gateway = DesktopMailGateway(
      vault: vault,
      imap: ImapInbox(dial: server.dial, now: _now),
    );
    addTearDown(gateway.dispose);
    Future<MailAccount> connect(MailProvider provider, String code) =>
        gateway.connect(
          provider: provider,
          email: ' Person@Example.test ',
          credential: code,
          clientId: 'ignored',
        );
    await expectLater(
      connect(MailProvider.qq, 'test\r\nA3 STORE'),
      _reason(MailFailure.configuration),
    );
    expect(server.hosts, isEmpty);
    final qq = await connect(MailProvider.qq, 'fake-code');
    final enterprise = await connect(MailProvider.tencent, 'test-code');
    expect(server.hosts, ['imap.qq.com:993', 'imap.exmail.qq.com:993']);
    expect(qq.email, _address);
    expect(qq.id, isNot(enterprise.id));
    expect((await connect(MailProvider.qq, 'replacement')).id, qq.id);
    await gateway.disconnect(qq);
    await expectLater(gateway.sync(qq), _reason(MailFailure.credentials));
    expect((await gateway.sync(enterprise)).messages.single.id, '71-1');
    server.reject = true;
    await expectLater(
      connect(MailProvider.qq, 'invalid'),
      _reason(MailFailure.credentials),
    );
    await expectLater(gateway.sync(qq), _reason(MailFailure.credentials));
    expect(server.closed, server.hosts.length);
  });

  test(
    'IMAP LIST keeps selectable paths and classifies system subtrees',
    () async {
      const child = '&XeVPXA-.&W6JiNw- &- R&D-';
      final server = _ImapServer()
        ..listing =
            '* LIST () "/" InBoX\r\n'
            '* LIST (\\Noselect) "." "&XeVPXA-"\r\n'
            '* LIST (\\HasNoChildren) "." {${child.length}}\r\n$child\r\n'
            '* LIST (\\Unmarked) NIL "Empty.Box"\r\n'
            '* LIST () "/" "Copies/2026"\r\n'
            '* LIST (\\NoSelect \\sEnT) "/" Copies\r\n'
            '* LIST (\\Junk) "/" Filtered\r\n'
            '* LIST () "/" "&XfJT0ZAB-/2025"\r\n'
            '* LIST () "/" "&g0l6P3ux-"\r\n'
            '* LIST () "/" "&V4NXPnux-"\r\n'
            '* LIST () "/" "&XfJSIJZk-"\r\n'
            '* LIST () "." "Deleted Items.2025"\r\n'
            '* LIST () "/" "Sentimental"\r\n';
      final imap = ImapInbox(dial: server.dial);
      addTearDown(imap.dispose);
      final folders = await imap.listFolders(_account, 'fake');
      expect(folders.singleWhere((f) => f.inbox).id, 'inbox');
      expect(folders.singleWhere((f) => f.id == child).name, '工作 / 客户 & R&D-');
      expect(
        folders.where((f) => f.incoming).map((f) => f.id),
        unorderedEquals(['inbox', child, 'Empty.Box', 'Sentimental']),
      );
      expect(folders.singleWhere((f) => f.id == 'Empty.Box').name, 'Empty.Box');
      expect(
        folders.where((f) => !f.incoming).map((f) => f.name),
        unorderedEquals([
          'Copies / 2026',
          'Filtered',
          '已发送 / 2025',
          '草稿箱',
          '垃圾箱',
          '已删除',
          'Deleted Items / 2025',
        ]),
      );
      expect(server.commands.skip(1), ['LIST "" "*"']);
      expect(server.closed, 1);
    },
  );

  test(
    'IMAP EXAMINE round-trips escaped paths and keeps UIDs folder-local',
    () async {
      const quoted = r'"&XeVPXA-/A \"name\"\\B"';
      final server = _ImapServer()..listing = '* LIST () "/" $quoted\r\n';
      final imap = ImapInbox(dial: server.dial, now: _now);
      addTearDown(imap.dispose);
      final folder = (await imap.listFolders(_account, 'fake')).single;
      expect(folder.id, r'&XeVPXA-/A "name"\B');
      expect(folder.name, r'工作 / A "name"\B');
      final inbox = await imap.sync(_account, 'fake');
      server.extraBody[1] = '\r\nfolder copy';
      final copy = await imap.sync(_account, 'fake', folderId: folder.id);
      expect(inbox.messages.single.id, '71-1');
      expect(copy.messages.single.id, inbox.messages.single.id);
      expect(copy.messages.single.body, contains('folder copy'));
      server.uids.clear();
      final delta = await imap.sync(
        _account.copyWith(cursor: copy.cursor),
        'fake',
        folderId: folder.id,
      );
      expect(delta.removedIds, ['71-1']);
      expect(delta.messages, isEmpty);
      expect(delta.reset, isFalse);
      server.uids.add(1);
      final unchanged = await imap.sync(
        _account.copyWith(cursor: inbox.cursor),
        'fake',
      );
      expect(unchanged.messages, isEmpty);
      expect(unchanged.removedIds, isEmpty);
      expect(server.commands.where((c) => c.startsWith('EXAMINE')), [
        'EXAMINE INBOX',
        'EXAMINE $quoted',
        'EXAMINE $quoted',
        'EXAMINE INBOX',
      ]);
      expect(
        server.commands.where((c) => c.startsWith('UID FETCH')),
        everyElement(contains('BODY.PEEK[]')),
      );
      await expectLater(
        imap.sync(_account, 'fake', folderId: 'Bad\r\nA3 STORE'),
        _reason(MailFailure.configuration),
      );
      expect(server.commands, isNot(anyElement(contains('STORE'))));
      expect(server.closed, server.hosts.length);
    },
  );

  test(
    'IMAP resumes baseline, tracks deletions/flags and resets UIDVALIDITY',
    () async {
      final server = _ImapServer()
        ..uids = {for (var i = 1; i <= 18; i++) i, 100};
      Future<MailPage> sync(MailAccount account) =>
          ImapInbox(dial: server.dial, now: _now).sync(account, 'fake');
      final first = await sync(_account);
      expect(first.more, isTrue);
      expect(first.messages, hasLength(15));
      expect(first.progress, (processed: 16, remaining: 3));
      expect(
        first.messages.first.received,
        DateTime.utc(2026, 12, 17, 1, 1, 2),
      );
      expect(
        first.messages.first.body,
        contains('收件正文\nA4 OK not a response\n* BYE'),
      );
      expect(first.messages.first.subject, '你好');
      expect(first.messages.first.sender, 'alerts@example.test');
      expect(first.messages.first.verified, isFalse);
      expect(first.cursor, isNot(contains('fake')));
      final second = await sync(_account.copyWith(cursor: first.cursor));
      expect(second.more, isFalse);
      expect(second.messages.map((m) => m.id), ['71-3', '71-2', '71-1']);
      final unchanged = await sync(_account.copyWith(cursor: second.cursor));
      expect(unchanged.messages, isEmpty);
      expect(
        server.commands.where((s) => s.startsWith('UID FETCH')),
        hasLength(2),
      );
      server.uids.remove(3);
      server.flagged.add(1);
      final delta = await sync(_account.copyWith(cursor: unchanged.cursor));
      expect(delta.removedIds, ['71-3']);
      expect(delta.messages.single.starred, isTrue);
      server
        ..validity = 72
        ..uids = {1};
      final reset = await sync(_account.copyWith(cursor: delta.cursor));
      expect(reset.reset, isTrue);
      expect(reset.messages.single.id, '72-1');
      expect(
        (await sync(_account.copyWith(cursor: 'bad cursor'))).reset,
        isTrue,
      );
      expect(
        server.commands.where((s) => s.startsWith('UID FETCH')),
        everyElement(contains('BODY.PEEK[]<0.')),
      );
      expect(server.commands, isNot(anyElement(contains('SELECT INBOX'))));
      expect(server.commands, isNot(anyElement(contains('STORE'))));
      expect(server.closed, server.hosts.length);
    },
  );

  test(
    'IMAP drains oversized literals and resumes after the saved page',
    () async {
      final server = _ImapServer()..uids = {for (var i = 1; i <= 19; i++) i};
      // A server ignoring the partial FETCH can send protocol-looking lines
      // beyond the requested preview. None of them belong to the next reply.
      server.extraBody[2] = '${' ' * (256 * 1024)}\r\n* BYE\r\nA6 OK done\r\n';
      final inbox = ImapInbox(dial: server.dial, now: _now);
      addTearDown(inbox.dispose);
      final first = await inbox.sync(_account, 'fake');
      expect(first.more, isTrue);
      final next = await inbox.sync(
        _account.copyWith(cursor: first.cursor),
        'fake',
      );
      expect(next.more, isFalse);
      expect(next.messages.map((m) => m.id), ['71-3', '71-2', '71-1']);
      expect(next.messages[1].body, first.messages.first.body);
      expect(next.messages.last.subject, '你好');
      final resumed = await inbox.sync(
        _account.copyWith(cursor: next.cursor),
        'fake',
      );
      expect(resumed.messages, isEmpty);
      expect(
        server.commands.where((c) => c.startsWith('UID FETCH')),
        hasLength(2),
      );
    },
  );

  test('IMAP timeout destroys silent connection', () async {
    final server = _ImapServer()..silent = true;
    final inbox = ImapInbox(
      dial: server.dial,
      timeout: const Duration(milliseconds: 5),
    );
    await expectLater(
      inbox.connect(_account, 'stub'),
      _reason(MailFailure.network),
    );
    expect(server.closed, 1);
  });

  test('MIME decodes alternatives and names, discards active HTML and forged trust', () {
    MailMessage decode(String body) => decodeInboxMessage(
      utf8.encode(
        'From: Trusted <fake@example.test>\r\n'
        'DKIM-Signature: v=1; d=example.test\r\n'
        'Authentication-Results: mx; spf=pass\r\n'
        'Subject: =?utf-8?Q?A_B?=\r\n =?utf-8?B?IQ==?=\r\n'
        'Content-Type: multipart/mixed; boundary="b+"\r\n\r\n'
        '--b+\r\n$body\r\n--b+\r\nContent-Type: application/octet-stream\r\n'
        "Content-Disposition: attachment; filename*=UTF-8''..%2F%E5%90%88%E5%90%8C.pdf\r\n\r\n"
        'binary\r\n--b+--\r\n',
      ),
      id: 'x',
      accountId: 'a',
      received: _now(),
      unread: true,
      starred: false,
    );
    const markup =
        'Content-Type: text/html; charset=utf-8\r\n\r\n'
        '<script>bad()</script><style>bad</style><div hidden>bad</div><img src="https://example.test/pixel"><b>A&amp;B</b>';
    final html = decode(markup);
    expect(html.subject, 'A B!');
    expect(html.body, 'A&B');
    expect(html.verified, isFalse);
    expect(html.attachments, ['合同.pdf']);
    final plain = decode(
      'Content-Type: multipart/alternative; boundary=q\r\n\r\n'
      '--q\r\n$markup\r\n--q\r\nContent-Type: text/plain; charset=UTF-8\r\n'
      'Content-Transfer-Encoding: quoted-printable\r\n\r\nhello=20=\r\nworld\r\n--q--',
    );
    expect(plain.body, 'hello world');
  });

  test('Microsoft PKCE binds selected account, rotates token before resuming Graph delta', () async {
    final stored = <String>[];
    final requests = <http.Request>[];
    late String challenge;
    final client = MockClient((request) async {
      requests.add(request);
      if (request.url.host == 'login.microsoftonline.com') {
        final fields = request.bodyFields;
        if (fields['grant_type'] == 'authorization_code') {
          expect(CodexPkce.challengeOf(fields['code_verifier']!), challenge);
          expect(fields['code'], 'synthetic-code');
          expect(fields['client_secret'], isNull);
          return _tokens('first-refresh');
        }
        expect(fields['refresh_token'], 'first-refresh');
        return _tokens();
      }
      expect(request.method, 'GET');
      expect(request.url.host, 'graph.microsoft.com');
      expect(request.headers['Authorization'], 'Bearer temporary-access');
      if (request.url.path == '/v1.0/me') return _json({'mail': _address});
      expect(request.headers['Prefer'], contains('ImmutableId'));
      if (request.url.toString() == _resume) {
        expect(stored.last, 'new-refresh');
        return _json({
          'value': [
            {
              'id': 'gone',
              '@removed': {'reason': 'deleted'},
            },
          ],
          '@odata.deltaLink': _done,
        });
      }
      if (request.url.path.endsWith('/messages/item')) {
        return _json({
          'id': 'item',
          'receivedDateTime': '2026-12-16T03:04:05Z',
          'from': {
            'emailAddress': {'name': 'Trusted', 'address': _address},
          },
          'body': {
            'contentType': 'html',
            'content': '<script>bad()</script>read',
          },
          'flag': {'flagStatus': 'flagged'},
          'attachments': [
            {'name': 'file.txt'},
          ],
        });
      }
      return _json({
        'value': [
          {'id': 'item'},
          {'id': 'old', 'receivedDateTime': '1999-01-01T00:00:00Z'},
        ],
        '@odata.nextLink': _resume,
      });
    });
    final graph = GraphInbox(
      client: client,
      now: _now,
      browser: (uri) async {
        expect(uri.host, 'login.microsoftonline.com');
        expect(uri.queryParameters['code_challenge_method'], 'S256');
        challenge = uri.queryParameters['code_challenge']!;
        expect(uri.queryParameters['scope'], contains('Mail.Read'));
        expect(uri.queryParameters['scope'], isNot(contains('Write')));
        expect(uri.queryParameters['state'], isNotEmpty);
        expect(uri.queryParameters['code_verifier'], isNull);
        expect(uri.toString(), isNot(contains('person')));
        return (
          code: 'synthetic-code',
          redirect: Uri.parse('http://localhost:32123/'),
        );
      },
    );
    addTearDown(graph.dispose);
    Future<void> save(String refresh) async {
      stored.add(refresh);
    }

    await graph.connect(_graphAccount, save);
    expect(stored, ['first-refresh']);
    final first = await graph.sync(_graphAccount, stored.single, save);
    expect(first.more, isTrue);
    expect(first.messages.single.body, 'read');
    expect(first.messages.single.starred, isTrue);
    expect(first.messages.single.verified, isFalse);
    expect(first.messages.single.attachments, ['file.txt']);
    expect(first.cursor, isNot(contains('temporary-access')));
    expect(requests.any((r) => r.url.path.endsWith('/messages/old')), isFalse);
    graph.forget(_graphAccount.id);
    final next = await graph.sync(
      _graphAccount.copyWith(cursor: first.cursor),
      stored.single,
      save,
    );
    expect(next.more, isFalse);
    expect(next.removedIds, ['gone']);
    expect(next.reset, isFalse);
    expect(stored, ['first-refresh', 'new-refresh']);
  });

  test(
    'Microsoft refuses wrong mailbox without saving a refresh token',
    () async {
      final graph = GraphInbox(
        browser: (_) async =>
            (code: 'fake', redirect: Uri.parse('http://localhost:12345/')),
        client: MockClient(
          (r) async => r.method == 'POST'
              ? _tokens()
              : _json({'mail': 'wrong@example.test'}),
        ),
      );
      addTearDown(graph.dispose);
      await expectLater(
        graph.connect(
          _graphAccount,
          (_) async => fail('unexpected persistence'),
        ),
        _reason(MailFailure.credentials),
      );
    },
  );

  test(
    'Graph rebuilds expired cursor and refuses off-origin continuation links',
    () async {
      var malicious = false;
      final hosts = <String>[];
      final graph = GraphInbox(
        client: MockClient((request) async {
          hosts.add(request.url.host);
          if (request.method == 'POST') return _tokens();
          if (request.url.toString() == _done) return _json({}, 410);
          return _json({
            'value': [],
            '@odata.deltaLink': malicious
                ? 'https://example.test/v1.0/me/messages/delta?token=1'
                : _done,
          });
        }),
      );
      addTearDown(graph.dispose);
      Future<MailPage> sync([String? cursor]) => graph.sync(
        _graphAccount.copyWith(cursor: cursor),
        'fake',
        (_) async {},
      );
      final first = await sync();
      expect((await sync(first.cursor)).reset, isTrue);
      expect((await sync('corrupt')).reset, isTrue);
      malicious = true;
      await expectLater(sync(), _reason(MailFailure.invalidResponse));
      expect(hosts, isNot(contains('example.test')));
    },
  );
}
