part of 'mail_center.dart';

enum _Filter { all, unread, starred, linked, attachments }

class _Entry {
  const _Entry(this.message, this.incident)
    : assert(message != null || incident != null);
  final MailMessage? message;
  final MailIncident? incident;
  String get key =>
      incident == null ? 'mail:${message!.key}' : 'run:${incident!.id}';
  DateTime get date => message?.received ?? incident!.created;
  String title(BuildContext context) =>
      message == null ? incident!.rule.name : _subject(context, message!);
}

class _Inbox extends StatefulWidget {
  const _Inbox({
    super.key,
    required this.controller,
    required this.pending,
    required this.onInbox,
    required this.onSessionOpened,
  });
  final MailController controller;
  final bool pending;
  final VoidCallback onInbox, onSessionOpened;
  @override
  State<_Inbox> createState() => _InboxState();
}

class _InboxState extends State<_Inbox> {
  final query = TextEditingController();
  final searchFocus = FocusNode();
  final listScroll = ScrollController();
  final currentRow = GlobalKey();
  MailController get controller => widget.controller;
  String? account, selected, sourceKey;
  String folder = 'inbox';
  _Filter filter = _Filter.all;
  bool reading = false;
  List<_Entry> items = [];
  int index = -1;
  Map<String, MailMessage> byKey = {};

