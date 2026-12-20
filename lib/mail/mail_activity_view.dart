part of 'mail_center.dart';

Widget _status(BuildContext context, MailStatus status) {
  final t = context.tr;
  final (label, color) = switch (status) {
    MailStatus.notified => (t('已通知', 'Notified'), AppColors.textMuted),
    MailStatus.investigating => (t('调查中', 'Investigating'), AppColors.accent),
    MailStatus.pending => (t('待确认', 'Pending'), AppColors.caution),
    MailStatus.confirmed => (t('方案已确认', 'Confirmed'), AppColors.added),
    MailStatus.deferred => (t('已搁置', 'Deferred'), AppColors.textMuted),
    MailStatus.failed => (t('调查失败', 'Failed'), AppColors.removed),
    MailStatus.summary => (t('已摘要', 'Summarized'), AppColors.accent),
    MailStatus.recovered => (t('已恢复', 'Recovered'), AppColors.added),
  };
  return Row(
    mainAxisSize: MainAxisSize.min,
    spacing: 6,
    children: [
      _dot(color),
      Flexible(
        child: Text(
          label,
          style: _style(12, color: color, bold: true),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ),
    ],
  );
}

class _Page extends StatelessWidget {
  const _Page({
    required this.title,
    required this.action,
    required this.description,
    required this.count,
    required this.builder,
    required this.empty,
    this.footer,
  });
  final String title, description, empty;
  final Widget action;
  final Widget? footer;
  final int count;
  final IndexedWidgetBuilder builder;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final inset = box.maxWidth < 540
          ? 18.0
          : (box.maxWidth * .04).clamp(24.0, 56.0);
      return Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1190),
          child: ListView.builder(
            padding: EdgeInsets.fromLTRB(inset, 27, inset, 40),
            itemCount: count + 2,
            itemBuilder: (context, index) {
              if (index == 0) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Wrap(
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      runSpacing: 10,
                      children: [
                        Text(title, style: _style(23, bold: true)),
                        action,
                      ],
                    ),
                    const SizedBox(height: 8),
                    Text(description, style: _muted(14)),
                    const SizedBox(height: 24),
                    if (count == 0) Text(empty, style: _style(14)),
                  ],
                );
              }
              if (index > count) {
                return Padding(
                  padding: const EdgeInsets.only(top: 18),
                  child: Align(alignment: Alignment.centerLeft, child: footer),
                );
              }
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [builder(context, index - 1), _line()],
              );
            },
          ),
        ),
      );
    },
  );
}

class _Activity extends StatelessWidget {
  const _Activity(
    this.controller, {
    required this.onSource,
    required this.onRules,
    required this.onSessionOpened,
  });
  final MailController controller;
  final ValueChanged<MailMessage> onSource;
  final VoidCallback onRules, onSessionOpened;

