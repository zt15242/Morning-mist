import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:baocode/mail/mail_controller.dart';
import 'package:baocode/mail/mail_models.dart';
import 'package:baocode/mail/mail_store.dart';
import 'package:baocode/mail/mail_vault.dart';
import 'package:flutter_test/flutter_test.dart';

class _Storage implements MailStorage {
  MailSnapshot snapshot = const MailSnapshot();
  bool writable = true;
  @override
  Future<MailSnapshot> load() async => snapshot;
  @override
  Future<void> save(MailSnapshot value) async {
    if (!writable) throw const MailException(MailFailure.storage);
    snapshot = value;
  }
}

class _Keys implements MailVault {
  final entries = <String, String>{};
  @override
  Future<String?> read(String id) async => entries[id];
  @override
  Future<void> write(String id, String value) async {
    entries[id] = value;
  }

  @override
  Future<void> delete(String id) async {
    entries.remove(id);
  }
}

class _Inbox implements MailGateway {
  final calls = <MailAccount>[];
  final pages = <Future<MailPage> Function()>[];
  final removed = <String>[];
  @override
  Future<MailPage> sync(MailAccount a) {
    calls.add(a);
    return pages.removeAt(0)();
  }

  void page(
    String cursor,
    List<MailMessage> messages, {
    bool more = false,
    bool reset = false,
    List<String> deleted = const [],
  }) {
    pages.add(
      () async => MailPage(
        cursor: cursor,
        messages: messages,
        more: more,
        reset: reset,
        removedIds: deleted,
      ),
    );
  }

  @override
  Future<MailAccount> connect({
    required MailProvider provider,
    required String email,
    required String credential,
    required String clientId,
  }) async => MailAccount(id: 'a', provider: provider, email: email);
  @override
  Future<void> disconnect(MailAccount a) async {
    removed.add(a.id);
  }

  @override
  void dispose() {}
}

class _Folders extends _Inbox implements MailFolderGateway {
  List<MailFolder> folders = const [
    MailFolder.primary,
    MailFolder(id: 'alerts', name: 'Ops / Alerts'),
    MailFolder(id: 'sent', name: 'Sent', incoming: false),
  ];
  final seen = <(String, String?)>[];
  bool failList = false;
  @override
  Future<List<MailFolder>> listFolders(MailAccount account) async {
    if (failList) throw const MailException(MailFailure.network);
    return folders;
  }

  @override
  Future<MailPage> sync(MailAccount a, {String folderId = 'inbox'}) {
    seen.add((folderId, a.cursor));
    return super.sync(a);
  }
}

class _Investigator implements MailInvestigator {
  final calls = <String>[];
  final opened = <String>[];
  final gates = <Completer<void>>[];
  @override
  final projects = {'/local/museum': 'Museum', '/other/museum': 'Museum'};
  @override
  Future<Map<String, String>> skills(String path) async => {'crm': 'CRM'};
  @override
  Future<MailResult> investigate(
    MailRule rule,
    MailMessage mail,
    bool Function() current,
  ) async {
    expect(current(), isTrue);
    calls.add(mail.key);
    if (gates.isNotEmpty) await gates.removeAt(0).future;
    return (
      finding: 'Nullable mapping',
      plan: 'Add a guard',
      sessionId: 'investigation-${mail.id}',
    );
  }

  @override
  Future<bool> openSession(String project, String sessionId) async {
    opened.add('$project:$sessionId');
    return true;
  }
}

