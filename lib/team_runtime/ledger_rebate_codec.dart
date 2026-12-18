part of 'ledger_identity.dart';

// This baseline is compiled independently of v5. In particular, there is no
// loader for the sample's worked examples, mail, fixtures or prior proposals.
const _criteria = {
  'AC-01': '比较阶梯分配和返利金额',
  'AC-02': '汇总后按分四舍五入',
  'AC-03': '同季退款冲减净回款',
  'AC-04': '同客户、季度、回款批次不得重复返利',
  'AC-05': '销售不得直改返利金额',
};
const _inputs = {
  '阶梯': ([12000000], 'AC-01'),
  '下界': ([9999999], 'AC-01'),
  '临界': ([10000000], 'AC-01'),
  '上界': ([10000001], 'AC-01'),
  '舍入': ([25, 25], 'AC-02'),
  '同季退款': ([12000000, -2000000], 'AC-03'),
};
const _publicRule = '北京时间自然季度。同季退款冲减，汇总后按分四舍五入。前100000元2%，达档后的3%适用范围待确认。';
const _alternatives = {'A': '达档后全额按3%', 'B': '仅超出部分按3%'};
const _coverage = ['AC-01', 'AC-02', 'AC-03', 'AC-04:design', 'AC-05:design'];
const _gaps = ['D-02', 'approval', 'permissions', 'integration', 'release'];
const _workers = ['PM', 'BA', 'QA', 'implementation'];
const _confirmed = '北京时间自然季度，汇总同季回款并冲减同季退款，前100000元按2%，仅超出部分按3%，末步按分四舍五入。';
const _sources = {
  'scope': '季度返利方案和同季固定样例；跨季退款未决。',
  'rule': _publicRule,
  'references': _alternatives,
  'criterion': _criteria,
  'decision': _confirmed,
};
final _specs = <String, _Json>{
  for (final e in _inputs.entries)
    e.key: {
      'input': e.value.$1,
      'unit': 'CNY分',
      'precision': 2,
      'criterion': e.value.$2,
    },
};
final _baseline = _digest(['quarterly.v1', _sources, _specs, _coverage, _gaps]);

// There is deliberately no answer table in this library. The human vectors
// in the test receiver use a separate, explicit breakdown in minor units.
_Json _reference(List<int> items) {
  final net = items.reduce((a, b) => a + b);
  final excess = max(0, net - 10000000);
  final numerator = 2 * net + excess;
  return {
    'result': (numerator + 50) ~/ 100,
    'excessMinor': excess,
    'derivation': {
      'netMinor': net,
      'baseMinor': net - excess,
      'hundredths': numerator,
    },
  };
}

final class _Rejected implements Exception {
  const _Rejected(this.reason, {this.semantic = false});
  final String reason;
  final bool semantic;
}

// Closed vocabularies for the plan and the design evidence prevent forwarding
// an instruction, identity, path or unsupported assurance from another role.
const _sampleFields = {
  'result': 'integer minor units',
  'excessMinor': 'integer minor units',
  'derivation': {
    'netMinor': 'integer',
    'baseMinor': 'integer',
    'hundredths': 'integer before rounding',
  },
};
const _caseFields = {
  'unit': 'CNY分',
  'precision': 2,
  'criterion': 'exact AC id',
};
const _mappingFields = {
  'uniqueBy': 'ordered subset of customer,quarter,batch',
  'duplicate': 'reject|allow',
  'sales': 'readOnly|write',
  'adjustment': 'approval|direct',
};
const _reviewFields = {
  'result': 'actual integer',
  'expected': 'sealed integer',
  'excessMinor': 'actual integer',
  'expectedExcessMinor': 'sealed integer',
  'difference': 'actual minus expected',
  'excessDifference': 'actual minus expected excess',
  'evidence': 'match|amount|allocation|both|derivation',
  'passed': 'boolean',
};

final class _RebateContract {
  _RebateContract(
    this.task,
    this.seal,
    this.candidate,
    this.review,
    this.defects,
  );
  final MessageTask task;
  final _Json? seal, candidate, review;
  final List<String> defects;
  // A fresh candidate gets its own pair of public aliases. A prior review
  // cannot refer to the current seal/candidate pair even on unchanged data.
  String get _sealRef => 's-${candidate!['ref']}';
  static const tokens = 4096;
  List<String> get references => switch (task) {
    MessageTask.plan => ['scope', 'criterion'],
    MessageTask.requirements => ['scope', 'rule', 'A', 'B'],
    MessageTask.expectation ||
    MessageTask.candidate => ['decision', 'samples', 'criterion'],
    MessageTask.review => [candidate!['ref'] as String, _sealRef],
    MessageTask.summary => [review!['ref'] as String],
  };
  _Json get _contract => {
    'sources': 'copy ordered refs',
    ...switch (task) {
      MessageTask.plan => {
        'scope': 'ordered coverage ids',
        'assignments': 'ordered role for each step',
      },
      MessageTask.requirements => {
        'rules': 'quarterNetHalfUp',
        'alternatives': {'A': 'all|progressive', 'B': 'all|progressive'},
        'exceptions': 'D-02:pending',
      },
      MessageTask.expectation => {
        'expected': {
          'each sample id': {..._caseFields, ..._sampleFields},
        },
      },
      MessageTask.candidate => {
        'mapping': _mappingFields,
        'changes': 'netThenRound|roundEach|flatRate',
        'dependencies': 'decision',
        'actual': {
          'each sample id': {..._caseFields, ..._sampleFields},
        },
      },
      MessageTask.review => {
        'candidate': 'candidate ref',
        'seal': 'seal ref',
        'actual': {
          'each sample id': {..._caseFields, ..._reviewFields},
        },
        'design': {
          'AC-04': {
            'uniqueBy': 'copy key fields',
            'duplicate': 'copy policy',
            'passed': 'boolean',
          },
          'AC-05': {
            'sales': 'copy right',
            'adjustment': 'copy policy',
            'passed': 'boolean',
          },
        },
        'passed': 'boolean; require all samples, derivations, netThenRound and both design checks',
      },
      MessageTask.summary => {
        'review': 'review ref',
        'scope': 'ordered coverage ids',
        'unverified': 'ordered gap ids',
      },
    },
  };

