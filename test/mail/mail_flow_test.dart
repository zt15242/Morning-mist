import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:baocode/chat/chat_session.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/kernel_event.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/mail/mail_controller.dart';
import 'package:baocode/mail/mail_gateway.dart';
import 'package:baocode/mail/mail_graph.dart';
import 'package:baocode/mail/mail_investigator.dart';
import 'package:baocode/mail/mail_models.dart';
import 'package:baocode/mail/mail_store.dart';
import 'package:baocode/mail/mail_vault.dart';
import 'package:baocode/models/secret_store.dart';
import 'package:baocode/workspace/preference_store.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/material.dart' show Icons;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pinenacl/ed25519.dart';

class _IdleKernel extends Fake implements AgentKernel {
  _IdleKernel(this.descriptor);
  @override
  final KernelDescriptor descriptor;
  @override
  String get sessionId => 'manual-chat';
  @override
  Stream<KernelEvent> get events => const Stream.empty();
  @override
  KernelHealth get health => KernelHealth.ready;
  @override
  Future<void> get stopped async {}
  @override
  void cancel() {}
  @override
  void dispose() {}
  @override
  void send(KernelTurn turn) => fail('Mail must not run the ordinary agent');
}

Future<void> _until(
  MailController controller,
  bool Function() predicate,
) async {
  final done = Completer<void>();
  void check() {
    if (!done.isCompleted && predicate()) done.complete();
  }

  controller.addListener(check);
  try {
    check();
    await done.future.timeout(const Duration(seconds: 8));
  } finally {
    controller.removeListener(check);
  }
}

