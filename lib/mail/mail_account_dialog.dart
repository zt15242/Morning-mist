part of 'mail_center.dart';

String _provider(BuildContext context, MailProvider provider) =>
    switch (provider) {
      MailProvider.microsoft => 'Microsoft 365 / Outlook',
      MailProvider.qq => context.tr('QQ 邮箱', 'QQ Mail'),
      MailProvider.tencent => context.tr('腾讯企业邮箱', 'Tencent Exmail'),
    };

String _interval(BuildContext context, int minutes) => minutes == 0
    ? context.tr('仅手动', 'Manual only')
    : context.tr(
        '每 $minutes 分钟',
        minutes == 1 ? 'Every minute' : 'Every $minutes minutes',
      );

Future<void> _manage(BuildContext context, MailController c) =>
    _show<void>(context, _Accounts(c));
Future<void> _add(BuildContext context, MailController c) =>
    _show<void>(context, _Providers(c, dialog: true));

class _Providers extends StatelessWidget {
  const _Providers(this.controller, {this.dialog = false});
  final MailController controller;
  final bool dialog;

  @override
  Widget build(BuildContext context) {
    final t = context.tr;
    final title = t('添加邮箱', 'Add account');
    final providers = [
      Text(
        t(
          '只读同步收件箱和邮件分组。首次同步各分组的历史邮件不会触发自动化规则。',
          'Mail folders sync read-only. Existing messages in each folder won’t trigger rules on first sync.',
        ),
        style: _muted(14),
      ),
      for (final provider in MailProvider.values)
        InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: controller.connecting
              ? null
              : () async {
                  final done = await _show<bool>(
                    context,
                    _AccountForm(controller, provider),
                  );
                  if (done == true && dialog && context.mounted) {
                    Navigator.pop(context);
                  }
                },
          child: Container(
            padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 4),
            decoration: BoxDecoration(
              border: Border(bottom: BorderSide(color: AppColors.partBorder)),
            ),
            child: Row(
              spacing: 12,
              children: [
                Icon(
                  provider == MailProvider.microsoft
                      ? Icons.window_outlined
                      : Icons.mail_outline,
                  size: 21,
                  color: AppColors.accent,
                ),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _provider(context, provider),
                        style: _style(15, bold: true),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        provider == MailProvider.microsoft
                            ? t(
                                '使用公共客户端 ID，通过浏览器进行 OAuth 授权',
                                'Sign in with a public client ID via browser OAuth',
                              )
                            : t(
                                '使用邮箱地址和客户端授权码',
                                'Use your email address and app authorization code',
                              ),
                        style: _muted(13),
                      ),
                    ],
                  ),
                ),
                Icon(Icons.chevron_right, size: 18, color: AppColors.textMuted),
              ],
            ),
          ),
        ),
    ];
    if (dialog) {
      return _Panel(
        title,
        drawer: false,
        actions: [_button(t('取消', 'Cancel'), () => Navigator.pop(context))],
        children: providers,
      );
    }
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(title, style: _style(23, bold: true)),
              const SizedBox(height: 8),
              ...providers,
            ],
          ),
        ),
      ),
    );
  }
}

// A controller notification may rebuild the page behind the dialog before the
// operation completes. Keep the pending state and any error on its own route.
mixin _Submit<T extends StatefulWidget> on State<T> {
  MailController get controller;
  bool busy = false;
  String? error;

  Future<bool> submit(Future<bool> Function() run, {bool close = true}) async {
    if (busy) return false;
    setState(() {
      busy = true;
      error = null;
    });
    final ok = await run();
    if (!mounted) return false;
    setState(() {
      busy = false;
      if (!ok) error = _failure(context, controller.error);
    });
    if (ok && close) Navigator.pop(context, true);
    return ok;
  }
}

class _Accounts extends StatefulWidget {
  const _Accounts(this.controller);
  final MailController controller;
  @override
  State<_Accounts> createState() => _AccountsState();
}

class _AccountsState extends State<_Accounts> with _Submit<_Accounts> {
  @override
  MailController get controller => widget.controller;

