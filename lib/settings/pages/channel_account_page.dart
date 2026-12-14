import 'dart:async';

import 'package:flutter/material.dart';

import '../../channel/account/account_api.dart';
import '../../channel/account/channel_account.dart';
import '../../channel/account/native_login.dart';
import '../../channel/channel_gate.dart';
import '../../channel/channel_setup.dart' show ChannelAccountType;
import '../../ide/ide_button.dart';
import '../../ide/ide_dialog.dart';
import '../../ide/ide_input.dart';
import '../../ide/ide_menu.dart';
import '../../l10n/l10n.dart';
import '../../theme/app_theme.dart';
import '../../theme/codicons.dart';
import '../../link/qr_view.dart';
import '../../workspace/editor_launcher.dart' show openExternal;
import 'channel_endpoint_settings.dart';
import 'model_dialogs.dart' show ModelDialogFrame;
import 'settings_dropdown.dart';
import 'settings_widgets.dart';

/// Settings → Account, the channel build's in place of Models: the user
/// signed in to their channel's site, their balance there, new
/// conversations' model, and their keys, one in use (lib/channel/account/).
class ChannelAccountPage extends StatefulWidget {
  const ChannelAccountPage({super.key, this.gate});

  /// The app's; none on the web, or before it knows its channel.
  final ChannelGate? gate;

  @override
  State<ChannelAccountPage> createState() => _ChannelAccountPageState();
}

class _ChannelAccountPageState extends State<ChannelAccountPage> {
  ChannelAccount? _readFor;

  /// The keys read once a page is open on the account: they are not kept.
  void _readKeys(ChannelAccount account) {
    if (_readFor == account) return;
    _readFor = account;
    if (account.signedIn && !account.busy) unawaited(account.refresh());
  }

  @override
  Widget build(BuildContext context) {
    final gate = widget.gate;
    if (gate == null) return _unavailable(context);
    return ListenableBuilder(
      listenable: gate,
      builder: (context, _) {
        final account = gate.account;
        if (account == null) return _unavailable(context);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _readKeys(account);
        });
        return _AccountView(
          account: account,
          channel: gate.channel?.info.name ?? account.channelName,
        );
      },
    );
  }

  Widget _unavailable(BuildContext context) {
    final l10n = context.l10n;
    return SettingsPage(
      title: l10n.channelAccountTitle,
      description: l10n.channelAccountUnavailable,
      children: const [],
    );
  }
}

class _AccountView extends StatelessWidget {
  const _AccountView({required this.account, required this.channel});

  final ChannelAccount account;
  final String channel;

  String _displayError(AppLocalizations l10n, String message) {
    if (!account.supportsEndpoints) return message;
    for (final node in account.endpoints) {
      final host = RegExp.escape(Uri.parse(node.baseUrl).host);
      message = message.replaceAll(
        RegExp('(?:https?://)?$host', caseSensitive: false),
        node.label(l10n),
      );
    }
    return message;
  }

  Future<void> _signOut(BuildContext context) async {
    final l10n = context.l10n;
    final answer = await showIdeDialog(
      context,
      message: l10n.channelAccountSignOutTitle,
      detail: l10n.channelAccountSignOutDetail(channel),
      buttons: [l10n.channelAccountSignOut],
    );
    if (answer == 0) await account.signOut();
  }

  Future<void> _create(BuildContext context) async {
    final groups = await account.groups();
    if (!context.mounted) return;
    final made = await showGeneralDialog<({String name, AccountGroup? group})>(
      context: context,
      barrierDismissible: true,
      barrierLabel: context.l10n.commonDismiss,
      barrierColor: const Color(0x80000000),
      transitionDuration: Duration.zero,
      pageBuilder: (context, _, _) => _CreateKeyDialog(groups: groups),
    );
    if (made == null) return;
    await account.create(made.name, group: made.group);
  }

