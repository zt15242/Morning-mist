part of 'project_store.dart';

// Amounts are integers in the sample's declared minor unit. Never infer a
// scale from a model string, or pair two samples by their position.
Map<String, _Json> _samples(Iterable<_Json> sources) {
  final cases = <String, _Json>{};
  for (final source in sources.where((s) => s['kind'] == 'sample')) {
    final Object? decoded;
    try {
      decoded = jsonDecode(source['text'] as String);
    } on FormatException {
      throw StateError('INVALID_SAMPLE');
    }
    if (decoded is! _Json || decoded.isEmpty) {
      throw StateError('INVALID_SAMPLE');
    }
    for (final entry in decoded.entries) {
      final spec = entry.value;
      if (entry.key.trim().isEmpty ||
          cases.containsKey(entry.key) ||
          spec is! _Json ||
          spec.length != 4 ||
          spec['input'] is! List ||
          (spec['input'] as List).isEmpty ||
          !(spec['input'] as List).every((v) => v is int) ||
          !_filled(spec['unit']) ||
          !_filled(spec['criterion']) ||
          spec['precision'] is! int ||
          (spec['precision'] as int) < 0 ||
          (spec['precision'] as int) > 12 ||
          !sources.any(
            (s) => s['kind'] == 'criterion' && s['text'] == spec['criterion'],
          )) {
        throw StateError('INVALID_SAMPLE');
      }
      cases[entry.key] = spec;
    }
  }
  return cases;
}

bool _filled(Object? v) => v is String && v.trim().isNotEmpty;

_Json _output(TeamStep step, List<_Json> sources, bool rebate) {
  final output = <String, Object?>{
    'sources': sources.map((e) => e['ref']).toList(),
    ..._contracts[step]!,
  };
  if (rebate ||
      ![
        TeamStep.candidate,
        TeamStep.expectation,
        TeamStep.review,
      ].contains(step)) {
    return output;
  }
  final blind = step == TeamStep.expectation;
  final review = step == TeamStep.review;
  if (blind) {
    output.removeWhere((k, _) => k == 'precision' || k == 'derivation');
  }
  output[blind ? 'expected' : 'actual'] = {
    for (final e in _samples(sources).entries)
      e.key: {
        'result': 'integer in minor units',
        'unit': e.value['unit'],
        'precision': e.value['precision'],
        'criterion': e.value['criterion'],
        if (!review) 'derivation': 'show calculation for this input',
        if (review) ...{
          'expected': 'sealed integer',
          'passed': 'boolean',
          'evidence': 'explain comparison',
        },
      },
  };
  return output;
}

// Validate against the pinned source even when reading a legacy submission.
// The R5 exercise has its own immutable, fully reproducible string encoding.
void _verifyCases(_Json value, _Json input, TeamStep step, bool rebate) {
  if (![
    TeamStep.candidate,
    TeamStep.expectation,
    TeamStep.review,
  ].contains(step)) {
    return;
  }
  final isReview = step == TeamStep.review;
  final field = step == TeamStep.expectation ? 'expected' : 'actual';
  final result = value[field];
  final candidate = isReview
      ? (input['candidate'] as Map)['body'] as _Json
      : null;
  final seal = isReview ? (input['seal'] as Map)['body'] as _Json : null;
  if (rebate) {
    if (field == 'expected' && result != _derive(_cases) ||
        field == 'actual' &&
            result != _calculate(_cases, true) &&
            result != _calculate(_cases, false) ||
        isReview &&
            (result != candidate!['actual'] ||
                seal!['expected'] != _derive(_cases) ||
                value['passed'] != (result == seal['expected']))) {
      throw StateError('INVALID_EVIDENCE');
    }
    return;
  }
  final sources = (input['sources'] as List).cast<_Json>();
  final specs = _samples(sources);
  if (result is! _Json) throw StateError('INVALID_EVIDENCE');
  for (final e in specs.entries) {
    if (!result.containsKey(e.key)) {
      throw StateError(
        'MISSING_EVIDENCE:${e.value['criterion']}:${e.key}:$field',
      );
    }
  }
  if (result.length != specs.length) throw StateError('INVALID_EVIDENCE');
  if (isReview) {
    _verifyCases(candidate!, input, TeamStep.candidate, false);
    _verifyCases(seal!, input, TeamStep.expectation, false);
  }
  var all = true;
  for (final e in specs.entries) {
    final item = result[e.key];
    if (item is! _Json ||
        item['result'] is! int ||
        item['precision'] is! int ||
        item['precision'] != e.value['precision'] ||
        item['unit'] != e.value['unit'] ||
        item['criterion'] != e.value['criterion']) {
      throw StateError('INVALID_EVIDENCE');
    }
    final proof = isReview ? 'evidence' : 'derivation';
    if (!_filled(item[proof]) ||
        item[proof] ==
            (isReview
                ? 'explain comparison'
                : 'show calculation for this input')) {
      throw StateError(
        'MISSING_EVIDENCE:${e.value['criterion']}:${e.key}:$proof',
      );
    }
    if (item.length != (isReview ? 7 : 5)) throw StateError('INVALID_EVIDENCE');
    if (isReview) {
      final actual = ((candidate!['actual'] as Map)[e.key] as Map)['result'];
      final expected = ((seal!['expected'] as Map)[e.key] as Map)['result'];
      final equal = actual == expected;
      if (item['result'] != actual ||
          item['expected'] is! int ||
          item['expected'] != expected ||
          item['passed'] != equal) {
        throw StateError('INVALID_EVIDENCE');
      }
      all = all && equal;
    }
  }
  if (isReview && value['passed'] != all) throw StateError('INVALID_EVIDENCE');
}

String _substance(_Json body) {
  Object? canonical(Object? v) => switch (v) {
    Map m => {
      for (final k in m.keys.cast<String>().toList()..sort())
        if (k != 'sources') k: canonical(m[k]),
    },
    String s => s.replaceAll(RegExp(r'\s+'), ''),
    _ => v,
  };
  return _hash([canonical(body)]);
}

// Each new submission advances (or resets) one consecutive streak. An event
// and its durable blocker commit with the delivery disposition, never on retry.
void _attempt(
  _Scope scope,
  TaskRef target,
  String condition,
  String submission,
  bool failed,
) {
  final db = scope.db, store = scope.store;
  final prior = db.select(
    'SELECT streak FROM team_attempt WHERE task=? AND condition=? ORDER BY seq DESC LIMIT 1',
    [target.task, condition],
  ).firstOrNull;
  if (!failed && (prior == null || prior['streak'] == 0)) return;
  final n = failed ? ((prior?['streak'] as int?) ?? 0) + 1 : 0;
  final receipt = store._event(
    target,
    n >= 2 ? 'escalated' : 'attempt',
    subject: condition,
  );
  db.execute('INSERT INTO team_attempt VALUES (?,?,?,?,?)', [
    receipt.sequence,
    target.task,
    condition,
    submission,
    n,
  ]);
  if (n >= 2) {
    // R5's repeated, incorrect fixed result always fails F-01. Its durable
    // blocker and additional-round authorization are keyed to that defect.
    if (store.projectId != RebateRuntime._project || condition != 'noChange') {
      db.execute('INSERT INTO question(task,id) VALUES (?,?)', [
        target.task,
        '$condition:${receipt.sequence}',
      ]);
    }
    for (final task in _affected(target.task)) {
      store._freeze(task);
    }
  }
}
