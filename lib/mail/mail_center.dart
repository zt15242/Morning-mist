import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../chat/widgets/markdown_view.dart';
import '../l10n/l10n.dart';
import '../theme/app_theme.dart';
import 'mail_alert_signature.dart';
import 'mail_controller.dart';
import 'mail_model.dart' show mailModelLabel;
import 'mail_models.dart';

part 'mail_account_dialog.dart';
part 'mail_activity_view.dart';
part 'mail_inbox_view.dart';
part 'mail_rule_dialog.dart';

enum _Tab { inbox, pending, rules, activity }

class MailCenter extends StatefulWidget {
  const MailCenter({
    super.key,
    required this.controller,
    required this.onClose,
    required this.onSessionOpened,
    this.leading,
  });

  final MailController controller;
  final VoidCallback onClose, onSessionOpened;
  final Widget? leading;

  @override
  State<MailCenter> createState() => _MailCenterState();
}

class _MailCenterState extends State<MailCenter> {
  _Tab tab = _Tab.inbox;
  final inbox = GlobalKey<_InboxState>();
  MailController get controller => widget.controller;

  void switchTab(_Tab next, {MailMessage? source, bool search = false}) {
    if (next == tab) {
      if (!search) inbox.currentState?.reset();
    } else {
      setState(() => tab = next);
    }
    if (search || source != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (search) inbox.currentState?.search();
        if (source != null) inbox.currentState?.openSource(source);
      });
    }
  }

  KeyEventResult keyEvent(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent || ModalRoute.isCurrentOf(context) == false) {
      return KeyEventResult.ignored;
    }
    final keyboard = HardwareKeyboard.instance;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.keyK &&
        (keyboard.isMetaPressed || keyboard.isControlPressed)) {
      switchTab(tab == _Tab.pending ? tab : _Tab.inbox, search: true);
    } else if (key == LogicalKeyboardKey.escape) {
      if (event is KeyDownEvent && inbox.currentState?.back() != true) {
        widget.onClose();
      }
    } else if ((key == LogicalKeyboardKey.arrowDown ||
            key == LogicalKeyboardKey.arrowUp) &&
        inbox.currentState?.move(
              key == LogicalKeyboardKey.arrowDown ? 1 : -1,
            ) ==
            true) {
      return KeyEventResult.handled;
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) => Focus(
    autofocus: true,
    onKeyEvent: keyEvent,
    child: ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final pending = pendingProposals(controller.incidents).length;
        return Material(
          color: AppColors.code,
          textStyle: _style(14),
          child: Column(
            children: [
              _header(context, pending),
              if (!controller.loadFailed &&
                  (controller.errors.isNotEmpty || controller.error != null))
                _errorBar(context),
              Expanded(
                child: controller.loading
                    ? const Center(child: CircularProgressIndicator())
                    : controller.loadFailed
                    ? Center(
                        child: ListView(
                          shrinkWrap: true,
                          padding: const EdgeInsets.all(24),
                          children: [
                            Text(
                              _failure(context, controller.error),
                              textAlign: TextAlign.center,
                              style: _style(14),
                            ),
                            const SizedBox(height: 14),
                            Center(
                              child: _button(
                                context.tr('重新加载', 'Reload'),
                                controller.start,
                                icon: Icons.refresh,
                                primary: true,
                              ),
                            ),
                          ],
                        ),
                      )
                    : switch (tab) {
                        _Tab.inbox when controller.accounts.isEmpty =>
                          _Providers(controller),
                        _Tab.inbox || _Tab.pending => _Inbox(
                          key: inbox,
                          controller: controller,
                          pending: tab == _Tab.pending,
                          onSessionOpened: widget.onSessionOpened,
                          onInbox: () => switchTab(_Tab.inbox),
                        ),
                        _Tab.rules => _Rules(controller),
                        _Tab.activity => _Activity(
                          controller,
                          onSource: (m) => switchTab(_Tab.inbox, source: m),
                          onRules: () => switchTab(_Tab.rules),
                          onSessionOpened: widget.onSessionOpened,
                        ),
                      },
              ),
            ],
          ),
        );
      },
    ),
  );

  Widget _errorBar(BuildContext context) {
    final failed = controller.accounts
        .where((a) => controller.errors.containsKey(a.id))
        .firstOrNull;
    final reason = controller.error ?? controller.errors[failed?.id];
    final error = _failure(context, reason);
    return Material(
      color: AppColors.caution.withValues(alpha: .09),
      child: InkWell(
        onTap: () => _manage(context, controller),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: Row(
            children: [
              Icon(Icons.error_outline, color: AppColors.caution, size: 17),
              const SizedBox(width: 9),
              Expanded(
                child: Text(
                  failed == null || reason != controller.errors[failed.id]
                      ? error
                      : '${failed.email} · $error',
                  style: _style(13),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              Icon(Icons.chevron_right, color: AppColors.textMuted, size: 17),
            ],
          ),
        ),
      ),
    );
  }

  Widget _header(BuildContext context, int pending) => LayoutBuilder(
    builder: (context, box) {
      final t = context.tr;
      final width = box.maxWidth;
      final compact =
          width < 830 || MediaQuery.textScalerOf(context).scale(14) > 17;
      final accounts = controller.accounts;
      final syncing = accounts.where((a) => controller.syncing(a.id)).toList();
      final inline = width >= 1080 && !compact;
      final progress = syncing.isEmpty
          ? null
          : _SyncProgress(
              [for (final a in syncing) controller.progress(a.id)!],
              syncing.length == 1
                  ? controller.folderProgress(syncing.single.id)
                  : null,
            );
      final active = accounts.where((a) => a.enabled);
      final dates = active.map((a) => a.lastSync).nonNulls.toList()..sort();
      final syncLabel = active.isEmpty
          ? t('同步已暂停', 'Sync paused')
          : dates.isEmpty
          ? t('尚未同步', 'Not synced')
          : '${t('上次同步', 'Last sync')} ${_when(context, dates.last)}';
      final tabs = SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            for (final page in _Tab.values)
              Semantics(
                selected: tab == page,
                button: true,
                child: InkWell(
                  onTap: () => switchTab(page),
                  child: Container(
                    constraints: BoxConstraints(minHeight: compact ? 42 : 57),
                    alignment: Alignment.center,
                    padding: EdgeInsets.symmetric(horizontal: compact ? 9 : 13),
                    decoration: BoxDecoration(
                      border: Border(
                        bottom: BorderSide(
                          width: 2,
                          color: tab == page
                              ? AppColors.accent
                              : Colors.transparent,
                        ),
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          switch (page) {
                            _Tab.inbox => t('收件箱', 'Inbox'),
                            _Tab.pending => t('待确认', 'Pending'),
                            _Tab.rules => t('自动化规则', 'Rules'),
                            _Tab.activity => t('运行记录', 'Run history'),
                          },
                          style: _style(
                            14,
                            bold: tab == page,
                            color: tab == page
                                ? AppColors.textPrimary
                                : AppColors.textMuted,
                          ),
                        ),
                        if (page == _Tab.pending && pending > 0)
                          Container(
                            margin: const EdgeInsets.only(left: 6),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 1,
                            ),
                            decoration: BoxDecoration(
                              color: AppColors.accent.withValues(alpha: .14),
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text(
                              '$pending',
                              style: _style(
                                12,
                                bold: true,
                                color: AppColors.accent,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        ),
      );
      final manage = t('邮箱管理', 'Manage accounts');
      return DecoratedBox(
        decoration: BoxDecoration(
          color: Color.lerp(AppColors.background, AppColors.code, .55),
          border: Border(bottom: BorderSide(color: AppColors.partBorder)),
        ),
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: compact ? 8 : 18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ConstrainedBox(
                constraints: BoxConstraints(minHeight: compact ? 44 : 57),
                child: Row(
                  children: [
                    ?widget.leading,
                    if (width >= 275)
                      Flexible(
                        flex: compact ? 1 : 0,
                        child: Text(
                          t('邮件中心', 'Mail center'),
                          style: _style(17, bold: true),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    if (!compact) ...[
                      const SizedBox(width: 20),
                      Expanded(
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: tabs,
                        ),
                      ),
                    ] else if (width < 275)
                      const Spacer(),
                    if (inline && progress != null)
                      SizedBox(width: 264, child: progress)
                    else if (inline && accounts.isNotEmpty)
                      Row(
                        children: [
                          _dot(
                            active.isEmpty || controller.errors.isNotEmpty
                                ? AppColors.caution
                                : AppColors.added,
                          ),
                          const SizedBox(width: 7),
                          Text(syncLabel, style: _muted()),
                        ],
                      ),
                    if (progress == null && accounts.isNotEmpty)
                      _icon(
                        t('同步邮件', 'Sync mail'),
                        Icons.sync,
                        active.isEmpty ? null : () => controller.sync(),
                      ),
                    if (controller.loading || controller.loadFailed)
                      const SizedBox.shrink()
                    else if (width >= 930 && !compact)
                      _button(
                        manage,
                        () => _manage(context, controller),
                        icon: Icons.settings_outlined,
                      )
                    else
                      _icon(
                        manage,
                        Icons.settings_outlined,
                        () => _manage(context, controller),
                      ),
                    _icon(
                      t('关闭邮件中心', 'Close mail center'),
                      Icons.close,
                      widget.onClose,
                    ),
                  ],
                ),
              ),
              if (compact) tabs,
              if (!inline && progress != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(8, 4, 8, 9),
                  child: progress,
                ),
            ],
          ),
        ),
      );
    },
  );
}

extension _MailStrings on BuildContext {
  String tr(String zh, String en) => l10n.localeName.startsWith('zh') ? zh : en;
}

String _failure(BuildContext context, MailFailure? reason) {
  final t = context.tr;
  return switch (reason) {
    MailFailure.credentials => t(
      '授权失败，请检查授权码或重新授权。',
      'Authorization failed. Check the app code or sign in again.',
    ),
    MailFailure.network => t(
      '连接失败，请检查网络后重试。',
      'Connection failed. Check your network and retry.',
    ),
    MailFailure.configuration => t(
      '配置无效，请检查填写的信息。',
      'Invalid configuration. Check your settings.',
    ),
    MailFailure.projectUnavailable => t(
      '无法读取关联项目。请检查目录和读取权限，或选择本地磁盘上的非链接目录。',
      'Cannot read the project. Check its permissions or choose a local folder without links or junctions.',
    ),
    MailFailure.skillUnavailable => t(
      '所选 Skill 已停用或无法读取。请刷新后重新选择，或使用通用调查。',
      'The selected skill is disabled or unreadable. Refresh and select it again, or use the default investigation.',
    ),
    MailFailure.storage => t(
      '无法读写本地邮件数据，请检查存储权限。',
      'Cannot access local mail data. Check storage permissions.',
    ),
    MailFailure.vault => t(
      '无法获取邮件缓存密钥。请确认系统凭据库已解锁，再重新加载。',
      'Cannot access the mail cache key. Unlock the system credential store and reload.',
    ),
    MailFailure.cache => t(
      '无法打开加密邮件缓存。原文件已保留，请重新加载。',
      'Cannot open the encrypted mail cache. The original file is preserved. Try reloading.',
    ),
    MailFailure.model => t(
      '模型未返回调查结果。请检查模型配置、网络或额度后重试。',
      'No investigation response. Check your model, connection or quota and retry.',
    ),
    MailFailure.invalidResponse => t(
      '未收到有效响应，请重试。',
      'Invalid response. Please retry.',
    ),
    MailFailure.cancelled => t('授权已取消。', 'Authorization canceled.'),
    null => t('操作未完成，请重试。', 'Could not complete the action. Please retry.'),
  };
}

String _time(DateTime date) {
  final local = date.toLocal();
  return '${local.hour.toString().padLeft(2, '0')}:${local.minute.toString().padLeft(2, '0')}';
}

String _day(BuildContext context, DateTime date) {
  final local = date.toLocal();
  final today = DateTime.now();
  if (DateUtils.isSameDay(today, local)) return context.tr('今天', 'Today');
  if (DateUtils.isSameDay(
    DateTime(today.year, today.month, today.day - 1),
    local,
  )) {
    return context.tr('昨天', 'Yesterday');
  }
  return MaterialLocalizations.of(context).formatCompactDate(local);
}

String _when(BuildContext context, DateTime date) =>
    '${_day(context, date)} ${_time(date)}';
String _subject(BuildContext context, MailMessage m) =>
    m.subject.trim().isEmpty ? context.tr('（无主题）', '(No subject)') : m.subject;
String _project(MailController c, String path) => c.projects[path] ?? path;

TextStyle _style(double size, {bool bold = false, Color? color}) => TextStyle(
  fontSize: size,
  height: 1.5,
  color: color ?? (bold ? AppColors.textPrimary : AppColors.text),
  fontWeight: bold ? FontWeight.w600 : FontWeight.w400,
);
TextStyle _muted([double size = 12]) =>
    _style(size, color: AppColors.textMuted);
Widget _dot(Color color) => DecoratedBox(
  decoration: BoxDecoration(color: color, shape: BoxShape.circle),
  child: const SizedBox.square(dimension: 6),
);
Widget _line() => Divider(height: 1, thickness: 1, color: AppColors.partBorder);
Widget _icon(
  String label,
  IconData icon,
  VoidCallback? onTap, {
  Color? color,
}) => IconButton(
  tooltip: label,
  onPressed: onTap,
  icon: Icon(icon, size: 18),
  color: color ?? AppColors.textMuted,
  disabledColor: AppColors.textFaint,
  padding: const EdgeInsets.all(8),
);
Widget _button(
  String label,
  VoidCallback? onTap, {
  IconData? icon,
  bool primary = false,
  bool danger = false,
}) {
  final accent = danger ? AppColors.removed : AppColors.accent;
  final foreground =
      ThemeData.estimateBrightnessForColor(accent) == Brightness.dark
      ? Colors.white
      : Colors.black;
  return TextButton(
    onPressed: onTap,
    style: TextButton.styleFrom(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(7)),
      foregroundColor: primary
          ? foreground
          : danger
          ? accent
          : AppColors.text,
      backgroundColor: primary ? accent : null,
      disabledBackgroundColor: primary ? AppColors.bubbleFill : null,
      disabledForegroundColor: AppColors.textFaint,
      textStyle: TextStyle(
        fontSize: 13,
        fontWeight: primary ? FontWeight.w600 : FontWeight.w500,
      ),
      padding: EdgeInsets.symmetric(
        horizontal: primary ? 16 : 10,
        vertical: 12,
      ),
    ),
    child: icon == null
        ? Text(label)
        : Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 16),
              const SizedBox(width: 7),
              Flexible(
                child: Text(
                  label,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
  );
}

class _SyncProgress extends StatelessWidget {
  const _SyncProgress(this.accounts, this.folder);
  final ({String name, int index, int count})? folder;
  final List<({int done, int? remaining})> accounts;

  @override
  Widget build(BuildContext context) {
    final t = context.tr;
    final done = accounts.fold(0, (sum, p) => sum + p.done);
    final known = accounts.every((p) => p.remaining != null);
    final left = accounts.fold(0, (sum, p) => sum + (p.remaining ?? 0));
    final total = done + left;
    final value = known && total > 0 ? done / total : null;
    final label = value != null
        ? t(
            '同步中 $done / $total 封 · 剩余 $left 封',
            'Syncing $done / $total · $left left',
          )
        : done == 0
        ? t('正在检查邮件…', 'Checking mail…')
        : t('同步中 · 已处理 $done 封', 'Syncing · $done processed');
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (folder case final f?)
          Text(
            '${f.index}/${f.count} · ${f.name.isEmpty ? t('收件箱', 'Inbox') : f.name}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: _muted(),
          ),
        Row(
          children: [
            Expanded(child: Text(label, style: _style(12))),
            if (value != null) ...[
              const SizedBox(width: 6),
              Text(
                '${(value * 100).floor()}%',
                style: _style(12, bold: true, color: AppColors.accent),
              ),
            ],
          ],
        ),
        const SizedBox(height: 5),
        LinearProgressIndicator(
          value: value,
          minHeight: 3,
          borderRadius: BorderRadius.circular(2),
          backgroundColor: AppColors.partBorder,
          color: AppColors.accent,
        ),
      ],
    );
  }
}

class _Busy extends StatelessWidget {
  const _Busy();
  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: 17,
    child: CircularProgressIndicator(strokeWidth: 2, color: AppColors.accent),
  );
}

