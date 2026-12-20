import 'package:baocode/chat/chat_screen.dart';
import 'package:baocode/customize/customization_store.dart';
import 'package:baocode/customize/customizations.dart';
import 'package:baocode/customize/customize_view.dart';
import 'package:baocode/ide/ide_list.dart';
import 'package:baocode/l10n/l10n.dart';
import 'package:baocode/mail/mail_center.dart';
import 'package:baocode/main.dart';
import 'package:baocode/settings/app_locale.dart';
import 'package:baocode/sidebar/sidebar.dart';
import 'package:baocode/stash/stash_controller.dart';
import 'package:baocode/stash/stash_disk.dart';
import 'package:baocode/stash/stash_store.dart';
import 'package:baocode/stash/stash_view.dart';
import 'package:baocode/theme/codicons.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _EmptySkills extends CustomizationStore {
  _EmptySkills() : super(configDir: '/test/config', homeDir: '/test');

  @override
  Future<List<Customization>> list(
    CustomizationKind kind, {
    String? project,
  }) async => const [];
}

final _mac = TargetPlatformVariant.only(TargetPlatform.macOS);
Finder _nav(String label) =>
    find.descendant(of: find.byType(Sidebar), matching: find.text(label));

Future<void> _tap(WidgetTester tester, Finder target) async {
  await tester.tap(target);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
  await tester.pump();
}

void main() {
  testWidgets(
    'Mail shares the sidebar with Skills and Stash and preserves the conversation draft',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1400, 900);
      addTearDown(tester.view.reset);
      final workspace = Workspace.mock();
      final original = workspace.selected;
      original.session.draft.save(
        'unsent',
        const TextSelection.collapsed(offset: 6),
        const [],
      );
      final store = StashStore(MemoryStashDisk());
      await store.load();
      final previous = StashController.current;
      final stash = StashController.current = StashController(
        store: store,
        workspace: workspace,
      );
      addTearDown(() {
        StashController.current = previous;
        stash.dispose();
        store.dispose();
      });
      await tester.pumpWidget(
        BaoCodeApp(workspace: workspace, customizations: _EmptySkills()),
      );
      await tester.pump();
      final mail = _nav('Mail');
      final y = tester.getCenter(mail).dy;
      expect(y, greaterThan(tester.getCenter(_nav('Skills')).dy));
      expect(y, lessThan(tester.getCenter(_nav('Stash')).dy));
      await _tap(tester, mail);
      final center = find.byType(MailCenter);
      final controller = tester.widget<MailCenter>(center).controller;
      expect(find.byType(ChatScreen), findsNothing);
      expect(workspace.selected, same(original));
      await _tap(tester, _nav('Skills'));
      expect(find.byType(CustomizeView), findsOneWidget);
      expect(center, findsNothing);
      await _tap(tester, mail);
      await _tap(tester, _nav('Stash'));
      expect(find.byType(StashView), findsOneWidget);
      expect(center, findsNothing);
      await _tap(tester, mail);
      expect(tester.widget<MailCenter>(center).controller, same(controller));
      await _tap(tester, mail);
      expect(find.byType(ChatScreen), findsOneWidget);
      expect(workspace.selected, same(original));
      expect(original.session.draft.content, 'unsent');
      await _tap(tester, mail);
      await _tap(
        tester,
        find.descendant(
          of: find.byType(Sidebar),
          matching: find.textContaining('Rate limit per API key'),
        ),
      );
      expect(center, findsNothing);
      expect(find.byType(ChatScreen), findsOneWidget);
    },
    variant: _mac,
  );

  testWidgets(
    'Mail closes the narrow drawer and can reopen it from its own header',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(580, 850);
      addTearDown(tester.view.reset);
      final locale = AppLocale(
        storage: MemoryLocaleStorage(AppLocale.simplifiedChinese),
      );
      addTearDown(locale.dispose);
      await tester.pumpWidget(
        BaoCodeApp(workspace: Workspace.mock(), appLocale: locale),
      );
      await tester.pump();
      final toggle = find.byIcon(Codicons.layoutSidebarLeftOff);
      await _tap(tester, toggle);
      await _tap(tester, _nav('邮件'));
      final center = find.byType(MailCenter);
      expect(center, findsOneWidget);
      expect(find.byType(Sidebar), findsNothing);
      await _tap(tester, find.descendant(of: center, matching: toggle));
      await _tap(tester, _nav('邮件'));
      expect(center, findsNothing);
      expect(find.byType(Sidebar), findsNothing);
      expect(find.byType(ChatScreen), findsOneWidget);
    },
    variant: _mac,
  );

  testWidgets(
    'Mail caps the badge but exposes the exact unread count to accessibility',
    (tester) async {
      final unread = ValueNotifier(0);
      addTearDown(unread.dispose);
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Align(
            alignment: Alignment.centerLeft,
            child: SizedBox(
              width: 200,
              child: Sidebar(
                workspace: Workspace.mock(),
                onCollapse: () {},
                mail: (
                  changes: unread,
                  unreadCount: () => unread.value,
                  onTap: () {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      final row = find.byWidgetPredicate(
        (w) => w is Semantics && w.properties.label == 'Mail',
      );
      final badge = find.descendant(
        of: row,
        matching: find.byType(IdeTitleBadge),
      );
      expect(badge, findsNothing);
      unread.value = 127;
      await tester.pump();
      expect(
        find.descendant(of: badge, matching: find.text('99+')),
        findsOneWidget,
      );
      expect(
        tester.widget<Semantics>(row).properties.value,
        '127 unread messages',
      );
      unread.value = 0;
      await tester.pump();
      expect(badge, findsNothing);
      expect(tester.widget<Semantics>(row).properties.value, isNull);
    },
    variant: _mac,
  );
}