  Future<void> _recharge(BuildContext context) async {
    final l10n = context.l10n;
    late final AccountRechargeOptions options;
    try {
      options = await account.rechargeOptions();
    } on Object catch (error) {
      if (context.mounted) {
        await showIdeDialog(
          context,
          message: l10n.channelAccountFailed(_displayError(l10n, '$error')),
          buttons: [l10n.commonOk],
          cancel: null,
          type: IdeDialogType.error,
        );
      }
      return;
    }
    if (!context.mounted) return;
    if (options.methods.isEmpty) {
      await showIdeDialog(
        context,
        message: l10n.channelAccountRechargeUnavailable,
        buttons: [l10n.commonOk],
        cancel: null,
        type: IdeDialogType.info,
      );
      return;
    }
    final request = await showDialog<({double amount, String method})>(
      context: context,
      builder: (context) => _RechargeDialog(options: options),
    );
    if (request == null) return;
    final order = await account.createRechargeOrder(
      amount: request.amount,
      paymentType: request.method,
    );
    if (!context.mounted) return;
    if (order == null) {
      await showIdeDialog(
        context,
        message: l10n.channelAccountFailed(
          _displayError(
            l10n,
            '${account.error ?? l10n.channelAccountRechargeFailed}',
          ),
        ),
        buttons: [l10n.commonOk],
        cancel: null,
        type: IdeDialogType.error,
      );
      return;
    }
    if (order.qrCode != null || order.payUrl != null) {
      final completed = await showDialog<bool>(
        context: context,
        builder: (context) =>
            _RechargePaymentDialog(account: account, order: order),
      );
      if (completed == true) await account.refresh();
    } else {
      await showIdeDialog(
        context,
        message: l10n.channelAccountRechargeFailed,
        buttons: [l10n.commonOk],
        cancel: null,
        type: IdeDialogType.error,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return ListenableBuilder(
      listenable: account,
      builder: (context, _) {
        final profile = account.profile;
        final error = account.error;
        return SettingsPage(
          title: l10n.channelAccountTitle,
          description: channel,
          children: [
            SettingsCard(
              children: [
                if (!account.signedIn)
                  SettingsRow(
                    label: l10n.channelAccountSignedOut,
                    trailing: IdeButton(
                      label: l10n.channelWelcomeSignIn,
                      spinning: account.signingIn,
                      onPressed: account.signingIn
                          ? null
                          : () => unawaited(
                              account.site.type == ChannelAccountType.sub2api
                                  ? showAccountLogin(context, account)
                                  : account.signIn(title: channel).then((_) {}),
                            ),
                    ),
                  )
                else
                  _ProfileRow(
                    profile: profile,
                    busy: account.busy,
                    onRefresh: () {
                      unawaited(account.refresh());
                      unawaited(account.refreshEndpoints());
                    },
                    onSignOut: () => unawaited(_signOut(context)),
                    canRecharge: account.supportsRecharge,
                    onRecharge: () => unawaited(_recharge(context)),
                  ),
              ],
            ),
            if (error != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 8, 8, 0),
                child: Text(
                  _displayError(
                    l10n,
                    error is AccountBlocked
                        ? l10n.channelAccountBlocked(error.host, error.request)
                        : l10n.channelAccountFailed('$error'),
                  ),
                  style: TextStyle(color: AppColors.caution, fontSize: 12),
                ),
              ),
            if (account.signedIn) ...[
              if (account.supportsEndpoints)
                ListenableBuilder(
                  listenable: account.providers,
                  builder: (context, _) => ChannelEndpointSettings(
                    endpoints: account.endpoints,
                    refreshEndpoints: account.refreshEndpoints,
                    syncFailed: account.endpointSyncFailed,
                    selected: account.endpoint,
                    onSelected: account.busy ? null : account.selectEndpoint,
                  ),
                ),
              SettingsGroup(
                title: l10n.settingsSectionModels,
                children: [
                  _DefaultModelRow(account: account),
                  _ImageModelRow(account: account),
                ],
              ),
              _Keys(account: account, onCreate: () => _create(context)),
            ],
          ],
        );
      },
    );
  }
}

/// Who is signed in, and what is left on their account.
class _ProfileRow extends StatelessWidget {
  const _ProfileRow({
    required this.profile,
    required this.busy,
    required this.onRefresh,
    required this.onSignOut,
    required this.canRecharge,
    required this.onRecharge,
  });