  Future<void> remove(MailAccount a) async {
    final t = context.tr;
    if (await _ask(
          context,
          t('移除邮箱？', 'Remove account?'),
          t(
            '将断开 ${a.email} 的同步，并移除本地邮件。原邮箱中的邮件不受影响。',
            'Disconnect ${a.email} and remove its local mail. This does not delete mail on the server.',
          ),
          t('确认移除', 'Remove account'),
          danger: true,
        ) &&
        mounted) {
      await submit(() => controller.disconnect(a.id), close: false);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller,
    builder: (context, _) {
      final t = context.tr;
      return _Panel(
        t('邮箱管理', 'Manage accounts'),
        busy: busy,
        error: error,
        actions: [
          _button(
            t('添加邮箱', 'Add account'),
            controller.connecting ? null : () => _add(context, controller),
            primary: true,
            icon: Icons.add,
          ),
        ],
        children: [
          Text(
            t(
              '仅在应用运行时同步收件箱和邮件分组。已读状态和星标只保存在本地。',
              'Mail sync runs while the app is open. Read status and stars are local.',
            ),
            style: _muted(14),
          ),
          if (controller.accounts.isEmpty)
            Text(t('尚未添加邮箱。', 'No accounts connected.')),
          for (final a in controller.accounts) ...[
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 5,
              children: [
                Text(
                  _provider(context, a.provider),
                  style: _style(15, bold: true),
                ),
                SelectableText(a.email, style: _style(14)),
                Text(
                  [
                    a.enabled
                        ? _interval(context, a.intervalMinutes)
                        : t('已暂停同步', 'Sync paused'),
                    if (a.lastSync != null)
                      '${t('上次同步', 'Last sync')} ${_when(context, a.lastSync!)}',
                  ].join(' · '),
                  style: _muted(13),
                ),
                if (controller.errors[a.id] case final reason?)
                  _notice(_failure(context, reason), error: true),
                Wrap(
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (controller.syncing(a.id))
                      const Padding(padding: EdgeInsets.all(10), child: _Busy())
                    else
                      _icon(
                        t('立即同步', 'Sync now'),
                        Icons.sync,
                        a.enabled ? () => controller.sync(a.id) : null,
                      ),
                    _button(
                      a.enabled
                          ? t('暂停同步', 'Pause sync')
                          : t('恢复同步', 'Resume sync'),
                      () => submit(
                        () => controller.updateAccount(
                          a.copyWith(enabled: !a.enabled),
                        ),
                        close: false,
                      ),
                      icon: a.enabled ? Icons.pause : Icons.play_arrow_outlined,
                    ),
                    _button(
                      t('同步设置', 'Sync settings'),
                      () => _show<bool>(
                        context,
                        _AccountForm(controller, a.provider, account: a),
                      ),
                      icon: Icons.settings_outlined,
                    ),
                    _icon(
                      t('移除邮箱', 'Remove account'),
                      Icons.delete_outline,
                      () => remove(a),
                    ),
                  ],
                ),
              ],
            ),
            _line(),
          ],
        ],
      );
    },
  );
}

class _AccountForm extends StatefulWidget {
  const _AccountForm(this.controller, this.provider, {this.account});
  final MailController controller;
  final MailProvider provider;
  final MailAccount? account;
  @override
  State<_AccountForm> createState() => _AccountFormState();
}

class _AccountFormState extends State<_AccountForm> with _Submit<_AccountForm> {
  @override
  MailController get controller => widget.controller;
  final email = TextEditingController();
  final credential = TextEditingController();
  final clientId = TextEditingController();
  late int days = widget.account?.days ?? 30;
  late int minutes = widget.account?.intervalMinutes ?? 5;
  bool get microsoft => widget.provider == MailProvider.microsoft;

  @override
  void dispose() {
    email.dispose();
    credential.dispose();
    clientId.dispose();
    super.dispose();
  }

