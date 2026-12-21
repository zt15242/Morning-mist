part of 'mail_center.dart';

String _action(BuildContext context, MailAction action) => switch (action) {
  MailAction.investigate => context.tr('新建只读调查会话', 'Read-only investigation'),
  MailAction.summary => context.tr('生成本地摘要', 'Local summary'),
  MailAction.notify => context.tr('仅通知我', 'Notify only'),
};

// A signature is valid only for this rule and recipient. Never upgrade the
// stored message's verification state or reuse a verdict across accounts.
bool _verified(MailController c, MailMessage message, MailRule? rule) {
  if (rule == null) return message.verified;
  final account = c.accounts
      .where((a) => a.id == message.accountId)
      .firstOrNull;
  return account != null && rule.accepts(message, account.email);
}

String _disclosure(BuildContext context, MailAction action, int limit) {
  final t = context.tr;
  if (action == MailAction.notify) {
    return t(
      '仅发送本地通知，不调查项目或生成摘要。',
      'Local notifications only. No investigation or summary.',
    );
  }
  final data = action == MailAction.summary
      ? t(
          '摘要仅在本地摘录邮件正文，不读取项目文件。',
          'Summaries are local excerpts from the email body. Project files are not read.',
        )
      : t(
          '只在本地读取已授权的项目文件。项目和用户 Skill 仅用于提取排查线索，不执行脚本。',
          'Investigation reads authorized project files locally. Project and user skills provide clues only. Scripts are never run.',
        );
  return t(
    '$data 不调用外部模型，不产生模型费用。每日最多自动处理 $limit 次。未验证的发件人仅通知。',
    '$data No external model calls or model charges. Up to $limit automatic runs per day. Unverified senders trigger notifications only.',
  );
}

Future<bool> _allowRule(BuildContext context, MailRule rule) => _ask(
  context,
  context.tr('启用自动化规则？', 'Enable automation rule?'),
  [
    rule.name,
    ?rule.project,
    _disclosure(context, rule.action, rule.dailyLimit),
  ].join('\n'),
  context.tr('启用规则', 'Enable rule'),
);

Future<void> _editRule(
  BuildContext context,
  MailController controller, {
  MailRule? rule,
  MailMessage? source,
}) => _show<bool>(context, _RuleEditor(controller, rule: rule, source: source));

class _Rules extends StatelessWidget {
  const _Rules(this.controller);
  final MailController controller;

  Future<void> toggle(BuildContext context, MailRule rule, bool enabled) async {
    if (enabled && !await _allowRule(context, rule)) return;
    if (context.mounted) await controller.enableRule(rule.id, enabled);
  }

