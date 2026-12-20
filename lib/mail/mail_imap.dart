import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'mail_mime.dart';
import 'mail_models.dart';

const _invalid = MailException(MailFailure.invalidResponse);
const _network = MailException(MailFailure.network);
const _cancelled = MailException(MailFailure.cancelled);
const _maxBytes = 256 * 1024;
const _pageSize = 16;
const _months = [
  'Jan',
  'Feb',
  'Mar',
  'Apr',
  'May',
  'Jun',
  'Jul',
  'Aug',
  'Sep',
  'Oct',
  'Nov',
  'Dec',
];

typedef ImapWire = ({
  Stream<List<int>> input,
  void Function(List<int>) send,
  void Function() close,
});
typedef _Reply = ({String line, List<int>? bytes});

class ImapInbox {
  ImapInbox({
    Future<ImapWire> Function(String, int)? dial,
    DateTime Function()? now,
    this._timeout = const Duration(seconds: 30),
  }) : _dial = dial ?? _tls,
       _now = now ?? DateTime.now;

  final Future<ImapWire> Function(String, int) _dial;
  final DateTime Function() _now;
  final Duration _timeout;
  final _connections = <_Session>{};
  bool _disposed = false;

  static Future<ImapWire> _tls(String host, int port) async {
    final socket = await SecureSocket.connect(
      host,
      port,
      timeout: const Duration(seconds: 20),
    );
    // Read errors are propagated by the response stream. A peer reset can
    // also complete the independent output sink's done future with an error.
    socket.done.ignore();
    return (input: socket, send: socket.add, close: socket.destroy);
  }

  void dispose() {
    _disposed = true;
    for (final session in _connections) {
      session.close();
    }
  }

  Future<T> _withSession<T>(
    MailAccount account,
    String password,
    Future<T> Function(_Session) run,
  ) async {
    final host = switch (account.provider) {
      MailProvider.qq => 'imap.qq.com',
      MailProvider.tencent => 'imap.exmail.qq.com',
      _ => throw const MailException(MailFailure.configuration),
    };
    if (_disposed) throw _cancelled;
    final login = 'LOGIN ${_quote(account.email)} ${_quote(password)}';
    final connecting = _dial(host, 993);
    final wire = await connecting.timeout(
      _timeout,
      onTimeout: () {
        connecting.then((wire) => wire.close()).ignore();
        throw _network;
      },
    );
    final session = _Session(wire, _timeout);
    _connections.add(session);
    try {
      if (_disposed) throw _cancelled;
      final greeting = await session.line().timeout(_timeout);
      if (!greeting.toUpperCase().startsWith('* OK')) throw _network;
      await session.command(login, login: true);
      return await run(session);
    } on TimeoutException {
      throw _network;
    } on IOException {
      throw _disposed ? _cancelled : _network;
    } finally {
      session.close();
      _connections.remove(session);
    }
  }

  Future<int> _examine(_Session session, String folderId) async {
    final mailbox = folderId == 'inbox' ? 'INBOX' : _quote(folderId);
    for (final row in await session.command('EXAMINE $mailbox')) {
      final match = RegExp(
        r'\[UIDVALIDITY (\d+)\]',
        caseSensitive: false,
      ).firstMatch(row.line);
      if (match != null) return _uid(match[1]!);
    }
    throw _invalid;
  }

  Future<void> connect(MailAccount account, String password) =>
      _withSession(account, password, (session) async {
        await _examine(session, 'inbox');
      });

  Future<List<MailFolder>> listFolders(MailAccount account, String password) =>
      _withSession(account, password, (session) async {
        return _folders(await session.command('LIST "" "*"'));
      });

