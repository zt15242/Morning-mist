part of 'project_store.dart';

// Fixed excerpts from ai-team-architecture §§1, 5.1, 6.3 and 6.5. Worked
// alternatives belong to BA only. The approved decision gates both workers.
const _members = {
  TeamRole.pm: 'PM',
  TeamRole.ba: 'BA',
  TeamRole.implementation: '实施',
  TeamRole.qa: 'QA',
};
const _scopeText =
    '方案与同季固定样例：AC-01 阶梯与边界、AC-02 舍入、AC-03 同季退款；AC-04 批次去重与 AC-05 权限仅核对方案。';
const _excluded = 'D-02 跨季退款未决，不在签收范围。审批、权限执行、环境联调与发布均未验证。';
const _rule = '北京时间自然季度；分段方案前 100,000 元按 2%，仅超出部分按 3%。同季退款冲减；汇总后按分四舍五入。';
const _criterion =
    'AC-01 比较跨档分配及金额；AC-02 比较舍入；AC-03 比较净额返利；AC-04 同客户、季度、回款批次不得重复返利；AC-05 销售不得直改返利金额。';
const _cases = <String, List<int>>{
  '阶梯': [12000000],
  '下界': [9999999],
  '临界': [10000000],
  '上界': [10000001],
  '舍入': [25, 25],
  '同季退款': [12000000, -2000000],
};
List<ConfirmedSource> _sources() => [
  for (final (locator, kind, text) in [
    ('R-01', SourceKind.rule, _rule),
    ('T-01', SourceKind.sample, jsonEncode(_cases)),
    ('AC-01…05', SourceKind.criterion, _criterion),
  ])
    (
      locator: locator,
      version: 1,
      kind: kind,
      text: text,
      readers: TeamRole.values.toSet(),
    ),
  (
    locator: 'S01 返利规则 C18:E18',
    version: 2,
    kind: SourceKind.reference,
    text: '达档后全额按 3%',
    readers: {TeamRole.ba},
  ),
  (
    locator: 'S02 会议纪要 §4',
    version: 1,
    kind: SourceKind.reference,
    text: '仅超出部分按 3%',
    readers: {TeamRole.ba},
  ),
];

String _yuan(int cents) =>
    '${cents ~/ 100}.${(cents % 100).toString().padLeft(2, '0')}';

// Independent implementations. In particular, the blind responder has no
// project handle, candidate, BA examples, other replies or accumulated state.
String _derive(Map<String, dynamic> examples) {
  final result = <String, String>{};
  examples.forEach((name, values) {
    final total = (values as List).cast<int>().reduce((a, b) => a + b);
    final excess = total > 10000000 ? total - 10000000 : 0;
    final hundredthsOfCent = total * 2 + excess;
    result[name] = '${_yuan((hundredthsOfCent + 50) ~/ 100)} 元 · 超档 $excess 分';
  });
  return jsonEncode(result);
}

String _calculate(Map<String, dynamic> examples, bool perPayment) {
  int round(int units) => (units + 50) ~/ 100;
  final result = <String, String>{};
  examples.forEach((name, values) {
    final entries = (values as List).cast<int>();
    final net = entries.fold<int>(0, (sum, v) => sum + v);
    final first = net.clamp(0, 10000000);
    final second = net - first;
    final cents =
        perPayment && entries.length > 1 && entries.every((e) => e > 0)
        ? entries.fold<int>(0, (sum, v) => sum + round(v * 2))
        : round(first * 2 + second * 3);
    result[name] = '${_yuan(cents)} 元 · 超档 $second 分';
  });
  return jsonEncode(result);
}

// This is the only transport response generator. It takes exactly one
// serialized request, never a view model or a database connection.
String _localProposal(String text) {
  final input = jsonDecode(text) as _Json;
  final output = input['output'] as _Json;
  final sources = (input['sources'] as List).cast<_Json>();
  String source(SourceKind kind) =>
      sources.singleWhere((s) => s['kind'] == kind.name)['text'] as String;
  final cases = jsonDecode(source(SourceKind.sample)) as Map<String, dynamic>;
  if (source(SourceKind.rule) != _rule ||
      source(SourceKind.criterion) != _criterion) {
    throw StateError('INVALID_SOURCE');
  }
  switch (TeamStep.values.byName(input['step'] as String)) {
    case TeamStep.plan:
      output['scope'] = 'BA 澄清口径 → 实施起草与 QA 独立封存并行 → QA 比对 → PM 汇总。$_scopeText';
    case TeamStep.requirements:
      output.addAll({
        'rules': source(SourceKind.rule),
        'alternatives': 'D-01 · 120,000 元：S01@2 全额计提 3,600 元；S02@1 分段累进 2,600 元。建议按会议纪要仅对超额部分升档。',
        'exceptions': _excluded,
      });
    case TeamStep.expectation:
      output.addAll({
        'expected': _derive(cases),
        'derivation': '净回款 × 2% + 超档部分 × 1%；先冲减同季退款，再汇总计算。',
        'precision': '输入单位分，整数计算，末步四舍五入到分。',
      });
    case TeamStep.candidate:
      final broken = input['perPayment'] == true;
      output.addAll({
        'mapping': '客户 + 北京时间自然季度 + 批次唯一；销售只读返利，调整需审批。',
        'dependencies': 'D-01@1 · R-01@1 · 同季净回款',
        'changes': broken ? '回款明细逐笔舍入后相加' : '同季汇总后仅舍入一次',
        'actual': _calculate(cases, broken),
      });
    case TeamStep.review:
      final seal = input['seal'] as _Json,
          candidate = input['candidate'] as _Json;
      final body = candidate['body'] as _Json;
      final expected = (seal['body'] as _Json)['expected'] as String;
      final actual = body['actual'] as String;
      final passed =
          actual == expected &&
          (body['mapping'] as String).contains('批次唯一') &&
          (body['mapping'] as String).contains('销售只读');
      String rounding(String results) =>
          (jsonDecode(results)['舍入'] as String).split(' · ').first;
      output.addAll({
        'candidate': candidate['digest'],
        'seal': seal['digest'],
        'actual': actual,
        'passed': passed,
        'evidence': passed
            ? 'AC-01…03 金额和跨档分配与封存一致；AC-04、05 方案核对通过。'
            : 'F-01 · AC-02：同季两笔各 0.25 元，逐笔舍入实得 ${rounding(actual)}，预期 ${rounding(expected)}。实施改为汇总后舍入，复测全部固定样例。',
      });
    case TeamStep.summary:
      output.addAll({
        'review': (input['review'] as _Json)['digest'],
        'scope': '$_scopeText 本机模拟费用：${input['cost']}。',
        'unverified': _excluded,
      });
  }
  return jsonEncode(output);
}