  Future<void> remove(BuildContext context, MailRule rule) async {
    if (await _ask(
          context,
          context.tr('删除规则？', 'Delete rule?'),
          rule.name,
          context.tr('删除', 'Delete'),
          danger: true,
        ) &&
        context.mounted) {
      await controller.removeRule(rule.id);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = context.tr;
    return _Page(
      title: t('自动化规则', 'Automation rules'),
      action: _button(
        t('新建规则', 'New rule'),
        () => _editRule(context, controller),
        icon: Icons.add,
        primary: true,
      ),
      description: t(
        '按下列顺序检查新邮件。首条命中的规则生效，历史邮件仅供试匹配。',
        'Only the first matching rule runs on new mail. Existing mail is used for previews only.',
      ),
      count: controller.rules.length,
      empty: t('尚未设置规则。', 'No rules yet.'),
      footer: _button(
        t('管理同步账号', 'Manage synced accounts'),
        () => _manage(context, controller),
        icon: Icons.settings_outlined,
      ),
      builder: (context, index) {
        final rule = controller.rules[index];
        final account = controller.accounts
            .where((a) => a.id == rule.accountId)
            .firstOrNull;
        final info = Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 5,
          children: [
            Text(rule.name, style: _style(15, bold: true)),
            Text(
              [
                if (rule.accountId == null)
                  t('全部邮箱', 'All accounts')
                else
                  account?.email ?? t('邮箱已移除', 'Account removed'),
                if (rule.sender.isNotEmpty) rule.sender,
                if (rule.subject.isNotEmpty)
                  t(
                    '主题包含「${rule.subject}」',
                    'Subject contains “${rule.subject}”',
                  ),
                if (rule.body.isNotEmpty)
                  t('正文包含「${rule.body}」', 'Body contains “${rule.body}”'),
                if (rule.exclude.isNotEmpty)
                  t('排除「${rule.exclude}」', 'Excludes “${rule.exclude}”'),
              ].join(' · '),
              style: _muted(13),
            ),
            Text(
              [
                if (rule.project case final path?) _project(controller, path),
                ?rule.skill,
                _action(context, rule.action),
              ].join('  ›  '),
              style: _muted(13),
            ),
          ],
        );
        final controls = Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            _button(
              t('编辑规则', 'Edit rule'),
              () => _editRule(context, controller, rule: rule),
            ),
            Semantics(
              label: t('启用 ${rule.name}', 'Enable ${rule.name}'),
              child: Switch(
                activeTrackColor: AppColors.accent,
                value: rule.enabled,
                onChanged: (enabled) => toggle(context, rule, enabled),
              ),
            ),
            _icon(
              t('删除规则', 'Delete rule'),
              Icons.delete_outline,
              () => remove(context, rule),
            ),
          ],
        );
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 19),
          child: LayoutBuilder(
            builder: (_, box) => box.maxWidth < 530
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 8,
                    children: [info, controls],
                  )
                : Row(
                    spacing: 15,
                    children: [
                      Icon(
                        Icons.bolt_outlined,
                        color: rule.enabled
                            ? AppColors.accent
                            : AppColors.textMuted,
                      ),
                      Expanded(child: info),
                      controls,
                    ],
                  ),
          ),
        );
      },
    );
  }
}

class _RuleEditor extends StatefulWidget {
  const _RuleEditor(this.controller, {this.rule, this.source});
  final MailController controller;
  final MailRule? rule;
  final MailMessage? source;
  @override
  State<_RuleEditor> createState() => _RuleEditorState();
}

class _RuleEditorState extends State<_RuleEditor> with _Submit<_RuleEditor> {
  @override
  MailController get controller => widget.controller;
  late String name = widget.rule?.name ?? widget.source?.subject ?? '';
  late String account =
      widget.rule?.accountId ?? widget.source?.accountId ?? '';
  late String sender = widget.rule?.sender ?? widget.source?.sender ?? '';
  late String subject = widget.rule?.subject ?? widget.source?.subject ?? '';
  late String body = widget.rule?.body ?? '';
  late String exclude = widget.rule?.exclude ?? '';
  late String publicKey = widget.rule?.verificationKey ?? '';
  late MailAction action = widget.rule?.action ?? MailAction.investigate;
  late String? project = widget.rule?.project, skill = widget.rule?.skill;
  late int merge = widget.rule?.mergeMinutes ?? 30;
  late String limit = (widget.rule?.dailyLimit ?? 5).toString();
  late bool enabled = widget.rule?.enabled ?? false;
  List<({MailMessage mail, bool verified})>? hits;
  final preview = GlobalKey();

  void change(VoidCallback update) => setState(() {
    update();
    hits = null;
    error = null;
  });

  void trial(MailRule rule) {
    final results = [
      for (final m in controller.messages.where(rule.matches))
        (mail: m, verified: _verified(controller, m, rule)),
    ];
    setState(() {
      error = null;
      hits = results;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (preview.currentContext case final context?) {
        Scrollable.ensureVisible(context, alignment: 1);
      }
    });
  }

  String? validate({required bool save}) {
    final t = context.tr;
    if (name.trim().isEmpty) return t('请填写规则名称。', 'Enter a rule name.');
    if (account.isNotEmpty &&
        !controller.accounts.any((a) => a.id == account)) {
      return t('请重新选择邮箱。', 'Select an available account.');
    }
    if (action != MailAction.notify && sender.trim().isEmpty) {
      return t(
        '自动调查和摘要需指定发件人地址。',
        'Enter a sender for automatic investigation or summaries.',
      );
    }
    if ([sender, subject, body].every((s) => s.trim().isEmpty)) {
      return t(
        '请至少填写发件人、主题或正文中的一项。',
        'Enter a sender, subject or body condition.',
      );
    }
    if (sender.trim().isNotEmpty && !_email.hasMatch(sender.trim())) {
      return t('请填写完整的发件人地址。', 'Enter the full sender address.');
    }
    if (action != MailAction.notify &&
        publicKey.trim().isNotEmpty &&
        !MailAlertSignature.validKey(publicKey.trim())) {
      return t(
        '请输入有效的 Base64 格式 Ed25519 公钥。',
        'Enter a valid Base64 Ed25519 public key.',
      );
    }
    if (!save) return null;
    if (action == MailAction.investigate &&
        !controller.projects.containsKey(project)) {
      return t('请选择要调查的项目。', 'Choose a project for investigation.');
    }
    if (action != MailAction.notify && (int.tryParse(limit.trim()) ?? 0) < 1) {
      return t('请填写正整数作为每日次数上限。', 'Enter a positive daily run limit.');
    }
    return null;
  }

