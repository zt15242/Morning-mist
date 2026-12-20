import 'dart:convert';

import 'package:bao_agent/encoding.dart';
import 'package:html/dom.dart';
import 'package:html/parser.dart' as html;

import 'mail_models.dart';

const _textLimit = 128 * 1024;
String _clip(String s, int limit) {
  if (s.length <= limit) return s;
  final last = s.codeUnitAt(limit - 1);
  return '${s.substring(0, last >= 0xd800 && last <= 0xdbff ? limit - 1 : limit)}…';
}

final _controls = RegExp(
  r'[\x00-\x08\x0b-\x1f\x7f-\x9f\u200b-\u200f\u202a-\u202e\u2066-\u2069\ufeff]',
);

String mailText(String value, {bool isHtml = false, int limit = _textLimit}) {
  final text = isHtml ? _visibleText(_clip(value, 2 * _textLimit)) : value;
  return _clip(
    text
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n')
        .replaceAll(_controls, '')
        .trim(),
    limit,
  );
}

String mailHeader(String value) =>
    mailText(value, limit: 2048).replaceAll(RegExp(r'\s+'), ' ');

String mailFilename(String value) =>
    _clip(mailHeader(value).split(RegExp(r'[/\\]')).last, 255);

// Only produce text nodes. Never load links, remote images, embedded content
// or CSS, and never hand the original markup to a renderer or an investigator.
String _visibleText(String source) {
  const skip = {
    'head',
    'style',
    'title',
    'script',
    'noscript',
    'svg',
    'iframe',
    'object',
    'embed',
    'form',
    'template',
    'canvas',
    'audio',
    'video',
  };
  const blocks = {
    'br',
    'hr',
    'div',
    'p',
    'table',
    'tr',
    'li',
    'blockquote',
    'section',
    'article',
    'header',
    'footer',
    'pre',
    'h1',
    'h2',
    'h3',
    'h4',
  };
  final hidden = RegExp(
    r'(?:display\s*:\s*none|visibility\s*:\s*hidden)',
    caseSensitive: false,
  );
  final out = StringBuffer();
  void visit(Node node, int depth) {
    if (depth > 100 || out.length >= _textLimit) return;
    if (node is Text) {
      out.write(node.data);
    } else if (node is Element) {
      final tag = node.localName;
      if (skip.contains(tag) ||
          node.attributes.containsKey('hidden') ||
          node.attributes['aria-hidden'] == 'true' ||
          hidden.hasMatch(node.attributes['style'] ?? '')) {
        return;
      }
      if (blocks.contains(tag)) out.writeln();
      for (final child in node.nodes) {
        visit(child, depth + 1);
      }
      if (blocks.contains(tag)) out.writeln();
      if (tag == 'th' || tag == 'td') out.write(' ');
    }
  }

  try {
    for (final node in html.parseFragment(source).nodes) {
      visit(node, 0);
    }
  } catch (_) {
    return '';
  }
  return out.toString().replaceAll(RegExp(r'[ \t]*\n(?:[ \t]*\n)+'), '\n');
}

String _decode(List<int> bytes, String charset) {
  final id = TextEncodings.normalizeId(charset.toLowerCase());
  if (id == 'utf8') return utf8.decode(bytes, allowMalformed: true);
  try {
    return TextEncodings.decode(bytes, id);
  } on FormatException {
    return utf8.decode(bytes, allowMalformed: true);
  }
}

// A latin1 string here maps byte-for-byte to the wire, including arbitrary
// split points inside UTF-8, QP or base64 data in a partial IMAP FETCH.
List<int> _transfer(String raw, String encoding) {
  switch (encoding.toLowerCase()) {
    case 'b':
    case 'base64':
      final compact = raw.replaceAll(RegExp(r'\s'), '');
      try {
        return base64.decode(
          compact.length % 4 == 1
              ? compact.substring(0, compact.length - 1)
              : compact,
        );
      } on FormatException {
        return const [];
      }
    case 'q':
    case 'quoted-printable':
      return raw
          .replaceAll(RegExp(r'=\r?\n'), '')
          .replaceAllMapped(
            RegExp(r'=([\da-fA-F]{2})'),
            (match) => String.fromCharCode(int.parse(match[1]!, radix: 16)),
          )
          .codeUnits;
    default:
      return raw.codeUnits;
  }
}

final _word = RegExp(r'=\?([^?\s]{1,60})\?([BbQq])\?([^?\r\n]*)\?=');
String _encodedWords(String value) {
  final out = StringBuffer();
  var pos = 0;
  for (final match in _word.allMatches(value)) {
    final before = value.substring(pos, match.start);
    if (pos == 0 || before.trim().isNotEmpty) {
      out.write(_decode(before.codeUnits, 'utf8'));
    }
    final encoding = match[2]!.toLowerCase();
    final data = encoding == 'q' ? match[3]!.replaceAll('_', ' ') : match[3]!;
    out.write(_decode(_transfer(data, encoding), match[1]!));
    pos = match.end;
  }
  out.write(_decode(value.substring(pos).codeUnits, 'utf8'));
  return mailHeader(out.toString());
}

