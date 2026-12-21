import 'dart:convert';

import 'package:baocode/l10n/l10n.dart';
import 'package:baocode/mail/mail_center.dart';
import 'package:baocode/chat/widgets/markdown_view.dart';
import 'package:baocode/mail/mail_controller.dart';
import 'package:baocode/mail/mail_models.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _a = MailAccount(
  id: 'a',
  provider: MailProvider.qq,
  email: 'a@example.test',
);
const _b = MailAccount(
  id: 'b',
  provider: MailProvider.tencent,
  email: 'b@example.test',
);
const _rule = MailRule(
  id: 'r',
  name: 'Check queue',
  action: MailAction.investigate,
  accountId: 'a',
  sender: 'sender@example.test',
  subject: 'delay',
  project: '/work/a',
  dailyLimit: 3,
);

MailMessage _mail(
  String account, {
  String subject = 'Queue delay',
  bool verified = false,
}) => MailMessage(
  id: 'same-id',
  accountId: account,
  sender: 'sender@example.test',
  subject: subject,
  name: 'Sender',
  body: '<img src="https://example.test/$account">',
  attachments: ['$account.sh'],
  received: DateTime(2026, 11, 1, 9),
  verified: verified,
);

MailIncident _incident({MailStatus status = MailStatus.pending}) =>
    MailIncident(
      id: 'run',
      messageKeys: ['a:same-id'],
      rule: _rule,
      created: DateTime(2026, 11, 1, 10),
      status: status,
      finding: 'Evidence from queue',
      plan: status == MailStatus.failed || status == MailStatus.notified
          ? ''
          : 'Proposed change',
      sessionId: 'session',
    );

class _Controller extends ChangeNotifier implements MailController {
  @override
  List<MailAccount> accounts = [_a];
  @override
  List<MailMessage> messages = [];
  @override
  List<MailIncident> incidents = [];
  @override
  List<MailRule> rules = [];
  @override
  Map<String, String> projects = {'/work/a': 'Alpha'};
  @override
  Map<String, MailFailure> errors = {};
  @override
  MailFailure? error;
  @override
  bool get loading => false;
  @override
  bool loadFailed = false;
  @override
  Future<void> start() async {
    calls.add('reload');
    loadFailed = false;
    error = null;
    accounts = [_a];
    notifyListeners();
  }

  @override
  bool get connecting => false;
  final counts = <String, ({int done, int? remaining})>{};
  void updateCounts(Map<String, ({int done, int? remaining})> next) {
    counts
      ..clear()
      ..addAll(next);
    notifyListeners();
  }

  @override
  ({int done, int? remaining})? progress(String accountId) => counts[accountId];
  @override
  bool syncing(String accountId) => counts.containsKey(accountId);
  @override
  ({String name, int index, int count})? folderProgress(String id) => null;
  @override
  int get unreadCount => messages.where((m) => m.unread).length;
  final availableSkills = {'triage': 'Queue triage'};
  @override
  Future<Map<String, String>> skills(String path) async =>
      Map.of(availableSkills);

  bool get hasListenersForTest => hasListeners;
  final calls = <String>[];
  bool canOpen = false;
  MailRule? saved;

  @override
  Future<bool> connect({
    required MailProvider provider,
    required String email,
    required String credential,
    required String clientId,
    required int days,
    required int intervalMinutes,
  }) async {
    calls.add('$provider|$email|$credential|$clientId|$days|$intervalMinutes');
    return error == null;
  }

  @override
  Future<bool> updateAccount(MailAccount account) async {
    accounts = [account];
    notifyListeners();
    return true;
  }

  @override
  Future<bool> disconnect(String accountId) async {
    calls.add('disconnect:$accountId');
    accounts = [];
    notifyListeners();
    return true;
  }

