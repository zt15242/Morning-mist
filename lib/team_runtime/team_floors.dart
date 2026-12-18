part of 'team_workbench.dart';

// Only the rebate project owns a runtime. The other rosters are local examples.
enum _Project {
  rebate,
  portal,
  inventory;

  String title(AppLocalizations l) => switch (this) {
    rebate => l.teamProject,
    portal => l.teamPortal,
    inventory => l.teamInventory,
  };
}

// These assignments describe the roster only. Runtime steps still use TeamRole.
class _Assignment {
  const _Assignment(this.title, this.work, this.output, this.recipients);
  final String title, work, output;
  final List<_Member> recipients;
}

enum _Member {
  rebateLead(_Project.rebate, TeamRole.pm),
  rebateRules(_Project.rebate, TeamRole.ba),
  rebateCalc(_Project.rebate, TeamRole.implementation),
  rebateReview(_Project.rebate, TeamRole.qa),
  portalLead(_Project.portal, TeamRole.pm, 'p1', '林悦', 'Yue Lin'),
  portalFlow(_Project.portal, TeamRole.ba, 'p2', '陈航', 'Hang Chen'),
  portalConfig(
    _Project.portal,
    TeamRole.implementation,
    'p3',
    '方宁',
    'Ning Fang',
  ),
  portalApi(_Project.portal, TeamRole.implementation, 'p4', '陆晨', 'Chen Lu'),
  portalData(_Project.portal, TeamRole.ba, 'p5', '沈晴', 'Qing Shen'),
  portalAcceptance(_Project.portal, TeamRole.qa, 'p6', '徐远', 'Yuan Xu'),
  portalAccess(_Project.portal, TeamRole.qa, 'p7', '苏禾', 'He Su'),
  stockLead(_Project.inventory, TeamRole.pm, 'i1', '周岚', 'Lan Zhou'),
  stockBuild(
    _Project.inventory,
    TeamRole.implementation,
    'i2',
    '江川',
    'Chuan Jiang',
  ),
  stockReview(_Project.inventory, TeamRole.qa, 'i3', '宋雨', 'Yu Song');

  const _Member(this.project, this.role, [this.id, this.zh, this.en]);
  final _Project project;
  final TeamRole role;
  final String? id, zh, en;
  String name(AppLocalizations l) =>
      (l.localeName == 'zh' ? zh : en) ?? role.short(l);

  _Assignment assignment(AppLocalizations l) => switch (this) {
    rebateLead => _Assignment(
      l.teamRebateLead,
      l.teamPMWork,
      l.teamRebatePlan,
      const [rebateRules],
    ),
    rebateRules => _Assignment(
      l.teamRebateRules,
      l.teamBAWork,
      l.teamRebateDecision,
      const [rebateCalc, rebateReview],
    ),
    rebateCalc => _Assignment(
      l.teamRebateCalc,
      l.teamDevWork,
      l.teamRebateCandidate,
      const [rebateReview],
    ),
    rebateReview => _Assignment(
      l.teamRebateReview,
      l.teamQAWork,
      l.teamRebateVerdict,
      const [rebateLead],
    ),
    portalLead => _Assignment(
      l.teamPortalLead,
      l.teamPortalLeadWork,
      l.teamPortalPlan,
      const [portalFlow, portalData],
    ),
    portalFlow => _Assignment(
      l.teamPortalFlow,
      l.teamPortalFlowWork,
      l.teamPortalFlowMap,
      const [portalConfig, portalAcceptance],
    ),
    portalData => _Assignment(
      l.teamPortalData,
      l.teamPortalDataWork,
      l.teamPortalMatrix,
      const [portalConfig, portalApi, portalAccess],
    ),
    portalConfig => _Assignment(
      l.teamPortalConfig,
      l.teamPortalConfigWork,
      l.teamPortalPages,
      const [portalAcceptance],
    ),
    portalApi => _Assignment(
      l.teamPortalApi,
      l.teamPortalApiWork,
      l.teamPortalMapping,
      const [portalAccess],
    ),
    portalAcceptance => _Assignment(
      l.teamPortalAcceptance,
      l.teamPortalAcceptanceWork,
      l.teamPortalReport,
      const [portalLead],
    ),
    portalAccess => _Assignment(
      l.teamPortalAccess,
      l.teamPortalAccessWork,
      l.teamPortalEvidence,
      const [portalLead],
    ),
    stockLead => _Assignment(
      l.teamStockLead,
      l.teamStockLeadWork,
      l.teamStockSpec,
      const [stockBuild, stockReview],
    ),
    stockBuild => _Assignment(
      l.teamStockBuild,
      l.teamStockBuildWork,
      l.teamStockDashboard,
      const [stockReview],
    ),
    stockReview => _Assignment(
      l.teamStockReview,
      l.teamStockReviewWork,
      l.teamStockReport,
      const [stockLead],
    ),
  };
}