  void save() {
    final t = context.tr;
    final account = widget.account;
    if (account != null) {
      final latest = controller.accounts
          .where((a) => a.id == account.id)
          .firstOrNull;
      if (latest == null) {
        setState(() => error = t('邮箱已移除。', 'This account was removed.'));
        return;
      }
      submit(
        () => controller.updateAccount(
          latest.copyWith(days: days, intervalMinutes: minutes),
        ),
      );
      return;
    }
    final address = email.text.trim();
    if (microsoft && clientId.text.trim().isEmpty) {
      setState(() => error = t('请填写公共客户端 ID。', 'Enter a public client ID.'));
    } else if (!_email.hasMatch(address)) {
      setState(() => error = t('请填写有效的邮箱地址。', 'Enter a valid email address.'));
    } else if (!microsoft && credential.text.trim().isEmpty) {
      setState(
        () => error = t('请填写客户端授权码。', 'Enter your app authorization code.'),
      );
    } else {
      submit(
        () => controller.connect(
          provider: widget.provider,
          email: address,
          credential: microsoft ? '' : credential.text.trim(),
          clientId: microsoft ? clientId.text.trim() : '',
          days: days,
          intervalMinutes: minutes,
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = context.tr;
    final account = widget.account;
    return _Panel(
      account == null
          ? _provider(context, widget.provider)
          : t('同步设置', 'Sync settings'),
      drawer: false,
      busy: busy,
      error: error,
      actions: [
        _button(t('取消', 'Cancel'), () => Navigator.pop(context)),
        _button(
          account != null
              ? t('保存设置', 'Save settings')
              : microsoft
              ? t('在浏览器中授权', 'Authorize in browser')
              : t('连接邮箱', 'Connect account'),
          save,
          primary: true,
        ),
      ],
      children: [
        if (account != null)
          Text(account.email, style: _style(15, bold: true))
        else ...[
          if (microsoft) ...[
            _notice(
              t(
                '请填写 Microsoft OAuth 公共客户端 ID 和邮箱地址，用于核对浏览器登录的账号。将桌面回调设为 http://localhost，授予委托权限 Mail.Read、User.Read 和 offline_access。无需客户端密钥。',
                'Enter the Microsoft OAuth public client ID and email address to verify the account you sign into in your browser. Register http://localhost as the desktop redirect URI and grant delegated Mail.Read, User.Read and offline_access. No client secret is needed.',
              ),
            ),
            TextField(
              controller: clientId,
              autofocus: true,
              decoration: _input(t('公共客户端 ID', 'Public client ID')),
              style: _style(14),
            ),
          ] else
            _notice(
              t(
                '请在邮箱设置中启用 IMAP，并生成客户端授权码。请勿输入登录密码。',
                'Enable IMAP and generate an app authorization code in mail settings. Do not enter your sign-in password.',
              ),
            ),
          TextField(
            controller: email,
            autofocus: !microsoft,
            keyboardType: TextInputType.emailAddress,
            style: _style(14),
            decoration: _input(t('邮箱地址', 'Email address')),
          ),
          if (!microsoft)
            TextField(
              controller: credential,
              obscureText: true,
              enableSuggestions: false,
              autocorrect: false,
              style: _style(14),
              decoration: _input(t('客户端授权码', 'App authorization code')),
            ),
        ],
        _pair(
          _pick(t('同步范围', 'Sync range'), days, {
            for (final n in {7, 30, 90, days}) n: t('最近 $n 天', 'Last $n days'),
          }, (n) => setState(() => days = n)),
          _pick(t('检查频率', 'Check mail'), minutes, {
            for (final n in {1, 5, 15, 0, minutes}) n: _interval(context, n),
          }, (n) => setState(() => minutes = n)),
        ),
        Text(
          t(
            '历史邮件不触发规则。仅新收到的邮件可自动处理。',
            'Rules apply only to new mail, never to existing messages.',
          ),
          style: _muted(13),
        ),
        if (busy && microsoft && account == null)
          Text(t('请在浏览器中完成授权。', 'Complete authorization in your browser.')),
      ],
    );
  }
}

final _email = RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$');
