import 'dart:convert';

import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../theme/app_theme.dart';
import '../theme/codicons.dart';
import 'project_store.dart';
import 'rebate_surface.dart';

Future<void> showRebateDialog(BuildContext context) =>
    showDialog<void>(context: context, builder: (_) => const RebateDialog());

class RebateDialog extends StatefulWidget {
  const RebateDialog({super.key});
  @override
  State<RebateDialog> createState() => _RebateDialogState();
}

class _RebateDialogState extends RebateSurfaceState<RebateDialog> {
  Widget _heading(String text) => Semantics(
    header: true,
    child: Text(
      text,
      style: TextStyle(
        color: AppColors.textPrimary,
        fontWeight: FontWeight.w600,
        fontSize: 15,
        height: 1.4,
      ),
    ),
  );
  Widget _line(String text) => Padding(
    padding: const EdgeInsets.only(top: 8),
    child: Text(
      text,
      style: TextStyle(fontSize: 13, height: 1.5, color: AppColors.text),
    ),
  );
  Widget _stack(List<Widget> items) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    mainAxisSize: MainAxisSize.min,
    children: items,
  );
  Widget _current(RebateView v) {
    final l = context.l10n;
    final a = v.action;
    final enabled = ![
      RebateAction.signed,
      RebateAction.reconcile,
      RebateAction.blocked,
    ].contains(a);
    Map? body(TeamStep step) =>
        v.artifacts.where((e) => e['task'] == step.task).lastOrNull?['body']
            as Map?;
    final review = body(TeamStep.review),
        ba = body(TeamStep.requirements),
        summary = body(TeamStep.summary);
    return _stack([
      Semantics(
        liveRegion: true,
        child: _heading(
          !enabled
              ? actionTitle(v)
              : a == RebateAction.decide
              ? l.rebateDecision
              : l.rebateCurrent,
        ),
      ),
      if (a == RebateAction.propose) _line(l.rebateIntro),
      if (a == RebateAction.activate)
        _line(body(TeamStep.plan)!['scope'] as String),
      if (a == RebateAction.decide) ...[
        _line(ba!['alternatives'] as String),
        _line(ba['rules'] as String),
      ],
      if (a == RebateAction.defer) _line(v.records.last['detail'] as String),
      if (review != null && review['passed'] == false)
        _line(review['evidence'] as String),
      if (a == RebateAction.grant) _line(l.rebateStopped),
      if (a == RebateAction.handBack) _line(l.rebateHeld),
      if (a == RebateAction.summarize) _line(l.rebatePassed),
      if (a == RebateAction.review || summary != null) ...[
        _line('${l.rebateCandidate} · ${body(TeamStep.candidate)!['changes']}'),
        _line('${l.rebateSeal} · ${body(TeamStep.expectation)!['derivation']}'),
      ],
      if (summary != null) ...[
        _line(summary['scope'] as String),
        _line(summary['unverified'] as String),
        _line('${l.rebateDelivery} · ${v.fingerprint}'),
        if (a == RebateAction.signed)
          _line(
            '${v.records.last['actor']} · ${eventDate(v.records.last)}\n${v.records.last['detail']}',
          ),
      ],
      if (v.pending.isNotEmpty)
        for (final call in v.pending)
          _line('${call.target.task} · ${call.state}\n${call.id}'),
      ...actionControls(v),
    ]);
  }

  Widget _details(String label, List<Widget> children) => ExpansionTile(
    tilePadding: EdgeInsets.zero,
    childrenPadding: const EdgeInsets.only(bottom: 12),
    title: Text(
      label,
      style: TextStyle(
        color: AppColors.text,
        fontSize: 14,
        fontWeight: FontWeight.w500,
      ),
    ),
    expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
    children: children,
  );
  Widget _evidence(RebateView v) {
    final l = context.l10n;
    return _stack([
      _heading(l.rebateTrace),
      _details(l.rebateSources, [
        for (final s in v.sources)
          _line(
            "${s['locator']}@${s['version']}\n${evidenceValue(s['text'])}\n${s['ref']}",
          ),
      ]),
      if (v.records.isNotEmpty)
        _details(l.rebateRecords, [
          for (final r in v.records.reversed)
            _line(
              "#${r['seq']} · ${r['actor']} · ${eventDate(r)}\n${r['detail']}\n${r['subject']}",
            ),
        ]),
      if (v.artifacts.isNotEmpty)
        _details(l.rebateArtifacts, [
          for (final r in v.artifacts.reversed) ...[
            const SizedBox(height: 12),
            _heading(
              "${stepTitle(TeamStep.values.firstWhere((s) => s.task == r['task']))} v${r['version']}",
            ),
            _line(
              "#${r['seq']} · ${r['author']} · ${eventDate(r)}\n${r['digest']}",
            ),
            for (final e in (r['body'] as Map).entries)
              if (e.key != 'sources' && e.key != 'assignments')
                _line('${e.key} · ${evidenceValue(e.value)}'),
            _line('call · ${jsonDecode(r['context'] as String).last}'),
          ],
        ]),
      if (v.calls.isNotEmpty)
        _details(l.rebateCosts, [
          for (final c in v.calls.reversed)
            _line(
              "${c['task']} · #${c['epoch']} · ${c['id'] == null
                  ? (c['action_state'] == 'cancelled' ? l.rebateNoStart : l.rebateQueued)
                  : c['cost'] == null
                  ? l.rebatePending
                  : 'CNY ${money(c['cost'] as int)}'}\n${c['id'] ?? c['dispatch_key']}\nrun · ${c['run']}",
            ),
        ]),
    ]);
  }

  Widget _body(RebateView v, bool wide) {
    final l = context.l10n;
    final status = _stack([
      _heading(l.rebateAssignment),
      _line(l.rebateProgress(v.owner, v.epoch, v.failed, v.limit)),
      if (v.questions.contains('D-02')) _line(l.rebateExcluded),
      _line(
        l.rebateCost(
          v.calls.where((c) => c['id'] != null).length,
          money(v.spent),
          v.reserved,
        ),
      ),
      const SizedBox(height: 20),
      for (final step in TeamStep.values)
        Builder(
          builder: (_) {
            final item = v.artifacts
                .where((a) => a['task'] == step.task)
                .lastOrNull;
            return _line(
              '${stepTitle(step)} · ${item == null ? l.rebateUnsubmitted : 'v${item['version']}'}',
            );
          },
        ),
    ]);
    return _stack([
      _line(l.rebateLocal),
      _line(l.rebateScope),
      const SizedBox(height: 24),
      if (wide)
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(flex: 3, child: _current(v)),
            const SizedBox(width: 32),
            Expanded(flex: 2, child: status),
          ],
        )
      else ...[
        _current(v),
        const SizedBox(height: 24),
        status,
      ],
      const SizedBox(height: 20),
      _evidence(v),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return Dialog(
      insetPadding: const EdgeInsets.all(12),
      backgroundColor: AppColors.surface,
      shape: RoundedRectangleBorder(
        side: BorderSide(color: AppColors.partBorder),
        borderRadius: BorderRadius.circular(12),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 920, maxHeight: 760),
        child: LayoutBuilder(
          builder: (context, box) {
            final wide =
                box.maxWidth >= 720 &&
                MediaQuery.textScalerOf(context).scale(14) <= 18;
            final gutter = wide ? 24.0 : 16.0;
            return _stack([
              Padding(
                padding: EdgeInsets.fromLTRB(gutter, 8, 8, 8),
                child: Row(
                  children: [
                    Expanded(child: _heading(l.rebateTitle)),
                    IconButton(
                      tooltip: l.commonClose,
                      icon: Icon(
                        Codicons.close,
                        color: AppColors.text,
                        size: 18,
                      ),
                      onPressed: () => Navigator.of(context).pop(),
                    ),
                  ],
                ),
              ),
              Divider(color: AppColors.partBorder, height: 1),
              Flexible(
                child: SingleChildScrollView(
                  padding: EdgeInsets.fromLTRB(gutter, 8, gutter, 24),
                  child: view == null
                      ? _line(l.rebateError)
                      : _body(view!, wide),
                ),
              ),
            ]);
          },
        ),
      ),
    );
  }
}
