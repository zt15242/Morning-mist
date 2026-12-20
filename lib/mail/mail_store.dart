import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:pinenacl/x25519.dart' show EncryptedMessage, SecretBox;

import '../platform/data_dir.dart';
import 'mail_models.dart';
import 'mail_vault.dart';

/// One version of the local inbox. No password or authorization token belongs
/// here. The provider cursor, mail and the work it triggered commit together.
class MailSnapshot {
  const MailSnapshot({
    this.accounts = const [],
    this.messages = const [],
    this.rules = const [],
    this.incidents = const [],
    this.alertExpiries = const {},
  });

  final List<MailAccount> accounts;
  final List<MailMessage> messages;
  final List<MailRule> rules;
  final List<MailIncident> incidents;
  // Retain spent event hashes until their signed deadlines, even after deleting
  // the source, disconnecting the account or replacing the matching rule.
  final Map<String, int> alertExpiries;

  MailSnapshot copyWith({
    List<MailAccount>? accounts,
    List<MailMessage>? messages,
    List<MailRule>? rules,
    List<MailIncident>? incidents,
    Map<String, int>? alertExpiries,
  }) => MailSnapshot(
    accounts: accounts ?? this.accounts,
    messages: messages ?? this.messages,
    rules: rules ?? this.rules,
    incidents: incidents ?? this.incidents,
    alertExpiries: alertExpiries ?? this.alertExpiries,
  );

  static Map<String, Object?> _rule(MailRule r) => {
    'id': r.id,
    'name': r.name,
    'action': r.action.name,
    'account': r.accountId,
    'sender': r.sender,
    'subject': r.subject,
    'body': r.body,
    'exclude': r.exclude,
    'verificationKey': r.verificationKey,
    'project': r.project,
    'skill': r.skill,
    'merge': r.mergeMinutes,
    'limit': r.dailyLimit,
    'enabled': r.enabled,
  };

  static MailRule _decodeRule(Map r) => MailRule(
    id: r['id'],
    name: r['name'],
    action: MailAction.values.byName(r['action']),
    accountId: r['account'],
    sender: r['sender'],
    subject: r['subject'],
    body: r['body'],
    exclude: r['exclude'],
    verificationKey: r['verificationKey'] ?? '',
    project: r['project'],
    skill: r['skill'],
    mergeMinutes: r['merge'],
    dailyLimit: r['limit'],
    enabled: r['enabled'],
  );

  Map<String, Object?> _encode() => {
    'version': 1,
    'alertExpiries': alertExpiries,
    'accounts': [
      for (final a in accounts)
        {
          'id': a.id,
          'provider': a.provider.name,
          'email': a.email,
          'clientId': a.clientId,
          'days': a.days,
          'interval': a.intervalMinutes,
          'enabled': a.enabled,
          'cursor': a.cursor,
          'folders': [
            for (final f in a.folders)
              {
                'id': f.id,
                'name': f.name,
                'inbox': f.inbox,
                'incoming': f.incoming,
                'cursor': f.cursor,
                'ready': f.ready,
              },
          ],
          'sync': a.lastSync?.toUtc().toIso8601String(),
        },
    ],
    'messages': [
      for (final m in messages)
        {
          'id': m.id,
          'account': m.accountId,
          'folder': m.folderId,
          'sender': m.sender,
          'name': m.name,
          'subject': m.subject,
          'body': m.body,
          'received': m.received.toUtc().toIso8601String(),
          'unread': m.unread,
          'starred': m.starred,
          'verified': m.verified,
          'attachments': m.attachments,
        },
    ],
    'rules': rules.map(_rule).toList(),
    'incidents': [
      for (final i in incidents)
        {
          'id': i.id,
          'messages': i.messageKeys,
          'rule': _rule(i.rule),
          'created': i.created.toUtc().toIso8601String(),
          'status': i.status.name,
          'finding': i.finding,
          'plan': i.plan,
          'session': i.sessionId,
        },
    ],
  };

  static MailSnapshot _decode(Map data) {
    if (data['version'] != 1) throw const FormatException();
    return MailSnapshot(
      alertExpiries: Map<String, int>.unmodifiable(
        data['alertExpiries'] as Map? ?? const {},
      ),
      accounts: [
        for (final a in data['accounts'] as List)
          MailAccount(
            id: a['id'],
            provider: MailProvider.values.byName(a['provider']),
            email: a['email'],
            clientId: a['clientId'],
            days: a['days'],
            intervalMinutes: a['interval'],
            enabled: a['enabled'],
            cursor: a['cursor'],
            folders: a['folders'] == null
                ? const [MailFolder.primary]
                : [
                    for (final f in a['folders'] as List)
                      MailFolder(
                        id: f['id'],
                        name: f['name'],
                        inbox: f['inbox'],
                        incoming: f['incoming'],
                        cursor: f['cursor'],
                        ready: f['ready'],
                      ),
                  ],
            lastSync: a['sync'] == null
                ? null
                : DateTime.parse(a['sync']).toLocal(),
          ),
      ],
      messages: [
        for (final m in data['messages'] as List)
          MailMessage(
            id: m['id'],
            accountId: m['account'],
            folderId: m['folder'] ?? 'inbox',
            sender: m['sender'],
            name: m['name'],
            subject: m['subject'],
            body: m['body'],
            received: DateTime.parse(m['received']).toLocal(),
            unread: m['unread'],
            starred: m['starred'],
            verified: m['verified'],
            attachments: List<String>.unmodifiable(m['attachments'] as List),
          ),
      ],
      rules: [for (final r in data['rules'] as List) _decodeRule(r)],
      incidents: [
        for (final i in data['incidents'] as List)
          MailIncident(
            id: i['id'],
            messageKeys: List<String>.unmodifiable(i['messages'] as List),
            rule: _decodeRule(i['rule']),
            created: DateTime.parse(i['created']).toLocal(),
            status: MailStatus.values.byName(i['status']),
            finding: i['finding'],
            plan: i['plan'],
            sessionId: i['session'],
          ),
      ],
    );
  }
}