  @override
  void didUpdateWidget(_Inbox oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.pending != widget.pending ||
        oldWidget.controller != controller) {
      clear();
    } else if (account != null &&
        !controller.accounts.any((a) => a.id == account)) {
      account = null;
      folder = 'inbox';
    } else if (folder.isNotEmpty &&
        !controller.accounts.any(
          (a) => a.id == account && a.folders.any((f) => f.id == folder),
        )) {
      folder = 'inbox';
    }
  }

  @override
  void dispose() {
    query.dispose();
    searchFocus.dispose();
    listScroll.dispose();
    super.dispose();
  }

  void clear() {
    query.clear();
    account = null;
    folder = 'inbox';
    filter = _Filter.all;
    selected = null;
    sourceKey = null;
    reading = false;
    if (listScroll.hasClients) listScroll.jumpTo(0);
  }

  void reset() => setState(clear);

  void search() {
    setState(() => reading = false);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      searchFocus.requestFocus();
      query.selection = TextSelection(
        baseOffset: 0,
        extentOffset: query.text.length,
      );
    });
  }

  bool back() {
    if (searchFocus.hasFocus) {
      searchFocus.unfocus();
    } else if (reading) {
      setState(() => reading = false);
      reveal();
    } else {
      return false;
    }
    return true;
  }

  bool move(int delta) {
    if (searchFocus.hasFocus || items.isEmpty) return false;
    final next = index + delta;
    if (next >= 0 && next < items.length) open(items[next]);
    return true;
  }

  void reveal() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !listScroll.hasClients || index < 0) return;
      final row = currentRow.currentContext;
      if (row != null) {
        Scrollable.ensureVisible(
          row,
          alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
        );
        Scrollable.ensureVisible(
          row,
          alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtStart,
        );
      } else if (items.length > 1) {
        listScroll.jumpTo(
          listScroll.position.maxScrollExtent * index / (items.length - 1),
        );
      }
    });
  }

  void refilter({String? accountId, _Filter? pick}) {
    setState(() {
      if (accountId != null) {
        account = accountId.isEmpty ? null : accountId;
        folder = 'inbox';
      }
      if (pick != null) filter = pick;
      selected = null;
      sourceKey = null;
      reading = false;
    });
    if (listScroll.hasClients) listScroll.jumpTo(0);
  }

  void openSource(MailMessage message) {
    setState(() {
      clear();
      account = message.accountId;
      folder = message.folderId;
      items = visible();
    });
    final row = items
        .where(
          (e) =>
              e.message?.key == message.key ||
              e.incident?.messageKeys.contains(message.key) == true,
        )
        .firstOrNull;
    if (row != null) open(row, source: message);
  }

  void open(_Entry item, {MailMessage? source}) {
    searchFocus.unfocus();
    final message = source ?? item.message;
    setState(() {
      selected = item.key;
      sourceKey = message?.key;
      reading = true;
    });
    if (filter != _Filter.unread && message != null && message.unread) {
      controller.mark(message, unread: false);
    }
    reveal();
  }

  // Search individual messages first. Consolidating an incident before filtering
  // would hide a match in an earlier alert, or in a different mailbox.
  List<_Entry> visible() {
    final keyword = query.text.toLowerCase().trim();
    bool match(MailMessage m, MailIncident? i) {
      if (account != null && account != m.accountId) return false;
      if (!widget.pending && folder.isNotEmpty && m.folderId != folder) {
        return false;
      }
      final matchesFilter = switch (filter) {
        _Filter.all => true,
        _Filter.unread => m.unread,
        _Filter.starred => m.starred,
        _Filter.linked => i?.rule.project != null,
        _Filter.attachments => m.attachments.isNotEmpty,
      };
      if (!matchesFilter) return false;
      if (keyword.isEmpty) return true;
      return [
        m.subject,
        m.sender,
        m.name,
        m.body,
        ...m.attachments,
        if (i?.rule.project case final path?) _project(controller, path),
      ].any((s) => s.toLowerCase().contains(keyword));
    }

    final incidents = controller.incidents.toList()
      ..sort((a, b) => b.created.compareTo(a.created));
    byKey = {for (final mail in controller.messages) mail.key: mail};
    final source = byKey[sourceKey];
    if (source != null &&
        !match(
          source,
          incidents
              .where((i) => i.messageKeys.contains(source.key))
              .firstOrNull,
        )) {
      sourceKey = null;
    }
    if (widget.pending) {
      final rows = <_Entry>[];
      for (final i in pendingProposals(incidents)) {
        final sources = i.messageKeys.map((key) => byKey[key]).nonNulls;
        final hits = sources.where((m) => match(m, i)).toList()
          ..sort((a, b) => b.received.compareTo(a.received));
        if (hits.isNotEmpty ||
            (sources.isEmpty &&
                account == null &&
                filter == _Filter.all &&
                i.rule.name.toLowerCase().contains(keyword))) {
          rows.add(_Entry(hits.firstOrNull, i));
        }
      }
      return rows..sort((a, b) => b.date.compareTo(a.date));
    }
    final latest = {
      for (final i in incidents.reversed)
        for (final key in i.messageKeys) key: i,
    };
    final seen = <String>{};
    return [
      for (final m in controller.messages)
        if (match(m, latest[m.key]) &&
            (latest[m.key] == null || seen.add(latest[m.key]!.id)))
          _Entry(m, latest[m.key]),
    ];
  }

  @override
  Widget build(BuildContext context) {
    items = visible();
    index = items.indexWhere((e) => e.key == selected);
    if (index < 0) {
      reading = false;
      sourceKey = null;
      if (items.isNotEmpty) index = 0;
      selected = items.firstOrNull?.key;
    }
    return LayoutBuilder(
      builder: (context, box) {
        final narrow = box.maxWidth < 790;
        final current = index < 0 ? null : items[index];
        if (narrow) {
          return reading && current != null
              ? reader(context, current, true)
              : list(context);
        }
        return Row(
          children: [
            SizedBox(
              width: (box.maxWidth * .31).clamp(310, 415),
              child: list(context),
            ),
            VerticalDivider(width: 1, color: AppColors.partBorder),
            Expanded(
              child: current == null
                  ? Center(
                      child: Text(
                        context.tr('选择一封邮件查看详情', 'Select a message to read'),
                        style: _muted(14),
                      ),
                    )
                  : reader(context, current, false),
            ),
          ],
        );
      },
    );
  }

  Widget folderPicker(BuildContext context, MailAccount? current) {
    final t = context.tr;
    final accounts = current == null ? controller.accounts : [current];
    final counts = <(String, String), int>{};
    for (final m in controller.messages) {
      if (m.unread) {
        counts.update(
          (m.accountId, m.folderId),
          (n) => n + 1,
          ifAbsent: () => 1,
        );
      }
    }
    final inbox = t('收件箱', 'Inbox');
    final all = t('所有文件夹', 'All folders');
    final title = folder.isEmpty
        ? all
        : folder == 'inbox'
        ? inbox
        : current?.folders.where((f) => f.id == folder).firstOrNull?.name ??
              inbox;
    return PopupMenuButton<(String?, String)>(
      tooltip: t('选择邮件分组', 'Choose folder'),
      onSelected: (choice) {
        account = choice.$1;
        folder = choice.$2;
        refilter();
      },
      itemBuilder: (_) => [
        PopupMenuItem(value: (account, 'inbox'), child: Text(inbox)),
        PopupMenuItem(value: (account, ''), child: Text(all)),
        for (final a in accounts) ...[
          if (accounts.length > 1)
            PopupMenuItem(
              enabled: false,
              child: Text(a.email, style: _muted()),
            ),
          for (final f in a.folders.where((f) => !f.inbox))
            PopupMenuItem(
              value: (a.id, f.id),
              child: Row(
                children: [
                  Icon(
                    Icons.folder_outlined,
                    size: 16,
                    color: AppColors.textMuted,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      f.name,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (counts[(a.id, f.id)] case final n?)
                    Text('  $n', style: _muted()),
                ],
              ),
            ),
        ],
      ],
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(
          children: [
            Icon(Icons.folder_outlined, size: 17, color: AppColors.textMuted),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                title,
                style: _style(13),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            const Icon(Icons.expand_more, size: 16),
          ],
        ),
      ),
    );
  }

  Widget list(BuildContext context) {
    final t = context.tr;
    final accounts = controller.accounts;
    final current = accounts.where((a) => a.id == account).firstOrNull;
    final filters = {
      _Filter.all: t('全部邮件', 'All mail'),
      _Filter.unread: t('仅未读', 'Unread'),
      _Filter.starred: t('已加星', 'Starred'),
      _Filter.linked: t('已关联项目', 'Linked to project'),
      _Filter.attachments: t('带附件', 'With attachments'),
    };
    final filtered =
        query.text.isNotEmpty || account != null || filter != _Filter.all;
    final unread = items.where((item) => item.message?.unread == true).length;
    final count = items.length;
    final all = t('全部邮箱', 'All accounts');
    return Material(
      color: Color.lerp(AppColors.background, AppColors.code, .25),
      textStyle: _style(14),
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 16),
            child: Column(
              spacing: 9,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: PopupMenuButton<String>(
                        tooltip: t('选择邮箱', 'Choose account'),
                        initialValue: account ?? '',
                        onSelected: (id) => refilter(accountId: id),
                        itemBuilder: (_) => [
                          PopupMenuItem(value: '', child: Text(all)),
                          for (final a in accounts)
                            PopupMenuItem(
                              value: a.id,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    _provider(context, a.provider),
                                    style: _style(13, bold: true),
                                  ),
                                  Text(
                                    a.email,
                                    style: _muted(),
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ],
                              ),
                            ),
                        ],
                        child: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 8),
                          child: Row(
                            spacing: 8,
                            children: [
                              Icon(
                                Icons.inbox_outlined,
                                size: 18,
                                color: AppColors.text,
                              ),
                              Flexible(
                                child: Text(
                                  current?.email ?? all,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: _style(14, bold: true),
                                ),
                              ),
                              const Icon(Icons.expand_more, size: 16),
                            ],
                          ),
                        ),
                      ),
                    ),
                    PopupMenuButton<_Filter>(
                      tooltip: t('筛选邮件', 'Filter mail'),
                      initialValue: filter,
                      icon: Icon(
                        Icons.tune,
                        size: 18,
                        color: filter == _Filter.all
                            ? AppColors.textMuted
                            : AppColors.accent,
                      ),
                      onSelected: (v) => refilter(pick: v),
                      itemBuilder: (_) => [
                        for (final f in filters.entries)
                          CheckedPopupMenuItem(
                            value: f.key,
                            checked: filter == f.key,
                            child: Text(f.value),
                          ),
                      ],
                    ),
                  ],
                ),
                if (!widget.pending &&
                    accounts.any((a) => a.folders.length > 1))
                  folderPicker(context, current),
                TextField(
                  controller: query,
                  focusNode: searchFocus,
                  style: _style(13),
                  onChanged: (_) => refilter(),
                  onSubmitted: (_) {
                    if (index >= 0) open(items[index]);
                  },
                  decoration: _input(t('搜索邮件、发件人', 'Search mail or sender'))
                      .copyWith(
                        fillColor: AppColors.bubbleFill,
                        floatingLabelBehavior: FloatingLabelBehavior.never,
                        prefixIcon: Icon(
                          Icons.search,
                          color: AppColors.textMuted,
                          size: 17,
                        ),
                        prefixIconConstraints: const BoxConstraints(
                          minWidth: 35,
                        ),
                        suffixIconConstraints: const BoxConstraints(
                          maxHeight: 37,
                          maxWidth: 52,
                        ),
                        suffixIcon: query.text.isEmpty
                            ? Center(
                                child: Text(
                                  Theme.of(context).platform ==
                                          TargetPlatform.macOS
                                      ? '⌘ K'
                                      : 'Ctrl K',
                                  style: _muted(),
                                ),
                              )
                            : _icon(t('清除搜索', 'Clear search'), Icons.close, () {
                                query.clear();
                                refilter();
                              }),
                      ),
                ),
                if (filter != _Filter.all)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: _button(
                      filters[filter]!,
                      () => refilter(pick: _Filter.all),
                      icon: Icons.close,
                    ),
                  ),
              ],
            ),
          ),
          Expanded(
            child: items.isEmpty
                ? Center(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.all(14),
                      child: Column(
                        children: [
                          Icon(
                            Icons.inbox_outlined,
                            size: 30,
                            color: AppColors.textMuted,
                          ),
                          const SizedBox(height: 10),
                          Text(
                            filtered
                                ? t('没有匹配的邮件', 'No matching mail')
                                : widget.pending
                                ? t('当前没有待确认方案', 'No proposals to review')
                                : t('收件箱为空', 'Inbox is empty'),
                            style: _style(14, bold: true),
                          ),
                          if (filtered)
                            _button(t('清除筛选', 'Clear filters'), reset)
                          else if (widget.pending)
                            _button(
                              t('返回收件箱', 'Back to inbox'),
                              widget.onInbox,
                            ),
                        ],
                      ),
                    ),
                  )
                : ListView.builder(
                    controller: listScroll,
                    padding: const EdgeInsets.symmetric(horizontal: 9),
                    itemCount: items.length,
                    itemBuilder: (context, i) {
                      final item = items[i];
                      final date = item.date.toLocal();
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (i == 0 ||
                              !DateUtils.isSameDay(
                                date,
                                items[i - 1].date.toLocal(),
                              ))
                            Padding(
                              padding: const EdgeInsets.fromLTRB(11, 8, 0, 6),
                              child: Text(_day(context, date), style: _muted()),
                            ),
                          _Envelope(
                            key: index == i ? currentRow : ValueKey(item.key),
                            item: item,
                            controller: controller,
                            selected: index == i,
                            onTap: () => open(item),
                          ),
                        ],
                      );
                    },
                  ),
          ),
          _line(),
          Padding(
            padding: const EdgeInsets.only(left: 16, right: 10),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    widget.pending
                        ? t('$count 份待确认方案', '$count pending')
                        : t(
                            '$count 组邮件 · $unread 组未读',
                            '$count threads · $unread unread',
                          ),
                    style: _muted(),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                Flexible(
                  child: _button(
                    t('添加邮箱', 'Add account'),
                    () => _add(context, controller),
                    icon: Icons.add,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget reader(BuildContext context, _Entry item, bool narrow) {
    final t = context.tr;
    final i = item.incident;
    final m = i != null && i.messageKeys.contains(sourceKey)
        ? byKey[sourceKey] ?? item.message
        : item.message;
    final rule = controller.rules.where((r) => r.id == i?.rule.id).firstOrNull;
    final sources =
        i?.messageKeys.map((key) => byKey[key]).nonNulls.toList() ?? [];
    final account = controller.accounts
        .where((a) => a.id == m?.accountId)
        .firstOrNull;
    final project = i?.rule.project;
    void edit() => _editRule(
      context,
      controller,
      rule: rule,
      source: rule == null ? m : null,
    );
    final ruleName = rule?.name ?? t('从邮件新建规则', 'Create rule from message');
    return LayoutBuilder(
      builder: (context, box) {
        final compact = box.maxWidth < 510;
        final gutter = compact ? 16.0 : (box.maxWidth * .048).clamp(24.0, 48.0);
        return Column(
          children: [
            Padding(
              padding: EdgeInsets.symmetric(
                horizontal: gutter - 8,
                vertical: 8,
              ),
              child: Row(
                children: [
                  if (narrow)
                    _icon(
                      t('返回邮件列表', 'Back to messages'),
                      Icons.arrow_back,
                      back,
                    ),
                  if (project != null && !compact)
                    Flexible(
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        spacing: 7,
                        children: [
                          Icon(
                            Icons.folder_outlined,
                            color: AppColors.textMuted,
                            size: 16,
                          ),
                          Flexible(
                            child: Text(
                              _project(controller, project),
                              style: _muted(13),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          Icon(
                            Icons.chevron_right,
                            color: AppColors.textMuted,
                            size: 15,
                          ),
                        ],
                      ),
                    ),
                  Expanded(
                    flex: 2,
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: m == null
                          ? const SizedBox()
                          : compact
                          ? _icon(ruleName, Icons.bolt_outlined, edit)
                          : _button(ruleName, edit, icon: Icons.bolt_outlined),
                    ),
                  ),
                  if (m != null) ...[
                    _icon(
                      m.starred ? t('取消星标', 'Unstar') : t('加星标', 'Star'),
                      m.starred ? Icons.star : Icons.star_outline,
                      () => controller.mark(m, starred: !m.starred),
                      color: m.starred ? AppColors.accent : null,
                    ),
                    _icon(
                      m.unread
                          ? t('标为已读', 'Mark read')
                          : t('标为未读', 'Mark unread'),
                      m.unread ? Icons.drafts_outlined : Icons.mail_outline,
                      () => controller.mark(m, unread: !m.unread),
                    ),
                  ],
                  if (box.maxWidth >= 340) ...[
                    _icon(
                      t('上一封邮件', 'Previous message'),
                      Icons.keyboard_arrow_up,
                      index <= 0 ? null : () => move(-1),
                    ),
                    _icon(
                      t('下一封邮件', 'Next message'),
                      Icons.keyboard_arrow_down,
                      index == items.length - 1 ? null : () => move(1),
                    ),
                  ],
                ],
              ),
            ),
            _line(),
            Expanded(
              child: Align(
                alignment: Alignment.topCenter,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 910),
                  child: ListView(
                    key: ValueKey((item.key, m?.key)),
                    primary: false,
                    padding: EdgeInsets.fromLTRB(
                      gutter,
                      compact ? 20 : 27,
                      gutter,
                      40,
                    ),
                    children: [
                      SelectableText(
                        m == null ? item.title(context) : _subject(context, m),
                        style: _style(compact ? 20 : 23, bold: true),
                      ),
                      if (m != null) ...[
                        const SizedBox(height: 21),
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          spacing: 13,
                          children: [
                            _Avatar(m, large: true),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                spacing: 3,
                                children: [
                                  Wrap(
                                    spacing: 8,
                                    crossAxisAlignment:
                                        WrapCrossAlignment.center,
                                    children: [
                                      if (m.name.trim().isNotEmpty)
                                        Text(
                                          m.name,
                                          style: _style(14, bold: true),
                                        ),
                                      SelectableText(
                                        m.sender,
                                        style: _style(
                                          13,
                                          bold: m.name.trim().isEmpty,
                                        ),
                                      ),
                                      if (_verified(controller, m, i?.rule))
                                        Tooltip(
                                          message: t(
                                            '发件人已验证',
                                            'Verified sender',
                                          ),
                                          child: Icon(
                                            Icons.verified_user_outlined,
                                            size: 15,
                                            color: AppColors.added,
                                          ),
                                        ),
                                    ],
                                  ),
                                  if (account != null)
                                    SelectableText(
                                      t(
                                        '发给 ${account.email}',
                                        'To ${account.email}',
                                      ),
                                      style: _muted(13),
                                    ),
                                  if (compact)
                                    Text(
                                      _when(context, m.received),
                                      style: _muted(),
                                    ),
                                ],
                              ),
                            ),
                            if (!compact)
                              Text(_when(context, m.received), style: _muted()),
                          ],
                        ),
                        if (!_verified(controller, m, i?.rule))
                          Padding(
                            padding: const EdgeInsets.only(top: 12),
                            child: Text(
                              t(
                                '发件人未验证，自动化规则仅通知。',
                                'Unverified sender. Rules only notify for this message.',
                              ),
                              style: _style(13, color: AppColors.caution),
                            ),
                          ),
                        const SizedBox(height: 20),
                        _line(),
                        const SizedBox(height: 22),
                        // Render provider data as inert, selectable text. Never interpret
                        // message HTML, Markdown, remote resources or attachment paths.
                        SelectableText(
                          m.body.isEmpty
                              ? t('（无正文）', '(Empty message)')
                              : m.body,
                          style: _style(15).copyWith(height: 1.8),
                        ),
                        if (m.attachments.isNotEmpty) ...[
                          _section(t('附件（仅文件名）', 'Attachments (names only)')),
                          for (final filename in m.attachments)
                            Padding(
                              padding: const EdgeInsets.only(top: 6),
                              child: Row(
                                spacing: 6,
                                children: [
                                  Icon(
                                    Icons.attach_file,
                                    color: AppColors.textMuted,
                                    size: 15,
                                  ),
                                  Expanded(
                                    child: Text(filename, style: _muted(13)),
                                  ),
                                ],
                              ),
                            ),
                        ],
                        if (sources.length > 1)
                          ExpansionTile(
                            tilePadding: EdgeInsets.zero,
                            dense: true,
                            title: Text(
                              t(
                                '已合并 ${sources.length} 封同类邮件',
                                '${sources.length} grouped messages',
                              ),
                              style: _style(13, bold: true),
                            ),
                            leading: Icon(
                              Icons.layers_outlined,
                              size: 16,
                              color: AppColors.textMuted,
                            ),
                            children: [
                              for (final source in sources)
                                ListTile(
                                  dense: true,
                                  selected: source.key == m.key,
                                  title: Text(
                                    _subject(context, source),
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  subtitle: Text(
                                    _when(context, source.received),
                                  ),
                                  onTap: () => open(item, source: source),
                                ),
                            ],
                          ),
                      ] else
                        Text(
                          t(
                            '原邮件已不在本地。',
                            'The original message is no longer available locally.',
                          ),
                        ),
                      const SizedBox(height: 26),
                      if (i != null)
                        _RunCard(controller, i, m, widget.onSessionOpened),
                      if (m != null && i?.status != MailStatus.investigating)
                        Padding(
                          padding: const EdgeInsets.only(top: 12),
                          child: Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              _button(
                                i?.sessionId != null &&
                                        i?.status != MailStatus.failed &&
                                        i?.status != MailStatus.notified
                                    ? t(
                                        '重新用 AI 调查',
                                        'Investigate again with AI',
                                      )
                                    : t('关联项目并调查', 'Investigate in project'),
                                () async {
                                  final opened = await _show<bool>(
                                    context,
                                    _Investigate(controller, m),
                                  );
                                  if (opened == true && mounted) {
                                    widget.onSessionOpened();
                                  }
                                },
                                icon: Icons.auto_awesome_outlined,
                                primary: true,
                              ),
                              _button(
                                t('新建规则', 'New rule'),
                                () => _editRule(context, controller, source: m),
                                icon: Icons.bolt_outlined,
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _Avatar extends StatelessWidget {
  const _Avatar(this.message, {this.large = false});
  final MailMessage message;
  final bool large;
  @override
  Widget build(BuildContext context) {
    final name = message.name.trim().isEmpty
        ? message.sender.trim()
        : message.name.trim();
    final color = [
      AppColors.accent,
      AppColors.added,
      AppColors.inlineCode,
      AppColors.caution,
    ][message.sender.hashCode % 4];
    return ExcludeSemantics(
      child: Container(
        width: large ? 43 : 35,
        height: large ? 43 : 35,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: color.withValues(alpha: .14),
        ),
        child: name.isEmpty
            ? Icon(Icons.mail_outline, size: 16, color: color)
            : Text(
                name.characters.first.toUpperCase(),
                maxLines: 1,
                style: _style(15, bold: true, color: color),
              ),
      ),
    );
  }
}

class _Envelope extends StatelessWidget {
  const _Envelope({
    super.key,
    required this.item,
    required this.controller,
    required this.selected,
    required this.onTap,
  });
  final _Entry item;
  final MailController controller;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final m = item.message;
    final i = item.incident;
    final name = m == null
        ? i!.rule.name
        : m.name.isEmpty
        ? m.sender
        : m.name;
    final snippet = m?.body ?? i!.finding;
    return Semantics(
      button: true,
      selected: selected,
      label: m?.unread == true ? context.tr('未读', 'Unread') : null,
      child: Material(
        color: selected
            ? AppColors.accent.withValues(alpha: .13)
            : Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(9),
          side: BorderSide(
            color: selected
                ? AppColors.accent.withValues(alpha: .32)
                : Colors.transparent,
          ),
        ),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(9),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(6, 14, 12, 14),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 9,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 14),
                  child: _dot(
                    m?.unread == true ? AppColors.accent : Colors.transparent,
                  ),
                ),
                if (m != null) _Avatar(m),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 3,
                    children: [
                      Row(
                        spacing: 6,
                        children: [
                          Expanded(
                            child: Text(
                              name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: _style(14, bold: true),
                            ),
                          ),
                          if (m?.attachments.isNotEmpty == true)
                            Icon(
                              Icons.attach_file,
                              size: 14,
                              color: AppColors.textMuted,
                            ),
                          if (m?.starred == true)
                            Icon(Icons.star, size: 14, color: AppColors.accent),
                          Text(_time(item.date), style: _muted()),
                        ],
                      ),
                      Text(
                        item.title(context),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: _style(13, bold: m?.unread == true),
                      ),
                      if (snippet.isNotEmpty)
                        Text(
                          snippet
                              .substring(0, snippet.length.clamp(0, 160))
                              .replaceAll(RegExp(r'\s+'), ' '),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: _muted(13),
                        ),
                      if (i != null)
                        Row(
                          spacing: 8,
                          children: [
                            Flexible(child: _status(context, i.status)),
                            if (i.rule.project case final path?)
                              Expanded(
                                child: Text(
                                  _project(controller, path),
                                  style: _muted(),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            if (i.messageKeys.length > 1) ...[
                              Icon(
                                Icons.layers_outlined,
                                size: 13,
                                color: AppColors.textMuted,
                              ),
                              Text('${i.messageKeys.length}', style: _muted()),
                            ],
                          ],
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