class _Floor {
  _Floor(this.project) {
    final team = _Member.values.where((member) => member.project == project);
    for (final role in TeamRole.values) {
      final group = team.where((member) => member.role == role).toList();
      if (group.isNotEmpty) zones[role] = group;
    }
  }
  final _Project project;
  final zones = <TeamRole, List<_Member>>{};
  late final members = zones.values.expand((group) => group).toList();
  int get number => project.index + 1;
  String get label => '${number}F';
  bool get sample => project != _Project.rebate;
}

final _floors = _Project.values.map(_Floor.new).toList();

typedef _Destination = (_Floor, _Member?);

class _FloorDirectory extends StatefulWidget {
  const _FloorDirectory(this.current, this.onVisit);
  final _Floor current;
  final void Function(_Floor, _Member?) onVisit;

  @override
  State<_FloorDirectory> createState() => _FloorDirectoryState();
}

class _FloorDirectoryState extends State<_FloorDirectory> {
  String? _query;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final query = _query?.trim().toLowerCase() ?? '';
    bool matches(String value) => value.toLowerCase().contains(query);
    final results = <_Destination>[
      for (final floor in _floors.reversed)
        if (query.isEmpty ||
            matches('${floor.label} ${floor.project.title(l)}'))
          (floor, null)
        else
          for (final member in floor.members)
            if (matches(
              '${member.name(l)} ${member.role.short(l)} ${member.role.title(l)} ${member.role.zone(l)} ${member.assignment(l).title}',
            ))
              (floor, member),
    ];
    void visit(_Destination result) {
      if (_query != null) setState(() => _query = null);
      widget.onVisit(result.$1, result.$2);
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: _query == null
                  ? Text(
                      l.teamFloors,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: AppColors.textPrimary,
                      ),
                    )
                  : TextField(
                      autofocus: true,
                      decoration: InputDecoration(
                        hintText: l.teamFind,
                        isDense: true,
                      ),
                      style: TextStyle(fontSize: 13, color: AppColors.text),
                      onChanged: (value) => setState(() => _query = value),
                      onSubmitted: (_) {
                        if (results.isNotEmpty) visit(results.first);
                      },
                    ),
            ),
            IconButton(
              tooltip: _query == null
                  ? l.teamFind
                  : MaterialLocalizations.of(context).closeButtonTooltip,
              icon: Icon(
                _query == null ? Codicons.search : Codicons.close,
                size: 16,
                color: AppColors.text,
              ),
              onPressed: () =>
                  setState(() => _query = _query == null ? '' : null),
            ),
          ],
        ),
        const SizedBox(height: 8),
        if (results.isEmpty)
          Text(l.teamNoMatch)
        else
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 420),
            child: ListView.builder(
              primary: false,
              shrinkWrap: true,
              itemCount: results.length,
              itemBuilder: (context, index) {
                final result = results[index];
                final (floor, member) = result;
                final selected = floor == widget.current && member == null;
                final title = floor.project.title(l);
                final count = l.teamCount(floor.members.length);
                final summary = member == null
                    ? (floor.sample ? '$count · ${l.teamSample}' : count)
                    : '$title · ${member.assignment(l).title}';
                return Semantics(
                  selected: selected,
                  button: true,
                  child: Material(
                    color: selected
                        ? AppColors.accent.withValues(alpha: .12)
                        : Colors.transparent,
                    child: InkWell(
                      key: ValueKey(
                        member == null
                            ? 'floor-${floor.number}'
                            : 'match-${member.id ?? member.role.name}',
                      ),
                      onTap: () => visit(result),
                      child: Row(
                        children: [
                          if (member == null) _MiniOffice(floor, selected),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Padding(
                              padding: const EdgeInsets.symmetric(vertical: 6),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    '${floor.label}  ${member?.name(l) ?? title}',
                                    style: TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.w600,
                                      color: selected
                                          ? AppColors.accent
                                          : AppColors.textPrimary,
                                    ),
                                  ),
                                  const SizedBox(height: 3),
                                  Text(
                                    summary,
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: AppColors.textMuted,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                          if (selected)
                            Icon(
                              Icons.check,
                              size: 16,
                              color: AppColors.accent,
                            ),
                          const SizedBox(width: 6),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
      ],
    );
  }
}

class _MiniOffice extends StatelessWidget {
  const _MiniOffice(this.floor, this.selected);
  final _Floor floor;
  final bool selected;

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
    child: Container(
      width: 104,
      height: 66,
      padding: const EdgeInsets.all(3),
      color: selected ? AppColors.accent : const Color(0xff886448),
      child: FittedBox(
        fit: BoxFit.fill,
        child: OfficeScene<_Member>(
          zones: floor.zones,
          layout: floor.layout(680, 1),
          desk: (member) => officeSprite(member.role),
          miniature: true,
        ),
      ),
    ),
  );
}