  Future<void> process({required bool save}) async {
    final invalid = validate(save: save);
    if (invalid != null) {
      setState(() => error = invalid);
      return;
    }
    final investigate = action == MailAction.investigate;
    final rule = MailRule(
      id: widget.rule?.id ?? '',
      name: name.trim(),
      action: action,
      accountId: account.isEmpty ? null : account,
      sender: sender.trim(),
      subject: subject.trim(),
      body: body.trim(),
      exclude: exclude.trim(),
      project: investigate ? project : null,
      skill: investigate ? skill : null,
      verificationKey: action == MailAction.notify ? '' : publicKey.trim(),
      mergeMinutes: merge,
      dailyLimit: action == MailAction.notify
          ? 5
          : int.tryParse(limit.trim()) ?? 5,
      enabled: enabled,
    );
    if (!save) {
      trial(rule);
      return;
    }
    if (enabled && !await _allowRule(context, rule)) return;
    if (mounted) await submit(() => controller.saveRule(rule));
  }

  Widget field(
    String label,
    String value,
    ValueChanged<String> update, {
    bool number = false,
  }) => TextFormField(
    key: ValueKey(label),
    initialValue: value,
    style: _style(14),
    decoration: _input(label),
    keyboardType: number ? TextInputType.number : TextInputType.text,
    inputFormatters: number ? [FilteringTextInputFormatter.digitsOnly] : null,
    onChanged: (value) => change(() => update(value)),
  );

