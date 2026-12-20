import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:baocode/mail/mail_alert_signature.dart';
import 'package:baocode/mail/mail_controller.dart';
import 'package:baocode/mail/mail_mime.dart';
import 'package:baocode/mail/mail_models.dart';
import 'package:baocode/mail/mail_store.dart';
import 'package:baocode/mail/mail_vault.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pinenacl/ed25519.dart' show SigningKey;

const _recipient = 'oncall@example.invalid';
const _sender = 'monitor@example.invalid';
const _subject = 'Order sync failure';
const _text = '服务异常: "sync"\n\n  at orders.dart:17';
final _now = DateTime.utc(2026, 12, 18, 12);
final _seconds = _now.millisecondsSinceEpoch ~/ 1000;
final _monitor = SigningKey.generate();
final _key = base64.encode(_monitor.verifyKey);

// The sending side only knows the wire protocol, not any rule, account ID,
// server delivery ID or implementation detail of the verifier.
String _sign({
  String id = 'orders:42',
  String recipient = _recipient,
  String sender = _sender,
  String text = _text,
  int? timestamp,
  SigningKey? signer,
}) {
  final time = timestamp ?? _seconds;
  final payload = jsonEncode([
    'BaoCode-Alert/1',
    recipient,
    sender,
    _subject,
    time,
    id,
    text,
  ]);
  final signed = (signer ?? _monitor).sign(utf8.encode(payload));
  return 'BaoCode-Alert/1 $time $id\n$text\n'
      'BaoCode-Signature: ${base64.encode(signed.signature)}';
}

MailMessage _delivery(
  String id,
  String body, {
  String account = 'a',
  String sender = _sender,
  String subject = _subject,
  DateTime? received,
  bool verified = false,
}) => MailMessage(
  id: id,
  accountId: account,
  sender: sender,
  name: 'Unauthenticated display name',
  subject: subject,
  body: body,
  received: received ?? _now,
  verified: verified,
  attachments: const ['unsigned.txt'],
);

MailAccount _account(String id, String email) => MailAccount(
  id: id,
  provider: MailProvider.qq,
  email: email,
  intervalMinutes: 0,
  cursor: 'initial',
  lastSync: _now.subtract(const Duration(minutes: 5)),
);

MailRule _rule({
  String id = 'rule',
  String? key,
  String? account,
  String body = '',
  MailAction action = MailAction.investigate,
  int mergeMinutes = 0,
}) => MailRule(
  id: id,
  name: 'Orders',
  action: action,
  project: action == MailAction.investigate ? '/orders' : null,
  accountId: account,
  sender: _sender,
  verificationKey: key ?? _key,
  body: body,
  enabled: true,
  mergeMinutes: mergeMinutes,
);

class _Memory implements MailStorage {
  MailSnapshot snapshot = MailSnapshot(
    accounts: [_account('a', _recipient)],
    rules: [_rule()],
  );
  bool writable = true;

  @override
  Future<MailSnapshot> load() async => snapshot;
  @override
  Future<void> save(MailSnapshot value) async {
    if (!writable) throw const MailException(MailFailure.storage);
    snapshot = value;
  }
}

class _Vault extends Fake implements MailVault {
  final values = <String, String>{};
  @override
  Future<void> write(String id, String value) async {
    values[id] = value;
  }

  @override
  Future<String?> read(String id) async => values[id];
}

class _Inbox extends Fake implements MailGateway {
  final pages = <String, MailPage>{};
  @override
  Future<MailPage> sync(MailAccount account) async => pages.remove(account.id)!;
  @override
  void dispose() {}
}

class _Investigator extends Fake implements MailInvestigator {
  final calls = <MailMessage>[];
  Completer<void>? waiting;
  @override
  Map<String, String> get projects => const {'/orders': 'Orders'};

  @override
  Future<MailResult> investigate(
    MailRule rule,
    MailMessage mail,
    bool Function() current,
  ) async {
    if (!current() || !rule.matches(mail) || rule.enabled && !mail.verified) {
      throw StateError('Unauthorized investigation');
    }
    calls.add(mail);
    await waiting?.future;
    return (finding: 'Issue', plan: 'Review', sessionId: 'run-${mail.key}');
  }
}