String _parameter(String header, String key) {
  final attributes = RegExp(
    r';\s*([\w*-]+)\s*=\s*(?:"((?:[^"\\]|\\.)*)"|([^;\s]*))',
  );
  final parts = <String, String>{};
  for (final match in attributes.allMatches(header)) {
    parts[match[1]!.toLowerCase()] = (match[2] ?? match[3]!).replaceAllMapped(
      RegExp(r'\\(.)'),
      (m) => m[1]!,
    );
  }
  if (key == 'boundary') return parts[key] ?? '';
  final extended =
      parts['$key*'] ??
      [for (int i = 0; parts.containsKey('$key*$i*'); i++) parts['$key*$i*']!]
          .join();
  if (extended.isNotEmpty) {
    final chunks = extended.split("'");
    if (chunks.length >= 3) {
      final encoded = chunks.skip(2).join("'");
      final data = encoded.replaceAllMapped(
        RegExp(r'%([\da-fA-F]{2})'),
        (m) => String.fromCharCode(int.parse(m[1]!, radix: 16)),
      );
      return _decode(data.codeUnits, chunks.first);
    }
  }
  return _encodedWords(parts[key] ?? '');
}

({Map<String, String> headers, String body}) _split(String raw) {
  final separator = RegExp(r'\r?\n\r?\n').firstMatch(raw);
  if (separator == null || separator.start > 65536) {
    return (headers: const {}, body: '');
  }
  final headers = <String, String>{};
  final lines = raw
      .substring(0, separator.start)
      .replaceAll(RegExp(r'\r?\n[ \t]+'), ' ');
  for (final line in const LineSplitter().convert(lines)) {
    final colon = line.indexOf(':');
    if (colon > 0) {
      headers.putIfAbsent(
        line.substring(0, colon).trim().toLowerCase(),
        () => line.substring(colon + 1).trim(),
      );
    }
  }
  return (headers: headers, body: raw.substring(separator.end));
}

/// Decode only the visible message and attachment names. The caller supplies
/// the UID and the server's INTERNALDATE; neither is read from wire headers.
MailMessage decodeInboxMessage(
  List<int> bytes, {
  required String id,
  required String accountId,
  required DateTime received,
  required bool unread,
  required bool starred,
}) {
  final root = _split(latin1.decode(bytes));
  final files = <String>[];
  var remaining = 100;
  ({String text, bool plain}) part(
    Map<String, String> headers,
    String body,
    int depth,
  ) {
    const empty = (text: '', plain: false);
    if (depth > 8 || --remaining < 0) return empty;
    final type = headers['content-type'] ?? 'text/plain';
    final mime = type.split(';').first.trim().toLowerCase();
    final disposition = headers['content-disposition'] ?? '';
    var filename = _parameter(disposition, 'filename');
    if (filename.isEmpty) filename = _parameter(type, 'name');
    if (filename.isNotEmpty ||
        disposition.toLowerCase().startsWith('attachment')) {
      final name = mailFilename(filename);
      if (name.isNotEmpty) files.add(name);
      return empty;
    }
    if (mime.startsWith('multipart/')) {
      final boundary = _parameter(type, 'boundary');
      if (boundary.isEmpty || boundary.length > 200) return empty;
      final delimiter = RegExp(
        '^--${RegExp.escape(boundary)}'
        r'(--)?[ \t]*\r?$',
        multiLine: true,
      );
      final sections = <({String text, bool plain})>[];
      int? start;
      void append(int end) {
        final section = _split(body.substring(start!, end));
        final decoded = part(section.headers, section.body, depth + 1);
        if (decoded.text.isNotEmpty) sections.add(decoded);
      }

      for (final m in delimiter.allMatches(body)) {
        if (start != null) append(m.start);
        start = null;
        if (m[1] != null || remaining <= 0) break;
        final eol = body.indexOf('\n', m.end);
        if (eol < 0) break;
        start = eol + 1;
      }
      if (start != null) append(body.length);
      if (sections.isEmpty) return empty;
      if (mime == 'multipart/alternative') {
        return sections.firstWhere(
          (s) => s.plain,
          orElse: () => sections.first,
        );
      }
      return (
        text: sections.map((s) => s.text).join('\n'),
        plain: sections.every((s) => s.plain),
      );
    }
    if (mime != 'text/html' && mime != 'text/plain') return empty;
    final data = _transfer(body, headers['content-transfer-encoding'] ?? '');
    final text = _decode(data, _parameter(type, 'charset'));
    return (
      text: mailText(text, isHtml: mime == 'text/html'),
      plain: mime == 'text/plain',
    );
  }

  final from = root.headers['from'] ?? '';
  final address = RegExp(r'<\s*([^<>\s]+@[^<>\s]+)\s*>').firstMatch(from);
  final sender =
      address?[1] ??
      (RegExp(r'^[^<>\s,]+@[^<>\s,]+$').hasMatch(from) ? from : '');
  final name = address == null
      ? ''
      : from
            .substring(0, address.start)
            .trim()
            .replaceAll(RegExp(r'^"|"$'), '');
  final body = part(root.headers, root.body, 0);
  return MailMessage(
    id: id,
    accountId: accountId,
    received: received,
    unread: unread,
    starred: starred,
    sender: mailHeader(_decode(sender.codeUnits, 'utf8')),
    name: _encodedWords(name),
    subject: _encodedWords(root.headers['subject'] ?? ''),
    body: mailText(body.text),
    attachments: files,
    // From, DKIM-Signature and Authentication-Results are attacker-controlled
    // here. Nothing in a raw message establishes verified provenance.
    verified: false,
  );
}