  Future<MailPage> sync(
    MailAccount account,
    String password, {
    String folderId = 'inbox',
  }) => _withSession(account, password, (session) async {
    final validity = await _examine(session, folderId);
    final cutoff = _now().toUtc().subtract(Duration(days: account.days));
    // SEARCH SINCE compares calendar days without the time or zone. Include
    // a margin, and decide the exact cutoff using INTERNALDATE, not Date:.
    final day = cutoff.subtract(const Duration(days: 1));
    final since = '${day.day}-${_months[day.month - 1]}-${day.year}';
    final previous = _restore(account, validity);
    final known = previous ?? <int, int>{};
    final removed = <String>{};
    final messages = <MailMessage>[];
    String id(int uid) => '$validity-$uid';

    // Compare lightweight UID sets, never sequence numbers. This also finds
    // EXPUNGE, moves and flag changes on servers without QRESYNC/CONDSTORE.
    final current = await session.search('UNDELETED SINCE $since');
    for (final uid in known.keys.toList()) {
      if (!current.contains(uid)) {
        if (known.remove(uid) != -1) removed.add(id(uid));
      }
    }
    final unread = known.isEmpty
        ? const <int>{}
        : await session.search('UNDELETED UNSEEN SINCE $since');
    final starred = known.isEmpty
        ? const <int>{}
        : await session.search('UNDELETED FLAGGED SINCE $since');
    final pending = current.where((uid) {
      final old = known[uid];
      if (old == null) return true;
      return old >= 0 &&
          old != _flags(unread.contains(uid), starred.contains(uid));
    }).toList()..sort((a, b) => b.compareTo(a));
    final page = pending.take(_pageSize).toSet();
    final batchSize = page.length;
    if (page.isNotEmpty) {
      final rows = await session.command(
        'UID FETCH ${page.join(',')} (UID FLAGS INTERNALDATE BODY.PEEK[]<0.$_maxBytes>)',
      );
      for (final row in rows) {
        // Ignore unsolicited flags-only FETCH notifications.
        if (row.bytes == null ||
            !RegExp(
              r'^\* \d+ FETCH \(',
              caseSensitive: false,
            ).hasMatch(row.line)) {
          continue;
        }
        final uidText = _field(r'\bUID\s+(\d+)', row.line);
        final uid = _uid(uidText);
        if (!page.remove(uid)) throw _invalid;
        final flags = _field(
          r'\bFLAGS\s+\(([^)]*)\)',
          row.line,
        ).toLowerCase().split(RegExp(r'\s+'));
        if (flags.contains(r'\deleted')) {
          known.remove(uid);
          removed.add(id(uid));
          continue;
        }
        final received = _internalDate(
          _field(r'\bINTERNALDATE\s+"([^"]+)"', row.line),
        );
        if (received.isBefore(cutoff)) {
          if ((known[uid] ?? -1) >= 0) removed.add(id(uid));
          known[uid] = -1;
          continue;
        }
        final isUnread = !flags.contains(r'\seen');
        final isStarred = flags.contains(r'\flagged');
        messages.add(
          decodeInboxMessage(
            row.bytes!,
            id: id(uid),
            accountId: account.id,
            received: received,
            unread: isUnread,
            starred: isStarred,
          ),
        );
        known[uid] = _flags(isUnread, isStarred);
      }
      // A successful UID FETCH omits UIDs expunged since SEARCH.
      for (final uid in page) {
        known.remove(uid);
        removed.add(id(uid));
      }
    }
    return MailPage(
      messages: messages,
      removedIds: removed.toList(),
      progress: (processed: batchSize, remaining: pending.length - batchSize),
      more: pending.length > _pageSize,
      reset: previous == null && account.cursor != null,
      cursor: jsonEncode({
        'account': account.id,
        'imap': validity,
        'days': account.days,
        'known': {
          for (final entry in known.entries) '${entry.key}': entry.value,
        },
      }),
    );
  });
}

int _flags(bool unread, bool starred) => (unread ? 1 : 0) | (starred ? 2 : 0);

Map<int, int>? _restore(MailAccount account, int validity) {
  final raw = account.cursor;
  if (raw == null) return null;
  try {
    final data = jsonDecode(raw);
    if (data is! Map ||
        data['account'] != account.id ||
        data['imap'] != validity ||
        data['days'] != account.days ||
        data['known'] is! Map) {
      return null;
    }
    final state = <int, int>{};
    for (final entry in (data['known'] as Map).entries) {
      final flags = entry.value;
      if (flags is! int || flags < -1 || flags > 3) return null;
      state[_uid(entry.key)] = flags;
    }
    return state;
  } on FormatException {
    return null;
  } on MailException {
    return null;
  }
}

String _quote(String value) {
  if (value.isEmpty || value.contains(RegExp(r'[^\x20-\x7e]'))) {
    throw const MailException(MailFailure.configuration);
  }
  return '"${value.replaceAll('\\', '\\\\').replaceAll('"', '\\"')}"';
}

int _uid(String value) {
  final number = int.tryParse(value);
  if (number == null || number < 1 || number > 0xffffffff) throw _invalid;
  return number;
}

String _field(String pattern, String line) =>
    RegExp(pattern, caseSensitive: false).firstMatch(line)?[1] ??
    (throw _invalid);