  final AccountProfile? profile;
  final bool busy;
  final VoidCallback onRefresh;
  final VoidCallback onSignOut;
  final bool canRecharge;
  final VoidCallback onRecharge;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final name = profile?.email ?? profile?.name ?? '';
    final balance = profile?.balance;
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 14, 14, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _Avatar(name: name),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      name.isEmpty ? '—' : name,
                      style: SettingsText.label.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
              if (busy)
                const Padding(
                  padding: EdgeInsets.only(top: 8),
                  child: SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 14),
          Container(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 11),
            decoration: BoxDecoration(
              color: SettingsColors.hover,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Text.rich(
              TextSpan(
                children: [
                  TextSpan(text: '${l10n.channelAccountBalance}\n'),
                  TextSpan(
                    text: balance == null
                        ? '—'
                        : '\$${balance.toStringAsFixed(2)}',
                    style: TextStyle(
                      color: AppColors.textPrimary,
                      fontSize: 21,
                      fontWeight: FontWeight.w600,
                      height: 1.25,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ),
              style: SettingsText.description,
            ),
          ),
          const SizedBox(height: 14),
          Wrap(
            alignment: WrapAlignment.end,
            spacing: 8,
            runSpacing: 8,
            children: [
              if (canRecharge)
                IdeButton(
                  label: l10n.channelAccountRecharge,
                  icon: Codicons.creditCard,
                  spinning: busy,
                  onPressed: busy ? null : onRecharge,
                ),
              IdeButton(
                label: l10n.channelAccountRefresh,
                icon: Codicons.refresh,
                spinning: busy,
                secondary: true,
                onPressed: busy ? null : onRefresh,
              ),
              IdeButton(
                label: l10n.channelAccountSignOut,
                icon: Codicons.signOut,
                secondary: true,
                onPressed: busy ? null : onSignOut,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _RechargePaymentDialog extends StatefulWidget {
  const _RechargePaymentDialog({required this.account, required this.order});

  final ChannelAccount account;
  final AccountRechargeOrder order;

  @override
  State<_RechargePaymentDialog> createState() => _RechargePaymentDialogState();
}

class _RechargePaymentDialogState extends State<_RechargePaymentDialog> {
  bool _checking = false;

  @override
  void initState() {
    super.initState();
    if (widget.order.payUrl case final url?) {
      unawaited(openExternal(url));
    }
    unawaited(_poll());
  }

  Future<void> _poll() async {
    final outTradeNo = widget.order.outTradeNo;
    if (outTradeNo == null) return;
    while (mounted) {
      await Future<void>.delayed(const Duration(seconds: 4));
      if (!mounted || _checking) continue;
      setState(() => _checking = true);
      try {
        if (await widget.account.rechargeCompleted(outTradeNo) && mounted) {
          Navigator.of(context).pop(true);
          return;
        }
      } on Object {
        // Retry on the next interval; payment-site verification can be transient.
      } finally {
        if (mounted) setState(() => _checking = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return ModelDialogFrame(
      title: l10n.channelAccountRechargePending,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.order.qrCode case final qr?) ...[
            Center(child: QrView(data: qr, size: 220)),
            const SizedBox(height: 14),
          ],
          Text(
            l10n.channelAccountRechargeAmount(
              widget.order.amount.toStringAsFixed(2),
            ),
            style: SettingsText.label.copyWith(fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 4),
          Text(
            l10n.channelAccountRechargeOrder(widget.order.id),
            style: SettingsText.description,
          ),
          if (_checking) ...[
            const SizedBox(height: 14),
            const LinearProgressIndicator(minHeight: 2),
          ],
        ],
      ),
      actions: [
        if (widget.order.payUrl case final url?)
          IdeButton(
            label: l10n.channelAccountRechargeOpen,
            icon: Codicons.linkExternal,
            secondary: true,
            onPressed: () => unawaited(openExternal(url)),
          ),
        IdeButton(
          label: l10n.commonClose,
          secondary: true,
          onPressed: () => Navigator.pop(context),
        ),
      ],
    );
  }
}

class _RechargeDialog extends StatefulWidget {
  const _RechargeDialog({required this.options});

  final AccountRechargeOptions options;

  @override
  State<_RechargeDialog> createState() => _RechargeDialogState();
}

class _RechargeDialogState extends State<_RechargeDialog> {
  late final _amount = TextEditingController();
  late String _method = widget.options.methods.first.id;

  @override
  void dispose() {
    _amount.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final method = widget.options.methods.firstWhere(
      (item) => item.id == _method,
    );
    final amount = double.tryParse(_amount.text.trim());
    final min = method.minAmount ?? widget.options.minAmount;
    final max = method.maxAmount ?? widget.options.maxAmount;
    final valid =
        amount != null &&
        amount > 0 &&
        (min == null || amount >= min) &&
        (max == null || amount <= max);
    return ModelDialogFrame(
      title: l10n.channelAccountRecharge,
      onSubmit: valid
          ? () => Navigator.pop(context, (amount: amount!, method: _method))
          : null,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            l10n.channelAccountRechargeAmountLabel,
            style: SettingsText.label,
          ),
          const SizedBox(height: 5),
          IdeInputBox(
            controller: _amount,
            autofocus: true,
            semanticsLabel: l10n.channelAccountRechargeAmountLabel,
            onChanged: (_) => setState(() {}),
          ),
          if (min != null || max != null) ...[
            const SizedBox(height: 5),
            Text(
              l10n.channelAccountRechargeLimits(
                min?.toStringAsFixed(2) ?? '0',
                max?.toStringAsFixed(2) ?? '∞',
              ),
              style: SettingsText.description,
            ),
          ],
          const SizedBox(height: 16),
          Text(l10n.channelAccountRechargeMethod, style: SettingsText.label),
          const SizedBox(height: 5),
          SettingsDropdown(
            current: method.name,
            width: 240,
            semanticLabel:
                '${l10n.channelAccountRechargeMethod}: ${method.name}',
            entries: () => [
              for (final option in widget.options.methods)
                IdeMenuAction(
                  option.name,
                  checked: option.id == _method,
                  onSelected: () => setState(() => _method = option.id),
                ),
            ],
          ),
        ],
      ),
      actions: [
        IdeButton(
          secondary: true,
          label: l10n.commonCancel,
          onPressed: () => Navigator.pop(context),
        ),
        IdeButton(
          label: l10n.channelAccountRechargeContinue,
          onPressed: valid
              ? () => Navigator.pop(context, (amount: amount!, method: _method))
              : null,
        ),
      ],
    );
  }
}

class _Avatar extends StatelessWidget {
  const _Avatar({required this.name});

  final String name;

  @override
  Widget build(BuildContext context) {
    final initial = name.isEmpty ? '?' : name.characters.first.toUpperCase();
    return Container(
      width: 36,
      height: 36,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: AppColors.accent.withValues(alpha: .16),
      ),
      child: Text(
        initial,
        style: TextStyle(
          color: AppColors.accent,
          fontSize: 15,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

class _DefaultModelRow extends StatelessWidget {
  const _DefaultModelRow({required this.account});

  final ChannelAccount account;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final models = account.models;
    if (models.isEmpty) {
      return SettingsRow(
        label: l10n.channelAccountDefaultModel,
        description: l10n.channelAccountNoModels,
      );
    }
    final current = account.defaultModel;
    final shown =
        models.where((m) => m.id == current).firstOrNull?.displayName ??
        models.first.displayName;
    return SettingsRow(
      label: l10n.channelAccountDefaultModel,
      trailing: SettingsDropdown(
        current: shown,
        width: 240,
        semanticLabel: '${l10n.channelAccountDefaultModel}: $shown',
        entries: () => [
          for (final model in models)
            IdeMenuAction(
              model.displayName,
              checked: model.id == current,
              onSelected: () => unawaited(account.setDefaultModel(model.id)),
            ),
        ],
      ),
    );
  }
}

class _ImageModelRow extends StatelessWidget {
  const _ImageModelRow({required this.account});

  final ChannelAccount account;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final models = account.imageModels;
    final label = l10n.channelAccountImageModel;
    if (models.isEmpty) {
      return SettingsRow(label: label, description: l10n.modelsImageNone);
    }
    final selected = models
        .where((model) => model.id == account.defaultImageModel)
        .firstOrNull;
    final shown = selected?.displayName ?? l10n.modelsImageFirst;
    return SettingsRow(
      label: label,
      trailing: SettingsDropdown(
        current: shown,
        width: 240,
        semanticLabel: l10n.modelsChoiceLabel(label, shown),
        entries: () => [
          IdeMenuAction(
            l10n.modelsImageFirst,
            checked: selected == null,
            onSelected: () => unawaited(account.setDefaultImageModel(null)),
          ),
          const IdeMenuSeparator(),
          for (final model in models)
            IdeMenuAction(
              model.displayName,
              checked: model.id == selected?.id,
              onSelected: () =>
                  unawaited(account.setDefaultImageModel(model.id)),
            ),
        ],
      ),
    );
  }
}

/// The user's keys, the one in use marked; another put to use, or one
/// made.
class _Keys extends StatelessWidget {
  const _Keys({required this.account, required this.onCreate});

  final ChannelAccount account;
  final VoidCallback onCreate;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final keys = account.keys;
    final inUse = account.inUse?.id;
    final imageInUse = account.imageInUse?.id;
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 0, 4, 8),
            child: Row(
              children: [
                Text(l10n.channelAccountKeys, style: SettingsText.heading),
                if (keys != null) ...[
                  const SizedBox(width: 8),
                  _Count(keys.length),
                ],
                const Spacer(),
                IdeButton(
                  label: l10n.channelAccountCreateKey,
                  icon: Codicons.add,
                  secondary: true,
                  onPressed: account.busy ? null : onCreate,
                ),
              ],
            ),
          ),
          SettingsCard(
            children: [
              if (keys == null)
                const SizedBox(height: 44)
              else if (keys.isEmpty)
                SettingsRow(label: l10n.channelAccountNoKeys)
              else
                for (final key in keys)
                  SettingsRow(
                    label: key.name,
                    description: key.masked,
                    trailing: key.id == inUse
                        ? _InUse(l10n.channelAccountInUse)
                        : key.id == imageInUse
                        ? _InUse(l10n.channelAccountImageKeyInUse)
                        : IdeButton(
                            label: l10n.channelAccountUseKey,
                            secondary: true,
                            onPressed: account.busy
                                ? null
                                : () => unawaited(account.use(key)),
                          ),
                  ),
            ],
          ),
        ],
      ),
    );
  }
}

class _Count extends StatelessWidget {
  const _Count(this.count);