Widget _notice(String text, {bool error = false}) {
  final color = error ? AppColors.removed : AppColors.accent;
  return Semantics(
    liveRegion: error,
    child: Container(
      width: double.infinity,
      padding: const EdgeInsets.all(13),
      decoration: BoxDecoration(
        color: color.withValues(alpha: .09),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            error ? Icons.error_outline : Icons.lock_outline,
            color: color,
            size: 17,
          ),
          const SizedBox(width: 9),
          Expanded(child: Text(text, style: _style(13))),
        ],
      ),
    ),
  );
}

Future<T?> _show<T>(BuildContext context, Widget child) => showDialog<T>(
  context: context,
  useRootNavigator: false,
  barrierDismissible: false,
  builder: (context) => CallbackShortcuts(
    bindings: {
      const SingleActivator(LogicalKeyboardKey.escape): () =>
          Navigator.maybePop(context),
    },
    child: Focus(autofocus: true, child: child),
  ),
);

Future<bool> _ask(
  BuildContext context,
  String title,
  String text,
  String confirm, {
  bool danger = false,
}) async =>
    await _show<bool>(
      context,
      Builder(
        builder: (context) => AlertDialog(
          backgroundColor: AppColors.surface,
          title: Text(title, style: _style(17, bold: true)),
          scrollable: true,
          content: Text(text, style: _style(14)),
          actions: [
            _button(
              context.tr('取消', 'Cancel'),
              () => Navigator.pop(context, false),
            ),
            _button(
              confirm,
              () => Navigator.pop(context, true),
              primary: true,
              danger: danger,
            ),
          ],
        ),
      ),
    ) ??
    false;