DateTime _internalDate(String value) {
  final m = RegExp(
    r'^\s*(\d{1,2})-([a-zA-Z]{3})-(\d{4}) (\d\d):(\d\d):(\d\d) ([+-])(\d\d)(\d\d)$',
  ).firstMatch(value);
  if (m == null) throw _invalid;
  int n(int i) => int.parse(m[i]!);
  final month =
      _months.indexWhere(
        (month) => month.toLowerCase() == m[2]!.toLowerCase(),
      ) +
      1;
  final date = DateTime.utc(n(3), month, n(1), n(4), n(5), n(6));
  if (month == 0 ||
      date.day != n(1) ||
      n(4) >= 24 ||
      n(5) >= 60 ||
      n(6) >= 60 ||
      n(8) >= 24 ||
      n(9) >= 60) {
    throw _invalid;
  }
  final minutes = (n(8) * 60 + n(9)) * (m[7] == '-' ? -1 : 1);
  return date.subtract(Duration(minutes: minutes));
}

/// IMAP framing is octet-based. No line or tagged response inside a literal
/// can terminate the command; a literal can cross arbitrary TLS records.
class _Session {
  _Session(this.wire, this.timeout) : _input = StreamIterator(wire.input);
  final ImapWire wire;
  final Duration timeout;
  final StreamIterator<List<int>> _input;
  List<int> _chunk = const [];
  int _pos = 0;
  int _seq = 0;
  bool _closed = false;

  void close() {
    if (_closed) return;
    _closed = true;
    _input.cancel().ignore();
    wire.close();
  }

  Future<void> _fill() async {
    while (_pos == _chunk.length) {
      if (_closed || !await _input.moveNext()) {
        throw _closed ? _cancelled : _network;
      }
      _chunk = _input.current;
      _pos = 0;
    }
  }

  Future<String> line() async {
    final bytes = BytesBuilder(copy: false);
    while (true) {
      await _fill();
      final newline = _chunk.indexOf(10, _pos);
      final end = newline < 0 ? _chunk.length : newline;
      if (bytes.length + end - _pos > 2 * 1024 * 1024) throw _invalid;
      bytes.add(_chunk.sublist(_pos, end));
      _pos = end;
      if (newline >= 0) {
        _pos++;
        final raw = bytes.takeBytes();
        if (raw.isEmpty || raw.last != 13) throw _invalid;
        return latin1
            .decode(raw, allowInvalid: true)
            .substring(0, raw.length - 1);
      }
    }
  }

  Future<Uint8List> _literal(int length) async {
    if (length < 0 || length > 0xffffffff) throw _invalid;
    // Some servers ignore the partial FETCH count. Keep only the preview,
    // but consume the entire literal before parsing the next IMAP line.
    final data = Uint8List(length.clamp(0, _maxBytes));
    var consumed = 0;
    while (consumed < length) {
      await _fill();
      final count = (_chunk.length - _pos).clamp(0, length - consumed);
      if (consumed < data.length) {
        final end = (consumed + count).clamp(0, data.length);
        data.setRange(consumed, end, _chunk, _pos);
      }
      _pos += count;
      consumed += count;
    }
    return data;
  }

  Future<List<_Reply>> command(String command, {bool login = false}) async {
    final tag = 'A${++_seq}';
    if (_closed) throw _cancelled;
    wire.send(ascii.encode('$tag $command\r\n'));
    Future<List<_Reply>> read() async {
      final result = <_Reply>[];
      var total = 0;
      while (true) {
        var response = await line();
        final upper = response.toUpperCase();
        if (upper.startsWith('* BYE')) throw _network;
        if (upper.startsWith('$tag ')) {
          if (!RegExp('^$tag OK(?: |\$)').hasMatch(upper)) {
            throw login
                ? const MailException(MailFailure.credentials)
                : _invalid;
          }
          return result;
        }
        if (!upper.startsWith('* ')) throw _invalid;
        List<int>? bytes;
        final literal = RegExp(r'\{(\d+)\+?\}$').firstMatch(response);
        final listing = upper.startsWith('* LIST ');
        if (literal != null && (listing || upper.contains(' FETCH '))) {
          final length = int.tryParse(literal[1]!) ?? -1;
          // A mailbox name is an identifier, never a truncated preview.
          if (listing && length > _maxBytes) throw _invalid;
          bytes = await _literal(length);
          response = '${response.substring(0, literal.start)} ${await line()}';
        }
        total += response.length + (bytes?.length ?? 0);
        if (total > 6 * 1024 * 1024 || result.length > 50000) throw _invalid;
        result.add((line: response, bytes: bytes));
      }
    }

    return read().timeout(timeout);
  }

  Future<Set<int>> search(String criteria) async {
    final result = <int>{};
    var present = false;
    for (final row in await command('UID SEARCH $criteria')) {
      if (!RegExp(
        r'^\* SEARCH(?: |$)',
        caseSensitive: false,
      ).hasMatch(row.line)) {
        continue;
      }
      present = true;
      for (final value in row.line.substring(8).trim().split(RegExp(r'\s+'))) {
        if (value.isNotEmpty) result.add(_uid(value));
      }
    }
    if (!present) throw _invalid;
    return result;
  }
}

