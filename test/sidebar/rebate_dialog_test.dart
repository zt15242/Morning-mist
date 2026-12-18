import 'dart:io';

import 'package:baocode/l10n/l10n.dart';
import 'package:baocode/platform/data_dir.dart';
import 'package:baocode/team_runtime/project_store.dart';
import 'package:baocode/team_runtime/rebate_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory temp;
  late DataDirectory original;
  setUp(() {
    original = DataDirectory.current;
    temp = Directory.systemTemp.createTempSync('rebate-window-');
    DataDirectory.current = DataDirectory(temp.path);
  });
  tearDown(() {
    DataDirectory.current = original;
    temp.deleteSync(recursive: true);
  });
  testWidgets(
    'explicit sample to accepted plan, reopen at decision, return, retest and inspect audit',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showRebateDialog(context),
                child: Text(context.l10n.rebateTitle),
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 400));
      final entry = find.text('团队 · 季度返利');
      Future<void> tap(Finder target) async {
        expect(target, findsOneWidget);
        await tester.ensureVisible(target);
        await tester.pump();
        await tester.tap(target);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(tester.takeException(), isNull);
      }

      Future<void> act(RebateAction a) => tap(find.byKey(ValueKey(a)));
      Future<void> close() async {
        await tap(
          find.descendant(
            of: find.byType(RebateDialog),
            matching: find.byType(IconButton),
          ),
        );
        expect(find.byType(RebateDialog), findsNothing);
      }

      await tap(entry);
      await act(RebateAction.propose);
      await act(RebateAction.activate);
      expect(find.textContaining('3,600 元'), findsOneWidget);
      await close();
      await tap(entry);
      expect(find.textContaining('2,600 元'), findsOneWidget);
      await act(RebateAction.decide);
      await act(RebateAction.review);
      expect(find.textContaining('0.02 元，预期 0.01 元'), findsOneWidget);
      await act(RebateAction.takeOver);
      await act(RebateAction.handBack);
      await act(RebateAction.repair);
      expect(find.text('按原封存值复测'), findsOneWidget);
      await act(RebateAction.review);
      await act(RebateAction.summarize);
      expect(
        tester
            .widget<FilledButton>(find.byKey(const ValueKey(RebateAction.sign)))
            .onPressed,
        isNull,
      );
      final reason = find.descendant(
        of: find.byType(RebateDialog),
        matching: find.byType(TextField),
      );
      await tester.ensureVisible(reason);
      await tester.enterText(reason, '确认同季固定样例');
      await tester.pump();
      await act(RebateAction.sign);
      await close();
      await tap(entry);
      expect(find.text('方案已签收，未进行环境联调'), findsOneWidget);
      expect(find.textContaining('D-02 · 跨季退款待确认'), findsOneWidget);
      expect(find.textContaining('8 次调用'), findsOneWidget);
      await tap(find.text('调用与费用'));
      expect(find.textContaining('已撤销，未启动'), findsOneWidget);
      await tap(find.text('交付物与版本'));
      expect(find.text('实施候选 v2'), findsOneWidget);
      await close();
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
  for (final size in [
    const Size(375, 620),
    const Size(768, 460),
    const Size(1440, 800),
  ]) {
    testWidgets(
      'responsive ${size.width} and scaled text, no implicit dispatch',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final file = File(
          '${DataDirectory.current.stateDir}/team/rebate-v1.db',
        );
        final runtime = RebateRuntime.open(file, canPause: false);
        for (var i = 0; i < 3; i++) {
          await runtime.apply(runtime.snapshot());
        }
        final seq = runtime.snapshot().sequence;
        runtime.close();
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(
              brightness: size.width == 375
                  ? Brightness.dark
                  : Brightness.light,
            ),
            locale: const Locale('zh'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: MediaQuery(
              data: MediaQueryData(
                size: size,
                textScaler: TextScaler.linear(size.width < 800 ? 1.8 : 1),
                disableAnimations: true,
              ),
              child: const Scaffold(body: RebateDialog()),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.textContaining('无法安全暂停'), findsOneWidget);
        final evidence = find.text('来源和验收条件');
        await tester.ensureVisible(evidence);
        await tester.pumpAndSettle();
        await tester.tap(evidence);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.textContaining('S01 返利规则'), findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
        final reopened = RebateRuntime.open(file);
        expect(reopened.snapshot().sequence, seq);
        reopened.close();
      },
    );
  }
}