class _Panel extends StatelessWidget {
  const _Panel(
    this.title, {
    required this.children,
    required this.actions,
    this.error,
    this.busy = false,
    this.drawer = true,
  });
  final String title;
  final List<Widget> children, actions;
  final bool busy, drawer;
  final String? error;

  @override
  Widget build(BuildContext context) {
    final close = context.tr('关闭', 'Close');
    final padding = MediaQuery.sizeOf(context).width < 520 ? 16.0 : 24.0;
    final body = SingleChildScrollView(
      padding: EdgeInsets.all(padding),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 16,
        children: children,
      ),
    );
    return PopScope(
      canPop: !busy,
      child: Dialog(
        insetPadding: drawer ? EdgeInsets.zero : const EdgeInsets.all(16),
        constraints: BoxConstraints(maxWidth: drawer ? 594 : 512),
        alignment: drawer ? Alignment.centerRight : Alignment.center,
        backgroundColor: AppColors.code,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(drawer ? 0 : 14),
          side: BorderSide(color: AppColors.partBorder),
        ),
        clipBehavior: Clip.antiAlias,
        child: DefaultTextStyle(
          style: _style(14),
          child: Column(
            mainAxisSize: drawer ? MainAxisSize.max : MainAxisSize.min,
            children: [
              Padding(
                padding: EdgeInsets.fromLTRB(padding, 10, 10, 10),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: _style(17, bold: true),
                      ),
                    ),
                    _icon(
                      close,
                      Icons.close,
                      busy ? null : () => Navigator.pop(context),
                    ),
                  ],
                ),
              ),
              _line(),
              Flexible(
                fit: drawer ? FlexFit.tight : FlexFit.loose,
                child: AbsorbPointer(absorbing: busy, child: body),
              ),
              _line(),
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.sizeOf(context).height * .33,
                ),
                child: SingleChildScrollView(
                  primary: false,
                  padding: EdgeInsets.symmetric(
                    horizontal: padding,
                    vertical: 10,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (error != null) _notice(error!, error: true),
                      if (busy)
                        const Align(
                          alignment: Alignment.centerRight,
                          child: Padding(
                            padding: EdgeInsets.all(12),
                            child: _Busy(),
                          ),
                        )
                      else
                        Wrap(
                          alignment: WrapAlignment.end,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          spacing: 8,
                          children: actions,
                        ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

Widget _section(String title) => Padding(
  padding: const EdgeInsets.only(top: 8),
  child: Text(title, style: _style(14, bold: true)),
);
Widget _pair(Widget first, Widget second) => LayoutBuilder(
  builder: (_, box) => box.maxWidth < 450
      ? Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 16,
          children: [first, second],
        )
      : Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 14,
          children: [
            Expanded(child: first),
            Expanded(child: second),
          ],
        ),
);

InputDecoration _input(String label) => InputDecoration(
  labelText: label,
  labelStyle: _muted(13),
  isDense: true,
  filled: true,
  fillColor: AppColors.background,
  contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 13),
  enabledBorder: OutlineInputBorder(
    borderRadius: BorderRadius.circular(7),
    borderSide: BorderSide(color: AppColors.bubbleBorder()),
  ),
  focusedBorder: OutlineInputBorder(
    borderRadius: BorderRadius.circular(7),
    borderSide: BorderSide(color: AppColors.accent),
  ),
);

Widget _pick<T>(
  String label,
  T value,
  Map<T, String> options,
  ValueChanged<T> onChanged,
) => InputDecorator(
  decoration: _input(label)
      .copyWith(contentPadding: const EdgeInsets.fromLTRB(12, 11, 8, 10)),
  child: DropdownButtonHideUnderline(
    child: DropdownButton<T>(
      isExpanded: true,
      isDense: true,
      value: value,
      style: _style(13),
      dropdownColor: AppColors.surfaceRaised,
      icon: Icon(Icons.expand_more, size: 16, color: AppColors.textMuted),
      items: [
        for (final entry in options.entries)
          DropdownMenuItem(
            value: entry.key,
            child: Text(entry.value, overflow: TextOverflow.ellipsis),
          ),
      ],
      onChanged: (v) {
        if (v != null) onChanged(v);
      },
    ),
  ),
);
