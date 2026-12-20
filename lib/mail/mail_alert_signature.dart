import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:pinenacl/ed25519.dart' show Signature, VerifyKey;

/// A plain-text alert, with LF or CRLF line endings:
///
///     BaoCode-Alert/1 <Unix seconds> <event ID>
///     <one or more lines of text>
///     BaoCode-Signature: <standard Base64 Ed25519 signature>
///
/// Sign the UTF-8 encoding of the compact JSON array below, not the MIME
/// serialization. Use the decoded subject, lowercase mailbox addresses, LF
/// inside the text and no newline after the array. No key comes from the mail.
final class MailAlertSignature {
  const MailAlertSignature._(this.body, this.event, this._issued);

  final String body;
  // Independent of rule, provider, account, delivery ID and signature bytes.
  // A monitor must use unique IDs, including when it retries with a new time.
  final String event;
  final int _issued;
  int get expires => _issued + Duration.secondsPerDay;

  bool freshAt(DateTime time) {
    final seconds = time.millisecondsSinceEpoch ~/ 1000;
    return seconds >= _issued - 5 * Duration.secondsPerMinute &&
        seconds < expires;
  }

  static const _version = 'BaoCode-Alert/1';
  static const _footer = 'BaoCode-Signature: ';
  static final _header = RegExp(
    r'^BaoCode-Alert/1 ([1-9][0-9]{9}) ([A-Za-z0-9._:-]{1,128})$',
  );

  static Uint8List? _decode(String value, int size) {
    if (value.length != ((size + 2) ~/ 3) * 4) return null;
    try {
      final bytes = base64.decode(value);
      return bytes.length == size && base64.encode(bytes) == value
          ? bytes
          : null;
    } on FormatException {
      return null;
    }
  }

  static BigInt _lastScalar(Uint8List bytes) => bytes.reversed
      .take(32)
      .fold(BigInt.zero, (n, byte) => (n << 8) | BigInt.from(byte));

  static final _p = (BigInt.one << 255) - BigInt.from(19);
  static final _order =
      (BigInt.one << 252) +
      BigInt.parse('27742317777372353535851937790883648493');

  // VerifyKey's constructor only checks length. Reject noncanonical encodings
  // and the eight small-order public keys (five y coordinates, ignoring sign).
  static VerifyKey? _key(String key) {
    final bytes = _decode(key.trim(), VerifyKey.keyLength);
    if (bytes == null) return null;
    final y = _lastScalar(bytes) & ((BigInt.one << 255) - BigInt.one);
    if (y <= BigInt.one ||
        y >= _p - BigInt.one ||
        y == _torsionY ||
        y == _p - _torsionY) {
      return null;
    }
    return VerifyKey(bytes);
  }

  static final _torsionY = BigInt.parse(
    '05fc536d880238b13933c6d305acdfd5f098eff289f4c345b027b2c28f95e826',
    radix: 16,
  );

  static bool validKey(String key) => _key(key) != null;

  static MailAlertSignature? verify({
    required String key,
    required String recipient,
    required String sender,
    required String subject,
    required String body,
    required DateTime received,
  }) {
    if (key.isEmpty ||
        recipient.trim().isEmpty ||
        sender.trim().isEmpty ||
        !body.startsWith('$_version ')) {
      return null;
    }
    final text = body.replaceAll('\r\n', '\n');
    var end = text.length;
    while (text.codeUnitAt(end - 1) == 10) {
      end--;
    }
    final first = text.indexOf('\n');
    final last = text.lastIndexOf('\n', end - 1);
    if (first < 0 || last <= first || !text.startsWith(_footer, last + 1)) {
      return null;
    }
    final header = _header.firstMatch(text.substring(0, first));
    if (header == null) return null;
    final content = text.substring(first + 1, last);
    if (content.trim().isEmpty || content.contains('\r')) return null;
    final bytes = _decode(
      text.substring(last + 1 + _footer.length, end),
      Signature.signatureLength,
    );
    final publicKey = _key(key);
    // RFC 8032: the little-endian S half must be in [0, L).
    if (bytes == null || publicKey == null || _lastScalar(bytes) >= _order) {
      return null;
    }
    final seconds = int.parse(header[1]!);
    final id = header[2]!;
    final alert = MailAlertSignature._(
      content,
      sha256.convert(utf8.encode('${key.trim()}\n$id')).toString(),
      seconds,
    );
    if (!alert.freshAt(received)) return null;
    final payload = jsonEncode([
      _version,
      recipient.trim().toLowerCase(),
      sender.trim().toLowerCase(),
      subject,
      seconds,
      id,
      content,
    ]);
    try {
      if (publicKey.verify(
        signature: Signature(bytes),
        message: utf8.encode(payload),
      )) {
        return alert;
      }
    } on Exception {
      // PineNaCl throws on forged or malformed input. This is ordinary mail.
    }
    return null;
  }
}
