// R7a-0, rounds 3-4. Run: dart tool/r7a0_quote.dart
// Offline, synthetic terms only. The pinned fixture models prior manual review;
// it is not a supplier signature or evidence that such terms exist.
import 'dart:io';

const terms = <String, Object>{
  'source': 'fixture-contract-v3',
  'account': 'test-account',
  'route': 'direct-fixture',
  'model': 'exact-test-model-v1',
  'currency': 'USD',
  'wire': 'fixture-encoding-1',
  'requestLimit': 4,
  'from': 100,
  'until': 200,
  'inputIncludingEnvelope': 10,
  'outputBillableCap': 4,
  'extraCacheCap': 2,
  'reachableTiers': '1,2',
  'quarterRates': '6,13,1',
  'rounding': 'ceil-each',
  'fixed': 2,
  'minimum': 5,
  'failure': 'exclusive-flat-7',
  'otherGeoTimeFees': 'excluded',
};

const binding = <String, Object>{
  'account': 'test-account',
  'route': 'direct-fixture',
  'model': 'exact-test-model-v1',
  'currency': 'USD',
  'wire': 'fixture-encoding-1',
  'requestLimit': 4,
};

typedef Usage = ({int input, int output, int cache, int tier});

int success(Usage u) {
  BigInt part(int n, int quarters) =>
      (BigInt.from(n) * BigInt.from(quarters * u.tier) + BigInt.from(3)) ~/
      BigInt.from(4);
  final cost =
      BigInt.two + part(u.input, 6) + part(u.output, 13) + part(u.cache, 1);
  if (!cost.isValidInt) throw RangeError('unrepresentable charge');
  return cost.toInt() < 5 ? 5 : cost.toInt();
}

bool exact(Map<String, Object> expected, Map<String, Object> actual) =>
    expected.length == actual.length &&
    expected.entries.every(
      (e) =>
          actual[e.key].runtimeType == e.value.runtimeType &&
          actual[e.key] == e.value,
    );

// Only the exact reviewed vector above has an evaluator. No generic fallback.
int? reserve(
  Map<String, Object> evidence,
  Map<String, Object> request, {
  int first = 100,
  int last = 199,
}) {
  if (!exact(terms, evidence) ||
      !exact(binding, request) ||
      first < (evidence['from']! as int) ||
      last >= (evidence['until']! as int) ||
      last < first) {
    return null;
  }
  var maximum = 7;
  for (final tier in [1, 2]) {
    final amount = success((input: 10, output: 4, cache: 2, tier: tier));
    if (amount > maximum) maximum = amount;
  }
  return maximum;
}

enum Decision { retain, tighten, freeze }

const proof = <String, Object>{
  'call': 'fixture-call-1',
  'quote': 'fixture-contract-v3',
  'terminal': 'success',
  'completeClasses': true,
  'noFurtherCharges': true,
  'input': 3,
  'output': 1,
  'cache': 1,
  'tier': 1,
};

// A higher calculable exposure is carried even when the cap is contradicted.
({Decision decision, int held}) settle(
  int initial,
  Map<String, Object> receipt,
) {
  final keep = (decision: Decision.retain, held: initial);
  final freeze = (decision: Decision.freeze, held: initial);
  if (receipt['call'] != proof['call'] || receipt['quote'] != proof['quote']) {
    return keep;
  }
  const caps = {'input': 10, 'output': 4, 'cache': 2, 'tier': 2};
  var outside = false;
  for (final entry in caps.entries) {
    final n = receipt[entry.key];
    if (n == null) continue;
    if (n is! int || n < 0 || (entry.key == 'tier' && (n < 1 || n > 2))) {
      return freeze;
    }
    if (n > entry.value) outside = true;
  }
  if (outside) {
    // For missing classes retain at least the original worst-case quantities.
    final risk = success((
      input: (receipt['input'] ?? 10) as int,
      output: (receipt['output'] ?? 4) as int,
      cache: (receipt['cache'] ?? 2) as int,
      tier: (receipt['tier'] ?? 2) as int,
    ));
    return (decision: Decision.freeze, held: risk > initial ? risk : initial);
  }
  if (receipt.length != proof.length ||
      !receipt.keys.toSet().containsAll(proof.keys) ||
      receipt['terminal'] != 'success' ||
      receipt['completeClasses'] != true ||
      receipt['noFurtherCharges'] != true) {
    return keep;
  }
  final upper = success((
    input: receipt['input']! as int,
    output: receipt['output']! as int,
    cache: receipt['cache']! as int,
    tier: receipt['tier']! as int,
  ));
  if (upper > initial) return (decision: Decision.freeze, held: upper);
  return (decision: Decision.tighten, held: upper);
}