void main() {
  test('only raw canonical Base64 Ed25519 public keys are allowed', () {
    expect(MailAlertSignature.validKey(_key), isTrue);
    for (final key in [
      '',
      'invalid',
      _key.substring(0, _key.length - 1),
      base64.encode(List.filled(31, 0)),
      base64.encode(List.filled(32, 0)),
      base64.encode([1, ...List.filled(31, 0)]),
      base64.encode(List.filled(32, 255)),
      base64.encode(_monitor),
    ]) {
      expect(MailAlertSignature.validKey(key), isFalse);
    }
  });

  test('real MIME decoding and multiline CRLF preserve the signed text', () {
    final body = _sign().replaceAll('\n', '\r\n');
    final mail = decodeInboxMessage(
      utf8.encode(
        'From: Someone Else <MONITOR@example.invalid>\r\n'
        'Subject: $_subject\r\n'
        'To: other@example.invalid\r\n'
        'Authentication-Results: dkim=pass\r\n'
        'Content-Type: text/plain; charset=utf-8\r\n\r\n$body\r\n',
      ),
      id: 'one',
      accountId: 'a',
      received: _now,
      unread: true,
      starred: false,
    );
    expect(mail.verified, isFalse);
    expect(_rule(body: 'orders.dart').accepts(mail, _recipient), isTrue);
    expect(_rule().accepts(mail, 'other@example.invalid'), isFalse);
    expect(_rule(key: '').accepts(mail, _recipient), isFalse);
    expect(_rule(account: 'b').accepts(mail, _recipient), isFalse);
    expect(_rule(body: 'orders:42').accepts(mail, _recipient), isFalse);
    expect(
      _rule()
          .signedAlert(
            _delivery('two', '$body\r\n\r\n'),
            _recipient.toUpperCase(),
          )
          ?.body,
      _text,
    );
    expect(
      _rule().accepts(_delivery('ok', 'ordinary', verified: true), _recipient),
      isTrue,
    );
    expect(
      _rule(body: 'no-match')
          .accepts(_delivery('bad', 'ordinary', verified: true), _recipient),
      isFalse,
    );
  });

  test(
    'forgeries, field substitutions and invalid time windows fail closed',
    () {
      final signed = _sign();
      for (final body in [
        _text,
        'Authentication-Results: dkim=pass\n$_text',
        _sign(signer: SigningKey.generate()),
        _sign(sender: 'someone@example.invalid'),
        _sign(recipient: 'other@example.invalid'),
        _sign(timestamp: _seconds + 301),
        _sign(timestamp: _seconds - 86400),
        signed.replaceFirst('orders:42', 'orders:43'),
        signed.replaceFirst('$_seconds', '${_seconds - 1}'),
        signed.replaceFirst('17', '18', signed.indexOf('dart:')),
        signed.replaceFirst('orders.dart', 'orders.dart '),
        'forwarded\n$signed',
        '$signed\nnot signed',
        '$signed\n$signed',
        signed.substring(0, signed.length - 1),
      ]) {
        expect(_rule().accepts(_delivery('x', body), _recipient), isFalse);
      }
      expect(
        _rule().accepts(_delivery('x', signed, subject: 'Updated'), _recipient),
        isFalse,
      );
    },
  );

  group('signed deliveries', () {
    late _Memory memory;
    late _Inbox inbox;
    late _Investigator investigator;
    late MailController controller;
    late DateTime clock;
    MailController open() => MailController(
      gateway: inbox,
      investigator: investigator,
      storage: memory,
      now: () => clock,
    );
    setUp(() {
      clock = _now;
      memory = _Memory();
      inbox = _Inbox();
      investigator = _Investigator();
      controller = open();
    });
    tearDown(() => controller.dispose());
    Future<void> deliver(
      List<MailMessage> mail, {
      bool reset = false,
      List<String> removed = const [],
    }) async {
      inbox.pages['a'] = MailPage(
        cursor: 'next',
        messages: mail,
        reset: reset,
        removedIds: removed,
      );
      await controller.sync('a');
      await pumpEventQueue();
    }

    test('only the authorized run receives the stripped trusted copy; no notification merging', () async {
      memory.snapshot = memory.snapshot.copyWith(
        rules: [_rule(mergeMinutes: 30)],
      );
      await controller.start();
      final raw = _sign();
      await deliver([
        _delivery('forged', raw.replaceFirst('orders.dart', 'fake.dart')),
      ]);
      await deliver([_delivery('authentic', raw)]);
      await deliver([_delivery('ordinary', _text)]);
      expect(
        controller.incidents
            .singleWhere((i) => i.status == MailStatus.notified)
            .messageKeys,
        ['a:forged', 'a:ordinary'],
      );
      expect(
        controller.incidents
            .singleWhere((i) => i.status == MailStatus.pending)
            .messageKeys,
        ['a:authentic'],
      );
      final run = investigator.calls.single;
      expect(run.verified, isTrue);
      expect(run.body, _text);
      expect(run.name, isEmpty);
      expect(run.attachments, isEmpty);
      final original = controller.messages.singleWhere(
        (m) => m.id == 'authentic',
      );
      expect(original.body, raw);
      expect(original.verified, isFalse);
      expect(
        await controller.investigate(original, project: '/orders'),
        isNotNull,
      );
      expect(investigator.calls.last.verified, isFalse);
      expect(investigator.calls.last.body, raw);
    });

    test('replay guard survives encrypted reload, source deletion, new rule and re-signing', () async {
      await controller.start();
      final raw = _sign();
      await deliver([_delivery('one', raw), _delivery('two', raw)]);
      expect(investigator.calls, hasLength(1));
      expect(controller.incidents, hasLength(1));
      final directory = await Directory.systemTemp.createTemp('mail-alert-');
      addTearDown(() => directory.delete(recursive: true));
      final vault = _Vault();
      MailStore disk() => MailStore(directory: directory.path, vault: vault);
      await disk().save(memory.snapshot);
      controller.dispose();
      memory.snapshot = await disk().load();
      controller = open();
      await controller.start();
      expect(controller.rules.single.verificationKey, _key);
      expect(controller.incidents.single.rule.verificationKey, _key);
      expect(
        controller.messages.every((m) => !m.verified && m.body == raw),
        isTrue,
      );
      await deliver([], removed: ['one', 'two']);
      expect(controller.incidents, isEmpty);
      expect(await controller.removeRule('rule'), isTrue);
      expect(await controller.saveRule(_rule(id: '', key: 'bad')), isFalse);
      expect(await controller.saveRule(_rule(id: '', key: ' $_key ')), isTrue);
      final rule = controller.rules.single;
      expect(await controller.enableRule(rule.id, false), isTrue);
      expect(await controller.enableRule(rule.id, true), isTrue);
      expect(controller.rules.single.verificationKey, _key);
      await deliver([
        _delivery('three', raw),
        _delivery('four', _sign(timestamp: _seconds - 5)),
      ]);
      expect(investigator.calls, hasLength(1));
      expect(controller.incidents, isEmpty);
    });

    test(
      'mailbox binding and concurrent accounts share one durable replay guard',
      () async {
        const other = 'other@example.invalid';
        memory.snapshot = memory.snapshot.copyWith(
          accounts: [_account('a', _recipient), _account('b', other)],
          rules: [
            _rule(account: 'a'),
            _rule(id: 'second', account: 'b'),
          ],
        );
        await controller.start();
        final raw = _sign();
        inbox.pages['b'] = MailPage(
          cursor: 'wrong',
          messages: [_delivery('wrong', raw, account: 'b')],
        );
        await controller.sync('b');
        expect(controller.incidents.single.status, MailStatus.notified);
        expect(memory.snapshot.alertExpiries, isEmpty);
        inbox.pages['a'] = MailPage(
          cursor: 'a',
          messages: [_delivery('one', raw)],
        );
        inbox.pages['b'] = MailPage(
          cursor: 'b',
          messages: [_delivery('two', _sign(recipient: other), account: 'b')],
        );
        await controller.sync();
        await pumpEventQueue();
        expect(investigator.calls, hasLength(1));
        expect(memory.snapshot.alertExpiries, hasLength(1));
      },
    );

    test('baseline is spent, failed commits retry, expired queued work is rejected', () async {
      await controller.start();
      final old = _sign();
      await deliver([_delivery('old', old)], reset: true);
      await deliver([_delivery('redelivery', old)]);
      expect(controller.incidents, isEmpty);
      final fresh = _sign(id: 'new');
      memory.writable = false;
      await deliver([_delivery('live', fresh)]);
      expect(controller.errors['a'], MailFailure.storage);
      expect(investigator.calls, isEmpty);
      memory.writable = true;
      final gate = investigator.waiting = Completer<void>();
      await deliver([_delivery('live', fresh)]);
      await deliver([_delivery('queued', _sign(id: 'queue'))]);
      expect(investigator.calls, hasLength(1));
      clock = clock.add(const Duration(days: 1));
      gate.complete();
      await pumpEventQueue();
      expect(investigator.calls, hasLength(1));
      expect(
        controller.incidents.every((i) => i.status == MailStatus.failed),
        isTrue,
      );
      await deliver([_delivery('expired', old)]);
      expect(memory.snapshot.alertExpiries, isEmpty);
      expect(investigator.calls, hasLength(1));
    });

    test(
      'replacing queued mail under the same delivery ID invalidates proof',
      () async {
        await controller.start();
        final gate = investigator.waiting = Completer<void>();
        await deliver([_delivery('live', _sign())]);
        await deliver([_delivery('queued', _sign(id: 'queue'))]);
        await deliver([_delivery('queued', 'unsigned replacement')]);
        gate.complete();
        await pumpEventQueue();
        expect(investigator.calls.single.id, 'live');
        expect(controller.incidents.first.status, MailStatus.failed);
      },
    );

    test('ordinary mail notifies, summary may be signed, notify never investigates', () async {
      memory.snapshot = memory.snapshot.copyWith(rules: []);
      await controller.start();
      for (final action in [MailAction.notify, MailAction.summary]) {
        expect(
          await controller.saveRule(_rule(id: '', key: '', action: action)),
          isTrue,
        );
        await deliver([_delivery('unsigned-${action.name}', _text)]);
        expect(controller.incidents.first.status, MailStatus.notified);
        expect(
          await controller.saveRule(
            _rule(id: controller.rules.single.id, action: action),
          ),
          isTrue,
        );
        await deliver([_delivery(action.name, _sign(id: action.name))]);
        expect(
          controller.incidents.first.status,
          action == MailAction.notify
              ? MailStatus.notified
              : MailStatus.summary,
        );
        await controller.removeRule(controller.rules.single.id);
      }
      expect(investigator.calls.single.body, _text);
    });
  });
}