  final int count;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 1),
    decoration: BoxDecoration(
      color: AppColors.hover,
      borderRadius: BorderRadius.circular(9),
    ),
    child: Text(
      '$count',
      style: TextStyle(color: AppColors.textMuted, fontSize: 11),
    ),
  );
}

class _InUse extends StatelessWidget {
  const _InUse(this.label);

  final String label;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
    decoration: BoxDecoration(
      color: AppColors.added.withValues(alpha: .14),
      borderRadius: BorderRadius.circular(6),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(Codicons.check, size: 13, color: AppColors.added),
        const SizedBox(width: 4),
        Text(label, style: TextStyle(color: AppColors.added, fontSize: 12)),
      ],
    ),
  );
}

/// A key's name and its group, to make it with: the groups the site lets
/// the user make one in, each its models at its price; Anthropic's first
/// picked (BaoCode speaks it best). Without any read, the site picks.
class _CreateKeyDialog extends StatefulWidget {
  const _CreateKeyDialog({required this.groups});

  final List<AccountGroup> groups;

  @override
  State<_CreateKeyDialog> createState() => _CreateKeyDialogState();
}

class _CreateKeyDialogState extends State<_CreateKeyDialog> {
  late final TextEditingController _name = TextEditingController(
    text: ChannelAccount.keyName,
  );
  late AccountGroup? _group =
      widget.groups.where((g) => g.platform == 'anthropic').firstOrNull ??
      widget.groups.firstOrNull;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _make() {
    final name = _name.text.trim();
    Navigator.pop(context, (
      name: name.isEmpty ? ChannelAccount.keyName : name,
      group: _group,
    ));
  }