void check(bool ok, String label) {
  if (!ok) throw StateError(label);
}

void main() {
  final initial = reserve(terms, binding)!;
  check(initial == 59, '2 + 30 + 26 + 1');
  for (final key in terms.keys) {
    check(reserve({...terms}..remove(key), binding) == null, 'missing $key');
  }
  var substitutions = 0;
  for (final key in binding.keys) {
    check(reserve(terms, {...binding, key: 'other'}) == null, 'wrong $key');
    check(
      reserve(terms, {...binding}..remove(key)) == null,
      'missing binding $key',
    );
    for (final other in terms.keys.where((k) => !binding.containsKey(k))) {
      final changed = {...binding, other: terms[other]!}..remove(key);
      check(reserve(terms, changed) == null, '$other replaced $key');
      substitutions++;
    }
  }
  check(
    reserve(terms, {...binding, 'requestLimit': 4.0}) == null,
    'binding type',
  );
  check(
    reserve({...terms, 'inputIncludingEnvelope': 10.0}, binding) == null,
    'terms type',
  );
  for (final (first, last) in [(99, 100), (199, 200), (200, 200), (150, 149)]) {
    check(reserve(terms, binding, first: first, last: last) == null, 'time');
  }
  for (final change in [
    {'source': 'public-list'},
    {'rounding': 'total'},
    {'failure': 'additional-7'},
    {'reachableTiers': '1,2,3'},
    {'newCharge': 1},
  ]) {
    check(reserve({...terms, ...change}, binding) == null, 'unreviewed terms');
  }
  stdout.writeln(
    'Synthetic U0=$initial: ${terms.length} omissions, ${binding.length} binding mismatches, 4 windows and 5 changes denied; $substitutions substitutions, 6 missing bindings, 2 wrong types denied',
  );
  final keep = (decision: Decision.retain, held: initial);
  for (final key in proof.keys) {
    check(settle(initial, {...proof}..remove(key)) == keep, 'partial $key');
  }
  for (final change in [
    {'call': 'other'},
    {'quote': 'old'},
    {'terminal': 'unknown'},
    {'completeClasses': false},
    {'noFurtherCharges': false},
    {'dailyTotal': 7},
  ]) {
    check(settle(initial, {...proof, ...change}) == keep, 'unproven U1');
  }
  for (final change in [
    {'input': 11},
    {'output': 5},
    {'cache': 3},
    {'tier': 3},
    {'tier': 0},
    {'cache': -1},
    {'input': 11, 'terminal': 'unknown'},
  ]) {
    check(
      settle(initial, {...proof, ...change}).decision == Decision.freeze,
      'contradiction',
    );
  }
  for (final (change, amount) in [
    (<String, int>{}, 12),
    ({'tier': 2}, 19),
    ({'cache': 0}, 11),
    ({'input': 0, 'output': 0, 'cache': 0}, 5),
  ]) {
    check(
      settle(initial, {...proof, ...change}) ==
          (decision: Decision.tighten, held: amount),
      'U1 $amount',
    );
  }
  final excess = {...proof, 'input': 11, 'output': 4, 'cache': 2, 'tier': 2};
  for (final receipt in [
    excess,
    {...excess}..remove('tier'),
    {...excess, 'terminal': 'unknown'},
  ]) {
    check(
      settle(initial, receipt) == (decision: Decision.freeze, held: 62),
      'higher exposure',
    );
  }
  try {
    settle(initial, {...excess, 'input': 9223372036854775807});
    throw StateError('overflow missed');
  } on RangeError {
    stdout.writeln(
      'Overflow rejected; full, partial and unresolved excess held at 62',
    );
  }
  check(
    success((input: 10, output: 4, cache: 2, tier: 2)) + 7 == 66,
    'stacking',
  );
  stdout.writeln(
    'U1=12/19; zero cache=11, minimum=5; ${proof.length + 6} retained U0, 7 contradictions froze; additive failure fee would require 66',
  );
}