  @override
  Widget build(BuildContext context) {
    final t = context.tr;
    final messages = {for (final m in controller.messages) m.key: m};
    final runs = controller.incidents.toList()
      ..sort((a, b) => b.created.compareTo(a.created));
    return _Page(
      title: t('运行记录', 'Run history'),
      action: _button(
        t('查看规则', 'View rules'),
        onRules,
        icon: Icons.bolt_outlined,
      ),
      description: t(
        '查看规则命中、合并邮件和方案状态。选择一条记录可查看原邮件。',
        'Review rule matches, grouped messages and proposals. Select a run to view its source.',
      ),
      count: runs.length,
      empty: t('暂无运行记录。', 'No runs yet.'),
      builder: (context, index) {
        final i = runs[index];
        final sources =
            i.messageKeys.map((key) => messages[key]).nonNulls.toList()
              ..sort((a, b) => b.received.compareTo(a.received));
        final source = sources.firstOrNull;
        void details() =>
            _review(context, controller, i, source, onSessionOpened);
        final info = Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 5,
          children: [
            Text(
              source == null ? i.rule.name : _subject(context, source),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: _style(14, bold: true),
            ),
            Text(
              [
                if (source != null) i.rule.name,
                if (i.rule.project case final path?) _project(controller, path),
                if (i.messageKeys.length > 1)
                  t(
                    '合并了 ${i.messageKeys.length} 封邮件',
                    '${i.messageKeys.length} grouped messages',
                  ),
                if (source == null) t('本地无原邮件', 'Source unavailable'),
              ].join(' · '),
              style: _muted(13),
            ),
          ],
        );
        final meta = Wrap(
          spacing: 14,
          runSpacing: 4,
          children: [
            Text(_when(context, i.created), style: _muted()),
            _status(context, i.status),
          ],
        );
        return InkWell(
          onTap: source == null ? details : () => onSource(source),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 18),
            child: Row(
              spacing: 8,
              children: [
                Expanded(
                  child: LayoutBuilder(
                    builder: (_, box) => box.maxWidth < 620
                        ? Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            spacing: 7,
                            children: [meta, info],
                          )
                        : Row(
                            spacing: 16,
                            children: [
                              SizedBox(width: 245, child: meta),
                              Expanded(child: info),
                            ],
                          ),
                  ),
                ),
                if (source != null)
                  _icon(
                    i.plan.isEmpty
                        ? t('查看运行详情', 'View run details')
                        : t('查看修改方案', 'Review proposal'),
                    Icons.description_outlined,
                    details,
                  ),
                Icon(Icons.chevron_right, color: AppColors.textMuted, size: 18),
              ],
            ),
          ),
        );
      },
    );
  }
}

Widget _reportText(String text) {
  final style = _style(14).copyWith(height: 1.65);
  if (!text.contains(RegExp(r'[`*#\n\[|_]'))) {
    return SelectableText(text, style: style);
  }
  return SelectionArea(child: MarkdownView(text, style: style));
}

class _RunCard extends StatelessWidget {
  const _RunCard(this.controller, this.run, this.message, this.onSessionOpened);
  final MailController controller;
  final MailIncident run;
  final MailMessage? message;
  final VoidCallback onSessionOpened;

