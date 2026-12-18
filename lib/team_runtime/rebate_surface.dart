import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../ide/ide_button.dart';
import '../l10n/l10n.dart';
import '../platform/data_dir.dart';
import '../theme/app_theme.dart';
import 'project_store.dart';

/// One local writer per open surface; navigation never dispatches an action.
/// The dialog and the desktop workbench present the same displayed intent.
abstract class RebateSurfaceState<T extends StatefulWidget> extends State<T> {
  final _reason = TextEditingController();
  RebateRuntime? _runtime;
  RebateView? view;
  bool _busy = false, _rejected = false;

  @override
  void initState() {
    super.initState();
    _open();
  }

  void refresh() {
    if (_busy) return;
    setState(() {
      final previous = view;
      _runtime?.close();
      _runtime = null;
      _rejected = false;
      _open();
      if (previous?.sequence != view?.sequence ||
          previous?.fingerprint != view?.fingerprint) {
        _reason.clear();
      }
    });
  }

  void _open() {
    try {
      _runtime = RebateRuntime.open(
        File(p.join(DataDirectory.current.stateDir, 'team', 'rebate-v1.db')),
      );
      view = _runtime!.snapshot();
    } catch (_) {
      _runtime?.close();
      _runtime = null;
      view = null;
    }
  }

  @override
  void dispose() {
    _reason.dispose();
    if (!_busy) _runtime?.close();
    super.dispose();
  }

  Future<void> _apply(RebateView displayed) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _rejected = false;
    });
    try {
      await _runtime!.apply(displayed, reason: _reason.text);
      if (mounted) _reason.clear();
    } catch (_) {
      _rejected = true;
    }
    if (!mounted) {
      _runtime!.close();
      return;
    }
    setState(() {
      _busy = false;
      try {
        view = _runtime!.snapshot();
      } catch (_) {
        view = null;
      }
    });
  }

  String stepTitle(TeamStep step) {
    final l = context.l10n;
    return switch (step) {
      TeamStep.plan => l.rebatePlanTitle,
      TeamStep.requirements => l.rebateBaTitle,
      TeamStep.expectation => l.rebateSeal,
      TeamStep.candidate => l.rebateCandidate,
      TeamStep.review => l.rebateReviewTitle,
      TeamStep.summary => l.rebateSummaryTitle,
    };
  }

  String actionTitle(RebateView view) {
    final l = context.l10n;
    return switch (view.action) {
      RebateAction.propose => l.rebateStart,
      RebateAction.activate => l.rebateActivate,
      RebateAction.decide => l.rebateDecide,
      RebateAction.prepare => l.rebatePrepare,
      RebateAction.review =>
        view.artifacts.any((a) => a['task'] == TeamStep.review.task)
            ? l.rebateRetest
            : l.rebateReview,
      RebateAction.takeOver => l.rebateTake,
      RebateAction.handBack => l.rebateReturn,
      RebateAction.repair => l.rebateFix,
      RebateAction.grant => l.rebateGrant,
      RebateAction.defer => l.rebateDefer,
      RebateAction.summarize => l.rebateSummary,
      RebateAction.sign => l.rebateSign,
      RebateAction.signed => l.rebateSigned,
      RebateAction.reconcile => l.rebatePending,
      RebateAction.blocked => l.rebateBlocked,
    };
  }

  String eventDate(Map row) =>
      DateTime.fromMillisecondsSinceEpoch(row['created'] as int)
          .toString()
          .split('.')
          .first;
  String evidenceValue(Object? value) {
    if (value is String && value.startsWith('{')) {
      final entries = (jsonDecode(value) as Map).entries;
      return entries.map((e) => '${e.key}：${e.value}').join('\n');
    }
    return '$value';
  }

  String money(int cents) => (cents / 100).toStringAsFixed(2);
  Widget _notice(String text) => Padding(
    padding: const EdgeInsets.only(top: 8),
    child: Text(text, style: TextStyle(color: AppColors.text, fontSize: 13)),
  );

  List<Widget> actionControls(RebateView v, {bool fill = false}) {
    final l = context.l10n;
    final a = v.action;
    final reason = [
      RebateAction.grant,
      RebateAction.sign,
      RebateAction.defer,
    ].contains(a);
    final enabled = ![
      RebateAction.signed,
      RebateAction.reconcile,
      RebateAction.blocked,
    ].contains(a);
    return [
      if (v.readOnly) _notice(l.rebateReadonly),
      if (_rejected)
        Semantics(liveRegion: true, child: _notice(l.rebateRejected)),
      if (!v.readOnly && enabled) ...[
        if (reason)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: TextField(
              controller: _reason,
              maxLength: 300,
              minLines: 1,
              maxLines: 3,
              enabled: !_busy,
              style: TextStyle(color: AppColors.text, fontSize: 14),
              decoration: InputDecoration(
                labelText: l.rebateReason,
                border: const OutlineInputBorder(),
              ),
              onChanged: (_) => setState(() {}),
            ),
          ),
        const SizedBox(height: 16),
        Align(
          alignment: Alignment.centerLeft,
          child: FilledButton(
            key: ValueKey(a),
            style: FilledButton.styleFrom(
              backgroundColor: IdeButtonColors.background,
              foregroundColor: IdeButtonColors.foreground,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(6),
              ),
              minimumSize: Size(fill ? double.infinity : 44, 40),
              textStyle: Theme.of(context).textTheme.labelLarge
                  ?.copyWith(fontSize: 14, fontWeight: FontWeight.w600),
            ),
            onPressed:
                _busy ||
                    (reason &&
                        (_reason.text.trim().isEmpty ||
                            _reason.text.trim().length > 300))
                ? null
                : () => _apply(v),
            child: Text(actionTitle(v), textAlign: TextAlign.center),
          ),
        ),
      ],
    ];
  }
}