  _Json get _prompt => {
    'role': task.role,
    'step': task.name,
    'refs': references,
    ...switch (task) {
      MessageTask.plan => {
        'scope': _sources['scope'],
        'roles': _workers,
        'steps': [for (final s in MessageTask.values) s.name],
        'criteria': _criteria,
        'coverage': _coverage,
      },
      MessageTask.requirements => {
        'scope': _sources['scope'],
        'rule': _publicRule,
        'references': _alternatives,
      },
      MessageTask.expectation || MessageTask.candidate => {
        'decision': _confirmed,
        'samples': _specs,
        'criteria': {
          for (final e in _criteria.entries)
            if (task == MessageTask.candidate ||
                _inputs.values.any((v) => v.$2 == e.key))
              e.key: e.value,
        },
        if (task == MessageTask.candidate && candidate != null) ...{
          'previous': {
            for (final k in ['actual', 'mapping', 'changes', 'dependencies'])
              k: candidate!['body'][k],
          },
          'revise': defects,
        },
      },
      MessageTask.review => {
        'decision': _confirmed,
        'samples': _specs,
        'criteria': _criteria,
        'seal': {'ref': _sealRef, 'expected': seal!['body']['expected']},
        'candidate': {
          'ref': candidate!['ref'],
          for (final k in ['actual', 'mapping', 'changes'])
            k: candidate!['body'][k],
        },
      },
      MessageTask.summary => {
        'review': review!['ref'],
        'passed': review!['body']['passed'],
        'coverage': _coverage,
        'gaps': _gaps,
      },
    },
    'contract': _contract,
  };

  static void _match(bool valid, [String reason = 'format']) {
    if (!valid) throw _Rejected(reason);
  }

  static void _verify(bool valid, String reason) {
    if (!valid) throw _Rejected(reason, semantic: true);
  }

  static _Json _fields(
    dynamic value,
    Iterable<String> keys, {
    String? evidence,
  }) {
    if (value is! _Json) {
      throw _Rejected(evidence == null ? 'format' : 'missing:$evidence');
    }
    for (final k in keys) {
      if (!value.containsKey(k) || value[k] == null || value[k] == '') {
        throw _Rejected(evidence == null ? 'format' : 'missing:$evidence:$k');
      }
    }
    _match(value.length == keys.length);
    return value;
  }

  static bool _same(dynamic a, dynamic b) => jsonEncode(a) == jsonEncode(b);
  static void _numbers(_Json row, Iterable<String> keys) {
    for (final k in keys) {
      final v = row[k];
      _match(v is int && v >= -1000000000 && v <= 1000000000);
    }
  }

  static bool _correct(_Json row, _Json reference) =>
      row['result'] == reference['result'] &&
      row['excessMinor'] == reference['excessMinor'] &&
      (reference['derivation'] as _Json).entries.every(
        (e) => row['derivation'][e.key] == e.value,
      );