  Future<void> open(BuildContext context) async {
    if (await controller.openSession(run) && context.mounted) {
      onSessionOpened();
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = context.tr;
    final rule = run.rule;
    final title = switch (run.status) {
      MailStatus.notified => t('邮件通知', 'Mail notification'),
      MailStatus.summary => t('邮件摘要', 'Mail summary'),
      MailStatus.recovered => t('恢复通知', 'Recovery notification'),
      _ => t('只读调查', 'Read-only investigation'),
    };
    return DecoratedBox(
      decoration: BoxDecoration(
        color: AppColors.bubbleFill,
        border: Border.all(color: AppColors.bubbleBorder()),
        borderRadius: BorderRadius.circular(11),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.all(18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 12,
              children: [
                Wrap(
                  spacing: 10,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Icon(
                      Icons.auto_awesome_outlined,
                      size: 19,
                      color: AppColors.accent,
                    ),
                    Text(title, style: _style(15, bold: true)),
                    _status(context, run.status),
                    if (run.sessionId?.isNotEmpty == true)
                      _button(
                        t('打开项目会话', 'Open project session'),
                        () => open(context),
                        icon: Icons.north_east,
                      ),
                  ],
                ),
                if (run.finding.isNotEmpty) _reportText(run.finding),
                Text(
                  [
                    if (rule.name != message?.subject) rule.name,
                    if (rule.project case final path?)
                      _project(controller, path),
                    ?rule.skill,
                  ].join(' · '),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: _muted(13),
                ),
              ],
            ),
          ),
          if (run.plan.isNotEmpty || run.status == MailStatus.pending) ...[
            _line(),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 16),
              child: Wrap(
                alignment: WrapAlignment.spaceBetween,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    t('未修改任何项目文件', 'No project files changed'),
                    style: _muted(13),
                  ),
                  _button(
                    t('查看修改方案', 'Review proposal'),
                    () => _review(
                      context,
                      controller,
                      run,
                      message,
                      onSessionOpened,
                    ),
                    icon: Icons.arrow_forward,
                    primary: true,
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

Future<void> _review(
  BuildContext context,
  MailController controller,
  MailIncident run,
  MailMessage? message,
  VoidCallback onSessionOpened,
) =>
    _show<bool>(context, _Review(controller, run.id, message, onSessionOpened));

class _Review extends StatefulWidget {
  const _Review(this.controller, this.id, this.message, this.onSessionOpened);
  final MailController controller;
  final String id;
  final MailMessage? message;
  final VoidCallback onSessionOpened;
  @override
  State<_Review> createState() => _ReviewState();
}

class _ReviewState extends State<_Review> with _Submit<_Review> {
  @override
  MailController get controller => widget.controller;
  MailIncident? get current =>
      controller.incidents.where((i) => i.id == widget.id).firstOrNull;

  Future<void> confirm(MailIncident reviewed) async {
    final t = context.tr;
    if (!await _ask(
          context,
          t('确认这份修改方案？', 'Confirm this proposal?'),
          t(
            '确认只会更新方案状态。不会写入代码、运行测试或启动实施。',
            'Confirmation only records your decision. It does not write code, run tests or start implementation.',
          ),
          t('确认方案', 'Confirm proposal'),
        ) ||
        !mounted) {
      return;
    }
    final run = current;
    if (run == null ||
        run.status != MailStatus.pending ||
        run.plan != reviewed.plan ||
        run.finding != reviewed.finding) {
      setState(
        () => error = t(
          '方案已更新，请重新查看。',
          'This proposal changed. Review it again.',
        ),
      );
      return;
    }
    await submit(() => controller.confirm(run.id));
  }

  Future<void> open(MailIncident run) async {
    if (await submit(() => controller.openSession(run)) && mounted) {
      widget.onSessionOpened();
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller,
    builder: (context, _) {
      final t = context.tr;
      final run = current;
      final title = run?.plan.isNotEmpty == true
          ? t('修改方案', 'Proposal')
          : t('运行详情', 'Run details');
      if (run == null) {
        return _Panel(
          title,
          actions: [],
          children: [Text(t('该记录已不存在。', 'This run is no longer available.'))],
        );
      }
      final message = widget.message;
      return _Panel(
        title,
        busy: busy,
        error: error,
        actions: [
          if (run.status == MailStatus.pending)
            _button(
              t('暂不处理', 'Defer'),
              () => submit(() => controller.defer(run.id)),
            ),
          if (run.sessionId?.isNotEmpty == true)
            _button(
              t('调查会话', 'Investigation session'),
              () => open(run),
              icon: Icons.chat_bubble_outline,
            ),
          if (run.status == MailStatus.pending && run.plan.isNotEmpty)
            _button(
              t('确认方案…', 'Confirm proposal…'),
              () => confirm(run),
              primary: true,
            ),
        ],
        children: [
          Text(
            [
              if (run.rule.project case final path?) _project(controller, path),
              run.rule.name,
              ?run.rule.skill,
            ].join('  ›  '),
            style: _muted(13),
          ),
          Text(
            message == null ? run.rule.name : _subject(context, message),
            style: _style(22, bold: true),
          ),
          _status(context, run.status),
          _section(
            run.rule.action == MailAction.investigate
                ? t('调查依据', 'Investigation findings')
                : t('处理结果', 'Result'),
          ),
          if (message != null) ...[
            Text(
              '${message.sender} · ${_when(context, message.received)}',
              style: _muted(13),
            ),
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: Text(t('查看原邮件', 'View source message'), style: _style(13)),
              children: [
                Align(
                  alignment: Alignment.centerLeft,
                  child: SelectableText(message.body, style: _style(14)),
                ),
              ],
            ),
          ],
          if (run.finding.isNotEmpty) _reportText(run.finding),
          if (run.plan.isNotEmpty) ...[
            _section(t('建议改动', 'Proposed changes')),
            _reportText(run.plan),
            _notice(
              t(
                '本次调查只读。确认仅记录决定，不写入代码。实施需要另行授权。',
                'This investigation is read-only. Confirming records your decision without writing code. Implementation needs separate authorization.',
              ),
            ),
          ],
        ],
      );
    },
  );
}