  /// [group] as listed: its name, and its price where it is not the
  /// site's own (`×1.5`).
  static String _label(AccountGroup group) => switch (group.rate) {
    final rate? when rate != 1 =>
      // 1.50 as 1.5, 2.00 as 2.
      '${group.name}  ×${rate.toStringAsFixed(2).replaceFirst(RegExp(r'\.?0+$'), '')}',
    _ => group.name,
  };

  Widget _field(String label, Widget input) => Padding(
    padding: const EdgeInsets.only(bottom: 10),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          label,
          style: TextStyle(fontSize: 12, color: AppColors.textPrimary),
        ),
        const SizedBox(height: 4),
        input,
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final group = _group;
    return ModelDialogFrame(
      title: l10n.channelAccountCreateKey,
      onSubmit: _make,
      actions: [
        IdeButton(label: l10n.channelAccountCreateKey, onPressed: _make),
        IdeButton(
          label: l10n.commonCancel,
          secondary: true,
          onPressed: () => Navigator.pop(context),
        ),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _field(
            l10n.channelAccountKeyName,
            IdeInputBox(
              controller: _name,
              autofocus: true,
              placeholder: ChannelAccount.keyName,
              semanticsLabel: l10n.channelAccountKeyName,
              onSubmitted: (_) => _make(),
            ),
          ),
          if (group != null)
            _field(
              l10n.channelAccountKeyGroup,
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: SettingsDropdown(
                  current: _label(group),
                  semanticLabel:
                      '${l10n.channelAccountKeyGroup}: ${_label(group)}',
                  entries: () => [
                    for (final each in widget.groups)
                      IdeMenuAction(
                        _label(each),
                        checked: each.id == group.id,
                        onSelected: () => setState(() => _group = each),
                      ),
                  ],
                ),
              ),
            ),
          if (group?.description case final description?)
            Text(
              description,
              style: TextStyle(
                fontSize: 12,
                height: 1.45,
                color: AppColors.textMuted,
              ),
            ),
        ],
      ),
    );
  }
}