abstract interface class MailStorage {
  Future<MailSnapshot> load();
  Future<void> save(MailSnapshot snapshot);
}

Uint8List _random(int n) {
  final random = Random.secure();
  return Uint8List.fromList(List.generate(n, (_) => random.nextInt(256)));
}

Future<Uint8List> _seal(MailSnapshot snapshot, Uint8List key) =>
    Isolate.run(() {
      final box = SecretBox(key);
      return Uint8List.fromList(
        box.encrypt(
          utf8.encode(jsonEncode(snapshot._encode())),
          nonce: _random(EncryptedMessage.nonceLength),
        ),
      );
    });

Future<MailSnapshot> _open(Uint8List bytes, Uint8List key) => Isolate.run(() {
  // PineNaCl's fromList caps the entire envelope at 1 MiB. Use the same
  // constructor as encrypt, preserving the nonce and authenticated ciphertext.
  const offset = EncryptedMessage.nonceLength;
  if (bytes.length <= offset) throw const FormatException();
  final plain = SecretBox(key).decrypt(
    EncryptedMessage(
      nonce: Uint8List.sublistView(bytes, 0, offset),
      cipherText: Uint8List.sublistView(bytes, offset),
    ),
  );
  return MailSnapshot._decode(jsonDecode(utf8.decode(plain)) as Map);
});

/// Keep the key in the platform vault, never beside the mail. Do not open
/// the vault at all on startup for users who haven't set up mail.
class MailStore implements MailStorage {
  MailStore({String? directory, MailVault? vault})
    : _file = File(
        p.join(
          directory ?? DataDirectory.current.stateDir,
          'mail',
          'inbox.bin',
        ),
      ),
      _vault = vault ?? MailVault();

  final File _file;

  // Keep model conversations encrypted in workspace preferences, using the
  // existing mailbox key. Opening a report must never generate a replacement.
  Future<String> sealConversation(
    String id,
    String project,
    List<String> turns,
  ) async {
    final key = await _getKey(create: false);
    final data = utf8.encode(jsonEncode([id, project, turns]));
    return base64Encode(SecretBox(key).encrypt(data));
  }

  Future<List<String>> openConversation(
    String id,
    String project,
    String sealed,
  ) async {
    final key = await _getKey(create: false);
    final bytes = base64Decode(sealed);
    const offset = EncryptedMessage.nonceLength;
    final plain = SecretBox(key).decrypt(
      EncryptedMessage(
        nonce: Uint8List.sublistView(bytes, 0, offset),
        cipherText: Uint8List.sublistView(bytes, offset),
      ),
    );
    if (jsonDecode(utf8.decode(plain))
        case [
          final String session,
          final String root,
          final List<dynamic> messages,
        ]
        when session == id && root == project && messages.isNotEmpty) {
      return List<String>.from(messages);
    }
    throw const MailException(MailFailure.cache);
  }

  final MailVault _vault;
  late final String _alias =
      'cache-${sha256.convert(utf8.encode(_file.absolute.path))}';
  Uint8List? _key;
  String? _version;

  Future<Uint8List> _getKey({required bool create}) async {
    final cached = _key;
    if (cached != null) return cached;
    try {
      var value = await _vault.read(_alias);
      if (value == null && create) {
        value = base64.encode(_random(SecretBox.keyLength));
        await _vault.write(_alias, value);
      }
      if (value == null) throw const MailException(MailFailure.vault);
      final key = base64.decode(value);
      if (key.length != SecretBox.keyLength) {
        throw const MailException(MailFailure.vault);
      }
      return _key = key;
    } on Object {
      throw const MailException(MailFailure.vault);
    }
  }

  // A fresh random nonce identifies a cache generation. Check it under the
  // writer lock so a second process cannot replay an old cursor over a new one.
  String _stamp(Uint8List bytes) =>
      base64.encode(bytes.sublist(0, EncryptedMessage.nonceLength));

  @override
  Future<MailSnapshot> load() async {
    if (!await _file.exists()) return const MailSnapshot();
    final bytes = await _file.readAsBytes();
    final key = await _getKey(create: false);
    try {
      final snapshot = await _open(bytes, key);
      _version = _stamp(bytes);
      return snapshot;
    } on Object {
      _key = null;
      throw const MailException(MailFailure.cache);
    }
  }

  @override
  Future<void> save(MailSnapshot snapshot) async {
    await _file.parent.create(recursive: true);
    final lock = await File('${_file.path}.lock').open(mode: FileMode.append);
    try {
      await lock.lock(FileLock.exclusive);
      final exists = await _file.exists();
      String? stamp;
      if (exists) {
        final current = await _file.open();
        try {
          stamp = _stamp(await current.read(EncryptedMessage.nonceLength));
        } finally {
          await current.close();
        }
      }
      if (stamp != _version) throw const MailException(MailFailure.storage);
      final bytes = await _seal(snapshot, await _getKey(create: !exists));
      final temp = File('${_file.path}.${base64Url.encode(_random(12))}');
      await temp.create(exclusive: true);
      try {
        await temp.writeAsBytes(bytes, flush: true);
        await temp.rename(_file.path);
        _version = _stamp(bytes);
      } finally {
        if (await temp.exists()) await temp.delete();
      }
    } finally {
      await lock.close();
    }
  }
}