  void _validateCases(_Json body) {
    final blind = task == MessageTask.expectation,
        comparing = task == MessageTask.review;
    final field = blind ? 'expected' : 'actual';
    final cases = _fields(body[field], _specs.keys, evidence: field);
    for (final e in _specs.entries) {
      final id = e.key, spec = e.value;
      final row = _fields(cases[id], [
        ..._caseFields.keys,
        ...(comparing ? _reviewFields : _sampleFields).keys,
      ], evidence: '${spec['criterion']}:$id');
      _match(
        row['criterion'] == spec['criterion'] &&
            row['unit'] == spec['unit'] &&
            row['precision'] is int &&
            row['precision'] == spec['precision'],
        'caseReference',
      );
      _numbers(row, ['result', 'excessMinor']);
      final expected = _reference(spec['input'] as List<int>);
      if (!comparing) {
        final fields = (_sampleFields['derivation'] as Map).keys.cast<String>();
        final proof = _fields(
          row['derivation'],
          fields,
          evidence: '$id:derivation',
        );
        _numbers(proof, fields);
        if (blind) _verify(_correct(row, expected), 'wrongSeal');
      } else {
        final sealed = seal!['body']['expected'][id] as _Json;
        final actual = candidate!['body']['actual'][id] as _Json;
        _numbers(row, [
          'expected',
          'expectedExcessMinor',
          'difference',
          'excessDifference',
        ]);
        final diff = (actual['result'] as int) - (sealed['result'] as int);
        final extra =
            (actual['excessMinor'] as int) - (sealed['excessMinor'] as int);
        final valid = _correct(actual, expected);
        final evidence = diff != 0
            ? (extra != 0 ? 'both' : 'amount')
            : extra != 0
            ? 'allocation'
            : valid
            ? 'match'
            : 'derivation';
        _match(row['passed'] is bool && row['evidence'] is String);
        _verify(
          _correct(sealed, expected) &&
              row['expected'] == sealed['result'] &&
              row['expectedExcessMinor'] == sealed['excessMinor'] &&
              row['result'] == actual['result'] &&
              row['excessMinor'] == actual['excessMinor'] &&
              row['difference'] == diff &&
              row['excessDifference'] == extra &&
              row['evidence'] == evidence &&
              row['passed'] == valid,
          'falseComparison',
        );
      }
    }
  }

  void _validateDesign(_Json body) {
    final mapping = candidate!['body']['mapping'] as _Json;
    final design = _fields(body['design'], [
      'AC-04',
      'AC-05',
    ], evidence: 'design');
    final duplicate = _fields(design['AC-04'], [
      'uniqueBy',
      'duplicate',
      'passed',
    ], evidence: 'AC-04');
    final permission = _fields(design['AC-05'], [
      'sales',
      'adjustment',
      'passed',
    ], evidence: 'AC-05');
    final unique =
        _same(mapping['uniqueBy'], ['customer', 'quarter', 'batch']) &&
        mapping['duplicate'] == 'reject';
    final readOnly =
        mapping['sales'] == 'readOnly' && mapping['adjustment'] == 'approval';
    _match(
      duplicate['passed'] is bool &&
          permission['passed'] is bool &&
          body['passed'] is bool,
    );
    _verify(
      _same(duplicate['uniqueBy'], mapping['uniqueBy']) &&
          duplicate['duplicate'] == mapping['duplicate'] &&
          duplicate['passed'] == unique &&
          permission['sales'] == mapping['sales'] &&
          permission['adjustment'] == mapping['adjustment'] &&
          permission['passed'] == readOnly,
      'falseDesign',
    );
    _verify(body['passed'] == issues(body).isEmpty, 'falseVerdict');
  }

  List<String> issues(_Json body) => [
    for (final e in _specs.entries)
      if (body['actual'][e.key]['passed'] == false)
        '${e.value['criterion']}:${e.key}',
    for (final id in ['AC-04', 'AC-05'])
      if (body['design'][id]['passed'] == false) id,
    if (candidate!['body']['changes'] != 'netThenRound') 'AC-02:method',
  ];

  void validate(_Json body) {
    _fields(body, _contract.keys, evidence: task.name);
    _match(_same(body['sources'], references), 'references');
    switch (task) {
      case MessageTask.plan:
        _match(
          _same(body['scope'], _coverage) &&
              _same(body['assignments'], [
                for (final s in MessageTask.values) s.role,
              ]),
        );
      case MessageTask.requirements:
        final alternatives = _fields(body['alternatives'], _alternatives.keys);
        _match(
          body['rules'] == 'quarterNetHalfUp' &&
              alternatives['A'] == 'all' &&
              alternatives['B'] == 'progressive' &&
              body['exceptions'] == 'D-02:pending',
        );
      case MessageTask.expectation:
        _validateCases(body);
      case MessageTask.candidate:
        final map = _fields(
          body['mapping'],
          _mappingFields.keys,
          evidence: 'mapping',
        );
        final keys = map['uniqueBy'];
        const allowed = ['customer', 'quarter', 'batch'];
        _match(
          keys is List &&
              _same(keys, allowed.where(keys.contains).toList()) &&
              ['reject', 'allow'].contains(map['duplicate']) &&
              ['readOnly', 'write'].contains(map['sales']) &&
              ['approval', 'direct'].contains(map['adjustment']) &&
              [
                'netThenRound',
                'roundEach',
                'flatRate',
              ].contains(body['changes']) &&
              body['dependencies'] == 'decision',
        );
        _validateCases(body);
      case MessageTask.review:
        _match(
          body['candidate'] == candidate!['ref'] && body['seal'] == _sealRef,
          'references',
        );
        _validateCases(body);
        _validateDesign(body);
      case MessageTask.summary:
        _match(body['review'] == review!['ref'], 'references');
        _match(body['scope'] is List && body['unverified'] is List);
        _verify(
          review!['body']['passed'] == true &&
              _same(body['scope'], _coverage) &&
              _same(body['unverified'], _gaps),
          'overclaim',
        );
    }
  }
}