  @override
  Widget build(BuildContext context) {
    final t = context.tr;
    final accounts = {
      '': t('全部邮箱', 'All accounts'),
      for (final a in controller.accounts) a.id: a.email,
    };
    accounts.putIfAbsent(account, () => t('邮箱已移除', 'Account removed'));
    final mergeField = _pick(t('相同告警合并窗口', 'Group matching alerts'), merge, {
      for (final n in {15, 30, 60, merge}) n: t('$n 分钟', '$n minutes'),
    }, (v) => change(() => merge = v));
    return _Panel(
      widget.rule == null
          ? t('新建自动化规则', 'New automation rule')
          : t('编辑自动化规则', 'Edit automation rule'),
      busy: busy,
      error: error,
      actions: [
        _button(
          t('试匹配', 'Test match'),
          () => process(save: false),
          icon: Icons.play_arrow_outlined,
        ),
        _button(t('取消', 'Cancel'), () => Navigator.pop(context)),
        _button(
          t('保存规则', 'Save rule'),
          () => process(save: true),
          primary: true,
        ),
      ],
      children: [
        field(t('规则名称', 'Rule name'), name, (v) => name = v),
        _section(t('当新邮件满足以下全部条件', 'When new mail meets all conditions')),
        _pair(
          _pick(
            t('收件邮箱', 'Account'),
            account,
            accounts,
            (v) => change(() => account = v),
          ),
          field(t('发件人地址', 'Sender address'), sender, (v) => sender = v),
        ),
        _pair(
          field(t('主题包含', 'Subject contains'), subject, (v) => subject = v),
          field(t('正文包含', 'Body contains'), body, (v) => body = v),
        ),
        field(
          t('排除主题包含', 'Exclude subjects containing'),
          exclude,
          (v) => exclude = v,
        ),
        _section(t('自动处理方式', 'Automatic action')),
        _pick(t('命中后', 'On match'), action, {
          for (final a in MailAction.values) a: _action(context, a),
        }, (v) => change(() => action = v)),
        if (action != MailAction.notify) ...[
          TextFormField(
            key: const ValueKey('mail-alert-public-key'),
            initialValue: publicKey,
            style: _style(14),
            enableSuggestions: false,
            autocorrect: false,
            decoration: _input(
              t('告警 Ed25519 公钥（可选）', 'Alert Ed25519 public key (optional)'),
            ).copyWith(hintText: t('Base64 公钥', 'Base64 public key')),
            onChanged: (v) => change(() => publicKey = v),
          ),
          Text(
            t(
              '只填写监控系统的 Base64 公钥，严禁填写私钥。自动处理告警需由监控系统按约定格式签名，邮件自报的身份不能作为凭据。公钥留空时，未验证的邮件仅通知。',
              'Use the monitoring system’s Base64 public key. Never enter a private key. Automatic alert processing requires a signature in the agreed format. The message’s own claims do not verify it. Without a key, unverified mail only triggers a notification.',
            ),
            style: _muted(13),
          ),
        ],
        if (action == MailAction.investigate)
          _ProjectFields(
            controller,
            project: project,
            skill: skill,
            onChanged: (p, s) => change(() {
              project = p;
              skill = s;
            }),
          ),
        if (action != MailAction.notify)
          _pair(
            mergeField,
            field(
              t('每日自动处理次数上限', 'Daily automatic run limit'),
              limit,
              (v) => limit = v,
              number: true,
            ),
          )
        else
          mergeField,
        _notice(_disclosure(context, action, int.tryParse(limit) ?? 0)),
        CheckboxListTile(
          contentPadding: EdgeInsets.zero,
          controlAffinity: ListTileControlAffinity.leading,
          value: enabled,
          onChanged: (v) => change(() => enabled = v ?? false),
          title: Text(
            t('保存后启用，仅处理新邮件', 'Enable on save for new mail only'),
            style: _style(14),
          ),
        ),
        if (hits case final results?)
          Semantics(
            key: preview,
            liveRegion: true,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 5,
              children: [
                Text(
                  t(
                    '${results.length} 封邮件符合条件',
                    'Matching messages: ${results.length}',
                  ),
                  style: _style(14, bold: true, color: AppColors.accent),
                ),
                Text(
                  t(
                    '仅在本地试匹配，未派发任务。验证通过不代表已经处理。',
                    'Local preview only. Verification does not mean a task has run.',
                  ),
                  style: _muted(),
                ),
                if (results.isNotEmpty)
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 230),
                    child: ListView.builder(
                      primary: false,
                      shrinkWrap: true,
                      itemCount: results.length,
                      itemBuilder: (context, index) {
                        final hit = results[index];
                        return Padding(
                          padding: const EdgeInsets.symmetric(vertical: 4),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                _subject(context, hit.mail),
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: _style(13),
                              ),
                              Text(
                                hit.verified
                                    ? t('已验证', 'Verified')
                                    : t(
                                        '发件人未验证，仅通知',
                                        'Unverified sender, notify only',
                                      ),
                                style: _muted(),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}

class _ProjectFields extends StatefulWidget {
  const _ProjectFields(
    this.controller, {
    required this.project,
    required this.skill,
    required this.onChanged,
  });
  final MailController controller;
  final String? project, skill;
  final void Function(String?, String?) onChanged;
  @override
  State<_ProjectFields> createState() => _ProjectFieldsState();
}

class _ProjectFieldsState extends State<_ProjectFields> {
  Future<Map<String, String>>? skills;

  void load() {
    final path = widget.project;
    skills = path == null || !widget.controller.projects.containsKey(path)
        ? null
        : widget.controller.skills(path);
  }

  @override
  void initState() {
    super.initState();
    load();
  }

  @override
  void didUpdateWidget(_ProjectFields oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.project != widget.project ||
        oldWidget.controller != widget.controller) {
      load();
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = context.tr;
    final path = widget.project;
    final projects = widget.controller.projects;
    if (projects.isEmpty) {
      return _notice(
        t('请先在工作台打开本地项目。', 'Open a local project in the workbench first.'),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 10,
      children: [
        _pick(t('关联项目', 'Project'), path ?? '', {
          '': t('选择项目', 'Choose project'),
          for (final entry in projects.entries)
            entry.key: '${entry.value} · ${entry.key}',
          if (path != null && !projects.containsKey(path))
            path: t('项目不可用', 'Project unavailable'),
        }, (v) => widget.onChanged(v.isEmpty ? null : v, null)),
        if (path != null) Text(path, style: _muted()),
        if (skills != null)
          FutureBuilder<Map<String, String>>(
            key: ValueKey(path),
            future: skills,
            builder: (context, snapshot) {
              if (snapshot.connectionState != ConnectionState.done) {
                return const Align(
                  alignment: Alignment.centerLeft,
                  child: _Busy(),
                );
              }
              final options = {
                '': t('不指定，使用通用调查', 'No skill, use default investigation'),
                ...?snapshot.data,
              };
              if (widget.skill case final skill?) {
                options.putIfAbsent(
                  skill,
                  () => t('$skill（不可用）', '$skill (unavailable)'),
                );
              }
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: _pick(
                          t('指定 Skill', 'Skill'),
                          widget.skill ?? '',
                          options,
                          (v) => widget.onChanged(path, v.isEmpty ? null : v),
                        ),
                      ),
                      IconButton(
                        tooltip: t('刷新 Skill', 'Refresh skills'),
                        onPressed: () => setState(load),
                        icon: const Icon(Icons.refresh, size: 18),
                      ),
                    ],
                  ),
                  if (snapshot.hasError)
                    Text(
                      snapshot.error is MailException
                          ? _failure(
                              context,
                              (snapshot.error as MailException).reason,
                            )
                          : t(
                              '无法读取 Skill，请刷新重试。',
                              'Could not read skills. Refresh to retry.',
                            ),
                      style: _muted(),
                    )
                  else if (widget.skill != null &&
                      !snapshot.data!.containsKey(widget.skill))
                    Text(
                      _failure(context, MailFailure.skillUnavailable),
                      style: _muted(),
                    )
                  else if (snapshot.data!.isEmpty)
                    Text(
                      t(
                        '未找到可用 Skill。请在项目的 .claude/skills 或用户配置目录的 skills 下添加「技能名/SKILL.md」，然后刷新。也可直接使用通用调查。',
                        'No available skills. Add <name>/SKILL.md under the project’s .claude/skills or your user configuration’s skills folder and refresh, or continue without a skill.',
                      ),
                      style: _muted(),
                    ),
                ],
              );
            },
          ),
      ],
    );
  }
}

class _Investigate extends StatefulWidget {
  const _Investigate(this.controller, this.message);
  final MailController controller;
  final MailMessage message;
  @override
  State<_Investigate> createState() => _InvestigateState();
}

class _InvestigateState extends State<_Investigate> with _Submit<_Investigate> {
  @override
  MailController get controller => widget.controller;
  String? project, skill;

  Future<void> start() async {
    final path = project;
    if (path == null || !controller.projects.containsKey(path)) return;
    await submit(() async {
      final run = await controller.investigate(
        widget.message,
        project: path,
        skill: skill,
      );
      if (run == null || !mounted || ModalRoute.isCurrentOf(context) != true) {
        return false;
      }
      return controller.openSession(run);
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = context.tr;
    final message = widget.message;
    return _Panel(
      t('新建只读调查', 'New read-only investigation'),
      drawer: false,
      busy: busy,
      error: error,
      actions: [
        _button(t('取消', 'Cancel'), () => Navigator.pop(context)),
        _button(
          t('开始调查', 'Start investigation'),
          controller.projects.containsKey(project) ? start : null,
          primary: true,
        ),
      ],
      children: [
        Text(_subject(context, message), style: _style(15, bold: true)),
        Text(message.sender, style: _muted(13)),
        _ProjectFields(
          controller,
          project: project,
          skill: skill,
          onChanged: (p, s) => setState(() {
            project = p;
            skill = s;
          }),
        ),
        _notice(
          t(
            '将把邮件主题、正文、匹配的源码片段和所选 Skill 的内容发送给 $mailModelLabel，可能产生模型费用。只读调查，不改代码。',
            'The email subject, body, matching code excerpts and selected skill go to $mailModelLabel. Model charges may apply. Read-only, no code changes.',
          ),
        ),
      ],
    );
  }
}