void main() {
  test('Graph delta to a signed, read-only project investigation survives restart and replay', () async {
    final temp = await Directory.systemTemp.createTemp('mail-flow-');
    addTearDown(() => temp.delete(recursive: true));
    final project = (Directory(p.join(temp.path, 'sample'))..createSync()).path;
    final source = File('$project/lib/cart.dart')..createSync(recursive: true);
    const original = 'int pick(List<int> values) {\n  return values[3];\n}\n';
    await source.writeAsString(original);
    final prefs = MemoryPreferenceStore();
    final secrets = MailVault(store: MemorySecretStore());
    late final KernelDescriptor ordinary;
    ordinary = KernelDescriptor(
      id: 'ordinary',
      label: 'Ordinary',
      icon: Icons.chat,
      description: '',
      create: (_) => _IdleKernel(ordinary),
    );
    const recipient = 'inbox@example.test', sender = 'monitor@example.test';
    const subject = 'Alert: range check failed', event = 'cart:123';
    const content =
        'RangeError: out of range\n#0 pick (package:sample/cart.dart:2:8)';
    final now = DateTime.now().toUtc();
    final timestamp = now.millisecondsSinceEpoch ~/ 1000;
    final key = SigningKey.generate();
    final bytes = utf8.encode(
      jsonEncode([
        'BaoCode-Alert/1',
        recipient,
        sender,
        subject,
        timestamp,
        event,
        content,
      ]),
    );
    final signature = base64.encode(key.sign(bytes).signature.asTypedList);
    final signed =
        'BaoCode-Alert/1 $timestamp $event\n$content\nBaoCode-Signature: $signature';
    var page = 0;
    http.Response json(Object value) => http.Response.bytes(
      utf8.encode(jsonEncode(value)),
      200,
      headers: {'content-type': 'application/json'},
    );
    final batches = [
      ['historical'],
      ['tampered'],
      ['alert'],
      ['redelivery'],
    ];
    GraphInbox graph() => GraphInbox(
      now: () => now,
      browser: (_) async => (
        code: 'temporary-code',
        redirect: Uri.parse('http://localhost:5555/'),
      ),
      client: MockClient((request) async {
        if (request.url.host == 'login.microsoftonline.com') {
          return json({
            'token_type': 'Bearer',
            'access_token': 'temporary-access',
            'refresh_token': 'temporary-refresh',
            'expires_in': 3600,
          });
        }
        expect(request.method, 'GET');
        expect(request.url.host, 'graph.microsoft.com');
        if (request.url.path == '/v1.0/me') return json({'mail': recipient});
        if (request.url.path == '/v1.0/me/mailFolders') {
          return json({
            'value': [
              {
                'id': 'root-inbox',
                'displayName': 'Inbox',
                'childFolderCount': 0,
              },
            ],
          });
        }
        if (request.url.pathSegments.length == 4 &&
            request.url.pathSegments[2] == 'mailFolders') {
          return json({'id': 'root-${request.url.pathSegments.last}'});
        }
        final id = request.url.pathSegments.last;
        if (id == 'delta') {
          if (page > 0) {
            expect(request.url.queryParameters[r'$deltatoken'], '$page');
          }
          final ids = batches[page++];
          return json({
            'value': [
              for (final id in ids) {'id': id},
            ],
            '@odata.deltaLink':
                'https://graph.microsoft.com/v1.0/me/mailFolders/inbox/messages/delta?\$deltatoken=$page',
          });
        }
        final body = switch (id) {
          'historical' => 'Previous notification',
          'tampered' => signed.replaceFirst('cart.dart:2', 'cart.dart:3'),
          _ => signed,
        };
        return json({
          'id': id,
          'receivedDateTime': now.toIso8601String(),
          'subject': subject,
          'from': {
            'emailAddress': {'address': sender},
          },
          'body': {
            'contentType': 'text',
            'content': body.replaceAll('\n', '\r\n'),
          },
        });
      }),
    );
    late Workspace workspace;
    late MailController controller;
    Future<void> load() async {
      workspace = Workspace(
        kernels: [ordinary],
        preferences: prefs,
        drafts: MemoryPreferenceStore(),
      );
      await workspace.load();
      if (workspace.projects.every((p) => p.path != project)) {
        await workspace.openFolder(project);
      }
      controller = MailController(
        gateway: DesktopMailGateway(vault: secrets, graph: graph()),
        investigator: ProjectMailInvestigator(workspace, null),
        now: () => now.toLocal(),
        storage: MailStore(directory: '${temp.path}/profile', vault: secrets),
      );
      await controller.start();
    }

    void stop() {
      controller.dispose();
      workspace.dispose();
    }

    await load();
    addTearDown(stop);
    expect(
      await controller.connect(
        provider: MailProvider.microsoft,
        email: recipient,
        credential: '',
        clientId: '20000000-0000-4000-8000-000000000000',
        days: 30,
        intervalMinutes: 0,
      ),
      isTrue,
    );
    final account = controller.accounts.single.id;
    await _until(controller, () => !controller.syncing(account));
    expect(controller.errors, isEmpty);
    expect(controller.messages.single.id, 'historical');
    expect(
      await controller.saveRule(
        MailRule(
          id: '',
          name: 'Monitor',
          action: MailAction.investigate,
          accountId: account,
          project: project,
          subject: 'Alert:',
          sender: sender,
          enabled: true,
          verificationKey: base64.encode(key.verifyKey.asTypedList),
        ),
      ),
      isTrue,
    );
    final selected = workspace.current;
    final count = workspace.threads.length;
    await controller.sync();
    expect(controller.incidents.single.status, MailStatus.notified);
    expect(workspace.threads, hasLength(count));
    await controller.sync();
    await _until(
      controller,
      () => controller.incidents.any(
        (i) => i.status == MailStatus.pending || i.status == MailStatus.failed,
      ),
    );
    expect(controller.errors, isEmpty);
    final incident = controller.incidents.singleWhere(
      (i) => i.status == MailStatus.pending,
    );
    expect(incident.finding, contains('lib/cart.dart:2'));
    expect(incident.plan, isNotEmpty);
    expect(workspace.current, same(selected));
    expect(workspace.threads, hasLength(count + 1));
    expect(controller.messages.every((m) => !m.verified), isTrue);
    expect(await controller.openSession(incident), isTrue);
    expect(workspace.selected.session.readOnly, isTrue);
    expect(
      workspace.selected.session.send(const ComposerMessage(text: 'Implement')),
      isNull,
    );
    expect(await controller.confirm(incident.id), isTrue);
    expect(await source.readAsString(), original);
    stop();
    await load();
    await controller.sync();
    expect(page, 4);
    expect(controller.errors, isEmpty);
    expect(
      controller.incidents.where((i) => i.sessionId != null),
      hasLength(1),
    );
    final restored = controller.incidents.singleWhere(
      (i) => i.id == incident.id,
    );
    expect(restored.status, MailStatus.confirmed);
    expect(await controller.openSession(restored), isTrue);
    expect(workspace.selected.id, incident.sessionId);
    expect(workspace.selected.session.canSend, isFalse);
    expect(await source.readAsString(), original);
  }, skip: !Platform.isMacOS && !Platform.isLinux && !Platform.isWindows);
}