  @override
  Future<bool> mark(MailMessage message, {bool? unread, bool? starred}) async {
    calls.add('mark:${message.key}');
    messages = [
      for (final m in messages)
        if (m.key == message.key)
          m.copyWith(unread: unread, starred: starred)
        else
          m,
    ];
    notifyListeners();
    return true;
  }

  @override
  Future<bool> saveRule(MailRule rule) async {
    saved = rule;
    return true;
  }

  @override
  Future<bool> enableRule(String id, bool enabled) async {
    calls.add('enable:$id:$enabled');
    return true;
  }

  @override
  Future<MailIncident?> investigate(
    MailMessage message, {
    required String project,
    String? skill,
  }) async {
    calls.add('investigate:${message.key}:$project:$skill');
    return _incident();
  }

  @override
  Future<bool> confirm(String incidentId) async {
    calls.add('confirm:$incidentId');
    incidents = [_incident(status: MailStatus.confirmed)];
    notifyListeners();
    return true;
  }

  @override
  Future<bool> defer(String incidentId) async {
    calls.add('defer:$incidentId');
    incidents = [_incident(status: MailStatus.deferred)];
    notifyListeners();
    return true;
  }

  @override
  Future<bool> openSession(MailIncident incident) async {
    calls.add('open:${incident.id}');
    return canOpen;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<void> _mount(
  WidgetTester tester,
  _Controller controller, {
  double width = 1280,
  String language = 'en',
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = Size(width, 960);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetPhysicalSize);
  await tester.pumpWidget(
    MaterialApp(
      locale: Locale(language),
      supportedLocales: AppLocalizations.supportedLocales,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      home: Scaffold(
        body: MailCenter(
          controller: controller,
          onClose: () => controller.calls.add('closed'),
          onSessionOpened: () => controller.calls.add('opened'),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Finder _selectable(String value) =>
    find.byWidgetPredicate((w) => w is SelectableText && w.data == value);

void main() {
  testWidgets(
    'only the latest successful proposal appears and its Markdown renders',
    (tester) async {
      final old = _incident();
      final newest = MailIncident(
        id: 'latest',
        messageKeys: old.messageKeys,
        rule: old.rule,
        created: old.created.add(const Duration(minutes: 1)),
        status: MailStatus.pending,
        finding: '### Findings\n\n**Check** `Example.cls`',
        plan: '### Tests\n\n1. **Repeat**',
        sessionId: 'session-2',
      );
      final failed = MailIncident(
        id: 'failed',
        messageKeys: old.messageKeys,
        rule: old.rule,
        created: old.created.add(const Duration(minutes: 2)),
        status: MailStatus.failed,
      );
      final c = _Controller()
        ..messages = [_mail('a')]
        ..incidents = [failed, newest, old];
      expect(pendingProposals(c.incidents).single, same(newest));
      await _mount(tester, c);
      await _tap(tester, find.text('Pending').first);
      expect(find.byType(MarkdownView), findsOneWidget);
      expect(find.text('Evidence from queue'), findsNothing);
      await _tap(tester, find.text('Review proposal'));
      expect(
        find.byWidgetPredicate(
          (w) => w is MarkdownView && w.data == newest.plan,
        ),
        findsOneWidget,
      );
      expect(c.incidents, hasLength(3));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'nested folder selection isolates same IDs and follows removed folders',
    (tester) async {
      const folders = [
        MailFolder.primary,
        MailFolder(id: 'ops', name: '监控 / 告警'),
      ];
      final c = _Controller()
        ..accounts = [
          _a.copyWith(folders: folders),
          _b.copyWith(folders: folders),
        ]
        ..messages = [
          _mail('a', subject: 'Primary'),
          _mail('a', subject: 'Only A').copyWith(folderId: 'ops'),
          _mail('b', subject: 'Only B').copyWith(folderId: 'ops'),
        ];
      await _mount(tester, c, language: 'zh', width: 390);
      expect(find.text('Primary'), findsOneWidget);
      expect(find.text('Only A'), findsNothing);
      await _tap(tester, find.byTooltip('选择邮件分组'));
      expect(find.text('监控 / 告警'), findsNWidgets(2));
      await _tap(tester, find.text('监控 / 告警').first);
      expect(find.text('Only A'), findsOneWidget);
      expect(find.text('Only B'), findsNothing);
      expect(find.text('Primary'), findsNothing);
      c.accounts = [_a, _b];
      c.updateCounts({});
      await tester.pumpAndSettle();
      expect(find.text('Primary'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'failed startup offers reload instead of asking for credentials',
    (tester) async {
      final c = _Controller()
        ..accounts = []
        ..loadFailed = true
        ..error = MailFailure.vault;
      await _mount(tester, c, language: 'zh', width: 390);
      expect(find.textContaining('缓存密钥'), findsOneWidget);
      expect(find.text('腾讯企业邮箱'), findsNothing);
      expect(find.byTooltip('邮箱管理'), findsNothing);
      await _tap(tester, find.text('重新加载'));
      expect(c.calls, ['reload']);
      expect(find.text('重新加载'), findsNothing);
      expect(find.byTooltip('邮箱管理'), findsOneWidget);
    },
  );

  testWidgets(
    'sync counts fit a narrow header and unknown totals stay indeterminate',
    (tester) async {
      final c = _Controller()..accounts = [_a, _b];
      await _mount(tester, c, language: 'zh');
      c.updateCounts({'a': (done: 1344, remaining: 256)});
      await tester.pump();
      final bar = find.byType(LinearProgressIndicator);
      expect(find.text('同步中 1344 / 1600 封 · 剩余 256 封'), findsOneWidget);
      expect(find.text('84%'), findsOneWidget);
      expect(tester.widget<LinearProgressIndicator>(bar).value, .84);
      tester.view.physicalSize = const Size(390, 850);
      await tester.pump();
      expect(find.text('84%'), findsOneWidget);
      expect(tester.takeException(), isNull);
      c.updateCounts({
        'a': (done: 1344, remaining: 256),
        'b': (done: 16, remaining: null),
      });
      await tester.pump();
      expect(find.text('同步中 · 已处理 1360 封'), findsOneWidget);
      expect(tester.widget<LinearProgressIndicator>(bar).value, isNull);
      c.updateCounts({});
      await tester.pumpAndSettle();
      expect(bar, findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Microsoft OAuth requires email and public client ID, never a secret',
    (tester) async {
      final c = _Controller()..accounts = [];
      await _mount(tester, c);
      await _tap(tester, find.text('Microsoft 365 / Outlook'));
      for (final scope in [
        'http://localhost',
        'Mail.Read',
        'User.Read',
        'offline_access',
      ]) {
        expect(find.textContaining(scope), findsOneWidget);
      }
      expect(find.byType(TextField), findsNWidgets(2));
      expect(
        tester
            .widgetList<TextField>(find.byType(TextField))
            .any((f) => f.obscureText),
        isFalse,
      );
      await _tap(tester, find.text('Authorize in browser'));
      expect(c.calls, isEmpty);
      await tester.enterText(find.byType(TextField).first, 'client-id');
      await _tap(tester, find.text('Authorize in browser'));
      expect(c.calls, isEmpty);
      expect(find.text('Enter a valid email address.'), findsOneWidget);
      await tester.enterText(
        find.byType(TextField).last,
        ' user@example.test ',
      );
      await _tap(tester, find.text('Authorize in browser'));
      expect(c.calls, [
        'MailProvider.microsoft|user@example.test||client-id|30|5',
      ]);
    },
  );

  testWidgets(
    'QQ code stays obscured and a failed connection keeps the dialog open',
    (tester) async {
      final c = _Controller()..accounts = [];
      await _mount(tester, c, language: 'zh', width: 375);
      await _tap(tester, find.text('QQ 邮箱'));
      expect(
        tester.widget<TextField>(find.byType(TextField).last).obscureText,
        isTrue,
      );
      await tester.enterText(find.byType(TextField).first, _a.email);
      await tester.enterText(find.byType(TextField).last, 'test-code');
      c.error = MailFailure.credentials;
      await _tap(tester, find.text('连接邮箱'));
      expect(c.calls, ['MailProvider.qq|a@example.test|test-code||30|5']);
      expect(find.textContaining('授权失败'), findsOneWidget);
      expect(find.text('连接邮箱'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'account changes stay live, disconnect requires explicit consent',
    (tester) async {
      final c = _Controller();
      await _mount(tester, c);
      await _tap(tester, find.text('Manage accounts'));
      await _tap(tester, find.text('Pause sync'));
      expect(c.accounts.single.enabled, isFalse);
      await _tap(tester, find.text('Resume sync'));
      expect(c.accounts.single.enabled, isTrue);
      await _tap(tester, find.byTooltip('Remove account'));
      await _tap(tester, find.text('Cancel'));
      expect(c.calls, isEmpty);
      await _tap(tester, find.byTooltip('Remove account'));
      await _tap(tester, find.text('Remove account'));
      expect(c.calls, ['disconnect:a']);
    },
  );

  testWidgets(
    'same message ids stay isolated across accounts; text and attachment are inert',
    (tester) async {
      final c = _Controller()
        ..accounts = [_a, _b]
        ..messages = [_mail('a'), _mail('b', subject: 'Second')];
      await _mount(tester, c);
      await _tap(tester, find.text('All accounts'));
      await _tap(tester, find.text(_b.email).last);
      expect(_selectable(c.messages.last.body), findsOneWidget);
      expect(find.text('Queue delay'), findsNothing);
      await _tap(tester, find.text('b.sh'));
      expect(c.calls, isEmpty);
      await _tap(tester, find.byTooltip('Star'));
      await _tap(tester, find.byTooltip('Mark read'));
      expect(c.messages.first.unread, isTrue);
      expect(c.messages.first.starred, isFalse);
      expect(c.messages.last.unread, isFalse);
      expect(c.messages.last.starred, isTrue);
      await tester.enterText(find.byType(TextField), 'nonexistent');
      await tester.pumpAndSettle();
      expect(find.text('No matching mail'), findsOneWidget);
      await _tap(tester, find.text('Clear filters'));
      expect(find.text('Second'), findsOneWidget);
    },
  );

  testWidgets(
    'narrow reader respects unread filter, back and keyboard search',
    (tester) async {
      final c = _Controller()
        ..messages = [
          _mail('a'),
          _mail('b', subject: 'Already read').copyWith(unread: false),
        ]
        ..accounts = [_a, _b];
      await _mount(tester, c, width: 375);
      await _tap(tester, find.byTooltip('Filter mail'));
      final menuItem = find.ancestor(
        of: find.text('Unread'),
        matching: find.byWidgetPredicate((w) => w is CheckedPopupMenuItem),
      );
      await _tap(tester, menuItem);
      expect(find.text('Already read'), findsNothing);
      await _tap(tester, find.text('Queue delay'));
      expect(c.calls, isEmpty);
      expect(_selectable(c.messages.first.body), findsOneWidget);
      await _tap(tester, find.byTooltip('Back to messages'));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(find.byType(TextField)).focusNode!.hasFocus,
        isTrue,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'one click opens the new investigation for unsigned mail with the selected skill',
    (tester) async {
      final c = _Controller()
        ..messages = [_mail('a')]
        ..canOpen = true;
      await _mount(tester, c);
      await _tap(tester, find.text('Investigate in project'));
      expect(find.textContaining('email subject, body'), findsOneWidget);
      await _tap(tester, find.text('Choose project').first);
      await _tap(tester, find.text('Alpha · /work/a').last);
      await _tap(
        tester,
        find.text('No skill, use default investigation').first,
      );
      await _tap(tester, find.text('Queue triage').last);
      await _tap(tester, find.text('Start investigation'));
      expect(find.text('Investigate anyway'), findsNothing);
      expect(find.text('New read-only investigation'), findsNothing);
      expect(c.calls, [
        'investigate:a:same-id:/work/a:triage',
        'open:run',
        'opened',
      ]);
    },
  );

  testWidgets(
    'refresh discovers newly installed skills without closing the investigation',
    (tester) async {
      final c = _Controller()
        ..messages = [_mail('a')]
        ..canOpen = true;
      c.availableSkills.clear();
      await _mount(tester, c);
      await _tap(tester, find.text('Investigate in project'));
      await _tap(tester, find.text('Choose project').first);
      await _tap(tester, find.text('Alpha · /work/a').last);
      expect(find.textContaining('No available skills'), findsOneWidget);
      c.availableSkills['project:apex'] = 'Apex';
      await _tap(tester, find.byTooltip('Refresh skills'));
      await _tap(
        tester,
        find.text('No skill, use default investigation').first,
      );
      await _tap(tester, find.text('Apex').last);
      await _tap(tester, find.text('Start investigation'));
      expect(c.calls.first, 'investigate:a:same-id:/work/a:project:apex');
    },
  );

  testWidgets('a failed session switch does not dismiss the mail center', (
    tester,
  ) async {
    final c = _Controller()..messages = [_mail('a')];
    await _mount(tester, c);
    await _tap(tester, find.text('Investigate in project'));
    await _tap(tester, find.text('Choose project').first);
    await _tap(tester, find.text('Alpha · /work/a').last);
    await _tap(tester, find.text('Start investigation'));
    expect(c.calls, ['investigate:a:same-id:/work/a:null', 'open:run']);
    expect(find.text('New read-only investigation'), findsOneWidget);
  });

  testWidgets(
    'rule preview stays local; enabling discloses the daily limit and requires consent',
    (tester) async {
      final c = _Controller()
        ..rules = [_rule]
        ..messages = [_mail('a'), _mail('b')];
      await _mount(tester, c);
      await _tap(tester, find.text('Rules'));
      await _tap(tester, find.text('Edit rule'));
      await _tap(tester, find.text('Test match'));
      expect(find.text('Matching messages: 1'), findsOneWidget);
      expect(
        find.textContaining('Unverified sender, notify only'),
        findsOneWidget,
      );
      expect(c.saved, isNull);
      expect(c.calls, isEmpty);
      await _tap(tester, find.text('Enable on save for new mail only'));
      await _tap(tester, find.text('Save rule'));
      expect(c.saved, isNull);
      expect(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.textContaining('3 automatic runs per day'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.textContaining('No external model calls'),
        ),
        findsOneWidget,
      );
      await _tap(tester, find.text('Enable rule'));
      expect(c.saved?.enabled, isTrue);
      expect(c.saved?.dailyLimit, 3);
      expect(c.saved?.project, '/work/a');
      await _tap(tester, find.byType(Switch));
      expect(c.calls, isEmpty);
      await _tap(tester, find.text('Cancel'));
      expect(c.calls, isEmpty);
    },
  );

  testWidgets(
    'summary rejects malformed keys and preserves the public key without trusting unsigned mail',
    (tester) async {
      final publicKey = base64Encode([0x58, ...List.filled(31, 0x66)]);
      final rule = MailRule(
        id: 'summary',
        name: 'Queue summary',
        sender: 'sender@example.test',
        verificationKey: publicKey,
        action: MailAction.summary,
      );
      final c = _Controller()
        ..rules = [rule]
        ..messages = [_mail('a')];
      await _mount(tester, c);
      await _tap(tester, find.text('Rules'));
      expect(find.text(publicKey), findsNothing);
      await _tap(tester, find.text('Edit rule'));
      expect(find.textContaining('local excerpts'), findsOneWidget);
      final key = find.byKey(const ValueKey('mail-alert-public-key'));
      expect(find.text(publicKey), findsOneWidget);
      await tester.enterText(key, 'invalid');
      await _tap(tester, find.text('Save rule'));
      expect(find.textContaining('Enter a valid Base64'), findsOneWidget);
      expect(c.saved, isNull);
      await tester.enterText(key, publicKey);
      await _tap(tester, find.text('Test match'));
      expect(find.text('Unverified sender, notify only'), findsOneWidget);
      expect(c.messages.single.verified, isFalse);
      await _tap(tester, find.text('Save rule'));
      expect(c.saved?.verificationKey, publicKey);
      expect(c.saved?.project, isNull);
      expect(c.calls, isEmpty);
    },
  );

  testWidgets(
    'summary requires a sender, notification rules need no address or key',
    (tester) async {
      final c = _Controller()
        ..rules = [
          const MailRule(
            id: 's',
            name: 'Summary',
            action: MailAction.summary,
            subject: 'delay',
          ),
        ];
      await _mount(tester, c);
      await _tap(tester, find.text('Rules'));
      await _tap(tester, find.text('Edit rule'));
      await _tap(tester, find.text('Save rule'));
      expect(c.saved, isNull);
      expect(find.textContaining('Enter a sender'), findsOneWidget);
      await _tap(tester, find.text('Local summary').last);
      await _tap(tester, find.text('Notify only').last);
      expect(find.byKey(const ValueKey('mail-alert-public-key')), findsNothing);
      await _tap(tester, find.text('Save rule'));
      expect(c.saved?.action, MailAction.notify);
      expect(c.saved?.sender, isEmpty);
      expect(c.saved?.verificationKey, isEmpty);
    },
  );

  for (final status in [MailStatus.notified, MailStatus.failed]) {
    testWidgets('manual investigation remains available after ${status.name}', (
      tester,
    ) async {
      final c = _Controller()
        ..messages = [_mail('a')]
        ..incidents = [_incident(status: status)];
      await _mount(tester, c);
      await _tap(tester, find.text('Investigate in project'));
      expect(find.text('New read-only investigation'), findsOneWidget);
      expect(c.calls, isEmpty);
    });
  }

  for (final defer in [false, true]) {
    testWidgets(
      'pending decision: ${defer ? 'defer' : 'confirm'} updates only this run',
      (tester) async {
        final c = _Controller()
          ..messages = [_mail('a', verified: true)]
          ..incidents = [_incident()];
        await _mount(tester, c);
        await _tap(tester, find.text('Pending').first);
        await _tap(tester, find.text('Review proposal'));
        expect(find.text('Investigation findings'), findsOneWidget);
        expect(_selectable('Proposed change'), findsOneWidget);
        if (defer) {
          await _tap(tester, find.text('Defer'));
        } else {
          await _tap(tester, find.text('Confirm proposal…'));
          expect(c.calls, isEmpty);
          await _tap(tester, find.text('Confirm proposal'));
        }
        expect(c.calls, [defer ? 'defer:run' : 'confirm:run']);
        expect(find.text('No proposals to review'), findsOneWidget);
      },
    );
  }

  testWidgets(
    'run history returns to source; only a successful session open leaves mail',
    (tester) async {
      final c = _Controller()
        ..messages = [_mail('a')]
        ..incidents = [_incident()];
      await _mount(tester, c);
      await _tap(tester, find.text('Run history'));
      await _tap(tester, find.text('Queue delay'));
      await _tap(tester, find.text('Open project session'));
      expect(c.calls, isNot(contains('opened')));
      c.canOpen = true;
      await _tap(tester, find.text('Open project session'));
      expect(c.calls.last, 'opened');
      await tester.pumpWidget(const SizedBox());
      expect(c.hasListenersForTest, isFalse);
      c.dispose();
    },
  );
}
