import 'dart:convert';

import 'package:baocode/team_runtime/model_policy.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late ModelPolicy policy;
  late Map<String, Object?> source;

  setUpAll(() async {
    policy = await ModelPolicy.load();
    source = (jsonDecode(
      await rootBundle.loadString(ModelPolicy.assetPath),
    ) as Map).cast<String, Object?>();
  });

  test('loads the bundled V1.2 policy and keeps execution disabled', () {
    expect(policy.version, '1.2');
    expect(policy.isOfflineOnly, isTrue);
    expect(policy.liveCallsEnabled, isFalse);
    expect(policy.allowDispatch, isFalse);
    expect(policy.appliesToPromptVersion, '1.0');
    expect(policy.preconditions, hasLength(5));
    final tiers = (source['tiers'] as Map).cast<String, Map>();
    expect(
      tiers.values.map((tier) => tier['candidateId']).toSet(),
      hasLength(4),
    );
    expect(
      tiers.values.every((tier) => (tier['label'] as String).isNotEmpty),
      isTrue,
    );
  });

  test('rejects a policy that enables live dispatch', () {
    final copy = Map<String, Object?>.from(source)..['allowDispatch'] = true;
    expect(() => ModelPolicy.fromJson(copy), throwsA(isA<FormatException>()));
  });

  test('rejects incomplete or duplicate routes', () {
    final routes = [...(source['routes'] as List).cast<Object?>()]
      ..removeLast();
    final copy = Map<String, Object?>.from(source)..['routes'] = routes;
    expect(() => ModelPolicy.fromJson(copy), throwsA(isA<FormatException>()));
  });

  test('rejects an invalid route identity or prompt hash', () {
    final routes = [...(source['routes'] as List).cast<Map>()];
    routes[0] = Map<String, Object?>.from(routes[0])
      ..['routeId'] = 'wrong.route'
      ..['promptSha256'] = 'invalid';
    final copy = Map<String, Object?>.from(source)..['routes'] = routes;
    expect(() => ModelPolicy.fromJson(copy), throwsA(isA<FormatException>()));
  });

  test('requires the requested routeId to match the route identity', () {
    expect(policy.routeIds, hasLength(32));
    expect(policy.routeIds.toSet(), hasLength(32));

    final facts = _factsFor(source, 'I02', 'candidate');
    final request = ModelPolicyRequest(
      roleId: 'I02',
      stage: 'candidate',
      riskTags: const {'routine'},
      facts: facts,
      checks: _checks(policy),
    );
    expect(
      policy
          .recommend(
            ModelPolicyRequest(
              roleId: request.roleId,
              stage: request.stage,
              routeId: 'I02.candidate',
              riskTags: request.riskTags,
              facts: request.facts,
              checks: request.checks,
            ),
          )
          .routeId,
      'I02.candidate',
    );
    expect(
      policy
          .recommend(
            ModelPolicyRequest(
              roleId: request.roleId,
              stage: request.stage,
              routeId: 'I03.candidate',
              riskTags: request.riskTags,
              facts: request.facts,
              checks: request.checks,
            ),
          )
          .status,
      'HOLD',
    );
    expect(
      policy
          .recommend(
            ModelPolicyRequest(
              roleId: request.roleId,
              stage: request.stage,
              routeId: 'unknown.route',
              riskTags: request.riskTags,
              facts: request.facts,
              checks: request.checks,
            ),
          )
          .status,
      'HOLD',
    );
  });

  test('freezes nested policy data supplied to fromJson', () {
    final mutable = _copySource(source);
    final isolated = ModelPolicy.fromJson(mutable);
    final routes = mutable['routes'] as List;
    (routes.first as Map)['routeId'] = 'changed.route';
    routes.clear();
    (mutable['tiers'] as Map)['H'] = <String, Object?>{};
    (mutable['routing'] as Map)['preconditions'] = <Object?>[];

    expect(isolated.defaultMode, 'offlinePreview');
    expect(isolated.preconditions, hasLength(5));
    expect(isolated.routeIds, hasLength(32));
    final decision = isolated.recommend(
      ModelPolicyRequest(
        roleId: 'I02',
        stage: 'candidate',
        riskTags: const {'routine'},
        facts: _factsFor(source, 'I02', 'candidate'),
        checks: _checks(isolated),
      ),
    );
    expect(decision.status, startsWith('PREVIEW_'));
  });

  test('rejects an invalid default mode, tier, or condition value', () {
    final invalidMode = _copySource(source)..['defaultMode'] = 'multiModel';
    expect(
      () => ModelPolicy.fromJson(invalidMode),
      throwsA(isA<FormatException>()),
    );

    final invalidTierRoutes = [...(source['routes'] as List).cast<Map>()];
    invalidTierRoutes[0] = Map<String, Object?>.from(invalidTierRoutes[0])
      ..['defaultTier'] = 'H';
    final invalidTier = _copySource(source)..['routes'] = invalidTierRoutes;
    expect(
      () => ModelPolicy.fromJson(invalidTier),
      throwsA(isA<FormatException>()),
    );

    final invalidConditionRoutes = [...(source['routes'] as List).cast<Map>()];
    final route = Map<String, Object?>.from(invalidConditionRoutes[0]);
    final holdIfAny = Map<String, Object?>.from(route['holdIfAny'] as Map);
    holdIfAny[holdIfAny.keys.first] = true;
    route['holdIfAny'] = holdIfAny;
    invalidConditionRoutes[0] = route;
    final invalidCondition = _copySource(source)
      ..['routes'] = invalidConditionRoutes;
    expect(
      () => ModelPolicy.fromJson(invalidCondition),
      throwsA(isA<FormatException>()),
    );
  });

  test('holds when host checks, facts, or risk tags are incomplete', () {
    final route = (source['routes'] as List).cast<Map>().firstWhere(
      (item) => item['routeId'] == 'I02.candidate',
    );
    final facts = <String, Object?>{
      ...((route['holdIfAny'] as Map).map<String, Object?>(
        (key, value) => MapEntry(key as String, false),
      )),
      ...((route['escalateIfAny'] as Map).map<String, Object?>(
        (key, value) => MapEntry(key as String, false),
      )),
    };
    final request = ModelPolicyRequest(
      roleId: 'I02',
      stage: 'candidate',
      riskTags: const {'routine'},
      facts: facts,
      checks: const {},
    );
    expect(policy.recommend(request).status, 'HOLD');
    expect(
      policy
          .recommend(
            ModelPolicyRequest(
              roleId: 'I02',
              stage: 'candidate',
              riskTags: const {},
              facts: facts,
              checks: _checks(policy),
            ),
          )
          .status,
      'HOLD',
    );
  });

  test('recommends every default route and evaluates every condition', () {
    final routes = (source['routes'] as List).cast<Map>();
    var conditionCount = 0;
    for (final route in routes) {
      final hold = (route['holdIfAny'] as Map).keys.cast<String>().toList();
      final escalate = (route['escalateIfAny'] as Map).keys
          .cast<String>()
          .toList();
      final allKeys = [...hold, ...escalate];
      final baseFacts = <String, Object?>{
        for (final key in allKeys) key: false,
      };
      final defaultDecision = policy.recommend(
        ModelPolicyRequest(
          roleId: route['roleId'] as String,
          stage: route['stage'] as String,
          riskTags: const {'routine'},
          facts: baseFacts,
          checks: _checks(policy),
          pairTier: _pairTier(route),
        ),
      );
      expect(defaultDecision.status, startsWith('PREVIEW_'));
      for (final key in allKeys) {
        final facts = Map<String, Object?>.from(baseFacts)..[key] = true;
        final decision = policy.recommend(
          ModelPolicyRequest(
            roleId: route['roleId'] as String,
            stage: route['stage'] as String,
            riskTags: const {'routine'},
            facts: facts,
            checks: _checks(policy),
            pairTier: _pairTier(route),
          ),
        );
        if (hold.contains(key)) {
          expect(decision.status, 'HOLD');
        } else if ((route['stage'] as String) == 'review') {
          expect(decision.status, 'HOLD_FOR_SECOND_REVIEW');
        } else if (route['proposedTier'] == 'F') {
          expect(decision.status, 'REQUEST_F');
        } else {
          expect(decision.status, 'PREVIEW_O');
        }
        conditionCount++;
      }
    }
    expect(conditionCount, 115);
  });

  test('prioritizes quarantine and reconciliation over mode selection', () {
    final facts = _factsFor(source, 'Q05', 'review');
    final checks = _checks(policy);
    expect(
      policy
          .recommend(
            ModelPolicyRequest(
              roleId: 'Q05',
              stage: 'review',
              mode: 'multiModel',
              riskTags: const {'money'},
              facts: facts,
              checks: checks,
              pairTier: 'O',
              contamination: true,
            ),
          )
          .status,
      'QUARANTINE',
    );
    expect(
      policy
          .recommend(
            ModelPolicyRequest(
              roleId: 'Q05',
              stage: 'review',
              mode: 'multiModel',
              riskTags: const {'money'},
              facts: facts,
              checks: checks,
              pairTier: 'O',
              attemptUnknown: true,
            ),
          )
          .status,
      'RECONCILE',
    );
  });

  test('keeps R7 and disabled multi-model modes non-executable', () {
    final facts = _factsFor(source, 'M01', 'summary');
    final checks = _checks(policy);
    for (final mode in ['r7Single', 'multiModel']) {
      final decision = policy.recommend(
        ModelPolicyRequest(
          roleId: 'M01',
          stage: 'summary',
          mode: mode,
          riskTags: const {'routine'},
          facts: facts,
          checks: checks,
        ),
      );
      expect(decision.isExecutable, isFalse);
      expect(
        decision.status,
        mode == 'r7Single' ? 'R7_POLICY_ONLY' : 'DISABLED',
      );
    }
  });
}

Map<String, Object?> _checks(ModelPolicy policy) => {
  for (final key in policy.preconditions) key: true,
};

Map<String, Object?> _copySource(Map<String, Object?> value) =>
    (jsonDecode(jsonEncode(value)) as Map).cast<String, Object?>();

Map<String, Object?> _factsFor(
  Map<String, Object?> source,
  String roleId,
  String stage,
) {
  final route = (source['routes'] as List).cast<Map>().firstWhere(
    (item) => item['roleId'] == roleId && item['stage'] == stage,
  );
  return {
    ...((route['holdIfAny'] as Map).map<String, Object?>(
      (key, value) => MapEntry(key as String, false),
    )),
    ...((route['escalateIfAny'] as Map).map<String, Object?>(
      (key, value) => MapEntry(key as String, false),
    )),
  };
}

String? _pairTier(Map route) =>
    const {'Q01', 'Q02', 'Q03', 'Q04', 'Q05', 'Q06'}.contains(route['roleId'])
    ? route['defaultTier'] as String
    : null;