final _listRow = RegExp(
  r'^\* LIST +\(([^)]*)\) +(NIL|"(?:[^"\\]|\\["\\])") +(.*)$',
  caseSensitive: false,
);
final _quoted = RegExp(r'^"((?:[^"\\]|\\["\\])*)"$');

String _unquote(String value) {
  if (!value.startsWith('"')) return value;
  final inner = _quoted.firstMatch(value)?[1] ?? (throw _invalid);
  return inner.replaceAllMapped(RegExp(r'\\(["\\])'), (m) => m[1]!);
}

// RFC 3501 modified UTF-7: shifted runs are UTF-16BE in unpadded base64
// with ',' instead of '/'. A literal ampersand is encoded as '&-'.
String _displayName(String part) => part.replaceAllMapped(
  RegExp(r'&([A-Za-z0-9+,]*)-'),
  (match) {
    final run = match[1]!;
    if (run.isEmpty) return '&';
    try {
      final bytes = base64.decode(base64.normalize(run.replaceAll(',', '/')));
      if (bytes.length.isEven) {
        return String.fromCharCodes([
          for (var i = 0; i < bytes.length; i += 2)
            (bytes[i] << 8) | bytes[i + 1],
        ]);
      }
    } on FormatException {
      // Preserve a non-standard name for display rather than losing the folder.
    }
    return match[0]!;
  },
);

const _specialUses = {
  r'\all',
  r'\archive',
  r'\drafts',
  r'\flagged',
  r'\important',
  r'\junk',
  r'\sent',
  r'\spam',
  r'\trash',
};
const _systemNames = {
  'sent',
  'sent items',
  'sent messages',
  'sent mail',
  'outbox',
  'draft',
  'drafts',
  'junk',
  'junk mail',
  'junk email',
  'junk e-mail',
  'spam',
  'trash',
  'deleted',
  'deleted mail',
  'deleted items',
  'deleted messages',
  'bin',
  'archive',
  'archives',
  'all mail',
  'starred',
  'flagged',
  '已发送',
  '已发送邮件',
  '已发邮件',
  '发件箱',
  '已发件箱',
  '草稿',
  '草稿箱',
  '垃圾',
  '垃圾箱',
  '垃圾邮件',
  '垃圾邮件箱',
  '已删除',
  '已删除邮件',
  '已删除项',
  '废纸篓',
  '回收站',
  '归档',
  '所有邮件',
  '全部邮件',
  '星标邮件',
};

List<MailFolder> _folders(List<_Reply> rows) {
  // LIST need not return parents before children. Keep SPECIAL-USE metadata
  // even for a non-selectable parent, but only expose selectable mailboxes.
  final selectable = <String, String?>{};
  final special = <String>{};
  for (final row in rows) {
    if (!row.line.toUpperCase().startsWith('* LIST ')) continue;
    final match = _listRow.firstMatch(row.line) ?? (throw _invalid);
    final flags = match[1]!.toLowerCase().split(RegExp(r'\s+'));
    final delimiter = match[2]!.startsWith('"') ? _unquote(match[2]!) : null;
    final raw = row.bytes == null
        ? _unquote(match[3]!)
        : latin1.decode(row.bytes!);
    if (raw.isEmpty) continue;
    if (raw.contains(RegExp(r'[^\x20-\x7e]'))) throw _invalid;
    if (flags.any(_specialUses.contains)) special.add(raw);
    if (flags.contains(r'\noselect') || flags.contains(r'\nonexistent')) {
      continue;
    }
    selectable[raw.toUpperCase() == 'INBOX' ? 'inbox' : raw] = delimiter;
  }

  return selectable.entries.map((entry) {
    final id = entry.key;
    final inbox = id == 'inbox';
    final delimiter = entry.value;
    final parts = delimiter == null ? [id] : id.split(delimiter);
    final names = parts.map(_displayName).toList();
    var incoming =
        !special.contains(id) &&
        !names.any((name) => _systemNames.contains(name.trim().toLowerCase()));
    if (incoming && delimiter != null && special.isNotEmpty) {
      for (final boundary in delimiter.allMatches(id)) {
        if (special.contains(id.substring(0, boundary.start))) {
          incoming = false;
          break;
        }
      }
    }
    return MailFolder(
      id: id,
      name: inbox ? 'INBOX' : names.join(' / '),
      inbox: inbox,
      incoming: inbox || incoming,
    );
  }).toList();
}