void main() {
  final now = DateTime(2026, 12, 18, 11);
  final account = MailAccount(
    id: 'a',
    provider: MailProvider.qq,
    email: 'dev@example.invalid',
    intervalMinutes: 0,
    cursor: 'initial',
    lastSync: now.subtract(const Duration(hours: 1)),
  );
  MailMessage message(
    String id, {
    bool verified = true,
    String subject = 'Order sync failure',
    String sender = 'alert@example.invalid',
    String accountId = 'a',
    int minutes = 1,
  }) => MailMessage(
    id: id,
    accountId: accountId,
    sender: sender,
    subject: subject,
    body: 'Production issue. Confidential demo content.',
    received: now.subtract(Duration(minutes: minutes)),
    verified: verified,
  );
  const rule = MailRule(
    id: 'r',
    name: 'Order',
    action: MailAction.investigate,
    accountId: 'a',
    sender: 'alert@example.invalid',
    subject: 'sync',
    body: 'production',
    exclude: 'resolved',
    project: '/local/museum',
    skill: 'crm',
    enabled: true,
    dailyLimit: 2,
  );
  late _Storage memory;
  late _Inbox inbox;
  late _Investigator investigator;
  late MailController controller;
  MailController init() => MailController(
    gateway: inbox,
    investigator: investigator,
    storage: memory,
    now: () => now,
  );
  setUp(() {
    memory = _Storage()
      ..snapshot = MailSnapshot(accounts: [account], rules: [rule]);
    inbox = _Inbox();
    investigator = _Investigator();
    controller = init();
  });
  tearDown(() => controller.dispose());
  test('folder baselines, restart, duplicate UIDs, loss of listing and per-folder removals', () async {
    final server = _Folders();
    inbox = server;
    controller.dispose();
    controller = init();
    memory.snapshot = memory.snapshot.copyWith(
      accounts: [account.copyWith(reset: true)],
      rules: [
        const MailRule(
          id: 'n',
          name: 'Notify',
          action: MailAction.notify,
          enabled: true,
        ),
      ],
    );
    await controller.start();
    server.page('i1', [message('same')]);
    server.page('a1', [message('same')], more: true);
    server.pages.add(
      () async => throw const MailException(MailFailure.network),
    );
    server.page('s1', [message('same')]);
    await controller.sync();
    expect(controller.messages.map((m) => m.key).toSet(), hasLength(3));
    expect(controller.unreadCount, 2);
    expect(controller.incidents, isEmpty);
    expect(controller.errors['a'], MailFailure.network);
    controller.dispose();
    controller = init();
    await controller.start();
    server.seen.clear();
    server.page('i2', []);
    server.page('a2', [message('old')]);
    server.page('s2', [message('new')]);
    await controller.sync();
    expect(server.seen, [('inbox', 'i1'), ('alerts', 'a1'), ('sent', 's1')]);
    expect(controller.incidents, isEmpty);
    server.failList = true;
    server.page('i3', [], deleted: ['same']);
    server.page('a3', [message('new')]);
    server.page('s3', []);
    await controller.sync();
    expect(controller.messages.where((m) => m.id == 'same'), hasLength(2));
    expect(
      controller.incidents.single.messageKeys.single,
      message('new').copyWith(folderId: 'alerts').key,
    );
    server.failList = false;
    server.folders = [MailFolder.primary, server.folders[1]];
    server.page('i4', []);
    server.page('a4', []);
    await controller.sync();
    expect(controller.messages.every((m) => m.folderId == 'alerts'), isTrue);
    expect(controller.accounts.single.folders, hasLength(2));
    expect(controller.errors, isEmpty);
  });

  test(
    'resumed progress counts saved mail and clears on a failed page',
    () async {
      memory.snapshot = memory.snapshot.copyWith(
        accounts: [account.copyWith(reset: true).copyWith(cursor: 'saved')],
        messages: [
          message('1'),
          message('2', accountId: 'other'),
        ],
      );
      final last = Completer<MailPage>();
      final waiting = Completer<void>();
      inbox.pages.add(
        () async => MailPage(
          cursor: 'next',
          messages: [message('3')],
          progress: (processed: 2, remaining: 5),
          more: true,
        ),
      );
      inbox.pages.add(() {
        waiting.complete();
        return last.future;
      });
      await controller.start();
      final sync = controller.sync();
      await waiting.future;
      expect(controller.progress('a'), (done: 3, remaining: 5));
      last.completeError(const MailException(MailFailure.network));
      await sync;
      expect(controller.progress('a'), isNull);
      expect(controller.errors['a'], MailFailure.network);
      inbox.page('done', [message('4')]);
      await controller.sync();
      expect(inbox.calls.last.cursor, 'next');
      expect(controller.progress('a'), isNull);
      expect(controller.errors, isEmpty);
    },
  );

  test('baseline and reset pagination survive restarts without backfilling investigations', () async {
    memory.snapshot = memory.snapshot.copyWith(
      accounts: [account.copyWith(reset: true)],
    );
    inbox.page('first', [message('1')], more: true);
    inbox.pages.add(() async => throw const MailException(MailFailure.network));
    await controller.start();
    await controller.sync();
    expect(controller.errors['a'], MailFailure.network);
    expect(memory.snapshot.accounts.single.lastSync, isNull);
    controller.dispose();
    controller = init();
    await controller.start();
    inbox.page('second', [message('2')]);
    await controller.sync();
    expect(inbox.calls.last.cursor, 'first');
    expect(controller.incidents, isEmpty);
    inbox.page('reset', [message('3')], reset: true, more: true);
    inbox.page('last', [message('4')]);
    await controller.sync();
    expect(controller.messages.map((m) => m.id), unorderedEquals(['3', '4']));
    expect(investigator.calls, isEmpty);
    expect(controller.incidents, isEmpty);
  });

  test('duplicate deliveries and merged alerts create one proposal; confirmation never executes', () async {
    await controller.start();
    final gate = Completer<void>();
    investigator.gates.add(gate);
    inbox.page('1', [message('new', minutes: 5), message('new', minutes: 5)]);
    await controller.sync();
    await pumpEventQueue();
    final m = controller.messages.single;
    expect(await controller.mark(m, unread: false, starred: true), isTrue);
    inbox.page('2', [message('new', minutes: 5), message('again')]);
    await controller.sync();
    expect(controller.incidents.single.messageKeys, ['a:new', 'a:again']);
    expect(controller.unreadCount, 1);
    expect(controller.messages.last.starred, isTrue);
    expect(controller.incidents.single.status, MailStatus.investigating);
    gate.complete();
    await pumpEventQueue();
    final incident = controller.incidents.single;
    expect(incident.status, MailStatus.pending);
    expect(incident.plan, 'Add a guard');
    expect(await controller.openSession(incident), isTrue);
    expect(investigator.opened, ['/local/museum:investigation-new']);
    expect(await controller.confirm(incident.id), isTrue);
    expect(await controller.confirm(incident.id), isFalse);
    expect(controller.incidents.single.status, MailStatus.confirmed);
    expect(investigator.calls, ['a:new']);
    controller.dispose();
    controller = init();
    await controller.start();
    inbox.page('3', [message('again')]);
    await controller.sync();
    expect(controller.incidents.single.status, MailStatus.confirmed);
    expect(investigator.calls, ['a:new']);
  });

  test('unverified mail, exclusion, address and daily limit cannot start extra work', () async {
    await controller.start();
    inbox.page('1', [
      message('unknown', verified: false),
      message('ignored', subject: 'sync resolved'),
      message('forged', sender: 'other@example.invalid'),
      for (var i = 0; i < 3; i++) message('alert$i', subject: 'sync #$i'),
    ]);
    await controller.sync();
    await pumpEventQueue();
    expect(controller.messages, hasLength(6));
    expect(controller.incidents, hasLength(4));
    expect(
      controller.incidents.where((i) => i.status == MailStatus.notified),
      hasLength(2),
    );
    expect(investigator.calls, hasLength(2));
    expect(investigator.calls, isNot(contains('a:unknown')));
    final untrusted = controller.messages.singleWhere((m) => m.id == 'unknown');
    expect(
      await controller.investigate(untrusted, project: '/not-a-project'),
      isNull,
    );
    final run = await controller.investigate(
      untrusted,
      project: '/local/museum',
    );
    expect(run?.sessionId, 'investigation-unknown');
    expect(await controller.openSession(run!), isTrue);
    expect(investigator.opened, ['/local/museum:investigation-unknown']);
    expect(investigator.calls.last, 'a:unknown');
  });

  test(
    'disabling a rule cancels queued investigations and discards a late result',
    () async {
      final gate = Completer<void>();
      investigator.gates.add(gate);
      await controller.start();
      inbox.page('cursor', [
        message('1'),
        message('2', subject: 'sync delayed'),
      ]);
      await controller.sync();
      await pumpEventQueue();
      expect(investigator.calls, hasLength(1));
      expect(await controller.enableRule('r', false), isTrue);
      gate.complete();
      await pumpEventQueue();
      expect(investigator.calls, hasLength(1));
      expect(
        controller.incidents.every(
          (i) => i.status == MailStatus.failed && i.sessionId == null,
        ),
        isTrue,
      );
    },
  );

  test('failure to commit or a foreign page does not advance cursor or launch a job', () async {
    await controller.start();
    memory.writable = false;
    inbox.page('lost', [message('1')]);
    await controller.sync();
    expect(controller.errors['a'], MailFailure.storage);
    expect(controller.accounts.single.cursor, 'initial');
    memory.writable = true;
    inbox.page('wrong', [message('1', accountId: 'b')]);
    await controller.sync();
    expect(inbox.calls.last.cursor, 'initial');
    expect(controller.errors['a'], MailFailure.invalidResponse);
    expect(controller.messages, isEmpty);
    expect(investigator.calls, isEmpty);
  });

  test('manual refresh joins no second fetch; removed account cannot return from a late page', () async {
    final request = Completer<MailPage>();
    inbox.pages.add(() => request.future);
    await controller.start();
    final sync = controller.sync();
    await controller.sync();
    expect(inbox.calls, hasLength(1));
    expect(controller.syncing('a'), isTrue);
    expect(await controller.disconnect('a'), isTrue);
    request.complete(MailPage(cursor: 'stale', messages: [message('1')]));
    await sync;
    expect(inbox.removed, ['a']);
    expect(controller.accounts, isEmpty);
    expect(controller.rules, isEmpty);
    expect(controller.messages, isEmpty);
    expect(controller.incidents, isEmpty);
    expect(investigator.calls, isEmpty);
  });

  test('large encrypted inbox survives missing and incorrect keys then reloads without reconnecting', () async {
    final dir = await Directory.systemTemp.createTemp('mail-reload-');
    addTearDown(() => dir.delete(recursive: true));
    final keys = _Keys();
    MailStore store() => MailStore(directory: dir.path, vault: keys);
    final large = '模拟邮件' * 1000;
    await store().save(
      memory.snapshot.copyWith(
        messages: [for (var i = 0; i < 420; i++) message('$i', subject: large)],
      ),
    );
    final file = File('${dir.path}/mail/inbox.bin');
    final stamp = await file.lastModified();
    final original = keys.entries.entries.single;
    keys.entries.clear();
    final mail = MailController(
      gateway: inbox,
      investigator: investigator,
      storage: store(),
    );
    addTearDown(mail.dispose);
    await mail.start();
    expect(mail.loadFailed, isTrue);
    expect(mail.error, MailFailure.vault);
    expect(keys.entries, isEmpty);
    keys.entries[original.key] = base64.encode(List.filled(32, 0));
    await mail.start();
    expect(mail.error, MailFailure.cache);
    expect(mail.accounts, isEmpty);
    keys.entries[original.key] = original.value;
    final reload = mail.start();
    expect(mail.loading, isTrue);
    expect(mail.start(), same(reload));
    await reload;
    expect(mail.loadFailed, isFalse);
    expect(mail.error, isNull);
    expect(mail.messages, hasLength(420));
    expect(mail.accounts.single.cursor, 'initial');
    expect(await file.lastModified(), stamp);
    expect(inbox.calls, isEmpty);
  });

  test('encrypted snapshot round trips, rejects stale writers and never replaces a corrupt inbox', () async {
    final dir = await Directory.systemTemp.createTemp('mail-cache-');
    addTearDown(() => dir.delete(recursive: true));
    final keys = _Keys();
    MailStore store() => MailStore(directory: dir.path, vault: keys);
    final writer = store();
    expect((await writer.load()).messages, isEmpty);
    expect(keys.entries, isEmpty);
    final snapshot = memory.snapshot.copyWith(
      messages: [message('new')],
      incidents: [
        MailIncident(
          id: 'event',
          messageKeys: ['a:new'],
          rule: rule,
          created: now,
          status: MailStatus.pending,
          plan: 'proposed change',
          sessionId: 'new-thread',
        ),
      ],
    );
    await writer.save(snapshot);
    final file = File('${dir.path}/mail/inbox.bin');
    final bytes = await file.readAsBytes();
    expect(latin1.decode(bytes), isNot(contains('Confidential demo')));
    final reader = store();
    final read = await reader.load();
    expect(read.messages.single.body, snapshot.messages.single.body);
    expect(read.incidents.single.plan, 'proposed change');
    expect(read.rules.single.skill, 'crm');
    expect(read.accounts.single.cursor, 'initial');
    await writer.save(snapshot.copyWith(messages: []));
    await expectLater(reader.save(snapshot), throwsA(isA<MailException>()));
    bytes.last ^= 1;
    await file.writeAsBytes(bytes);
    await expectLater(store().load(), throwsA(anything));
    expect(await file.readAsBytes(), bytes);
  });
}
