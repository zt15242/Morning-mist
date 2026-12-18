import 'dart:convert';

import 'package:flutter/services.dart';

/// A recommendation from the offline CRM model policy.
///
/// Recommendations never grant a capability and never dispatch a model call.
final class ModelPolicyDecision {
  const ModelPolicyDecision({
    required this.status,
    required this.reason,
    this.routeId,
    this.tier,
  });

  final String status;
  final String reason;
  final String? routeId;
  final String? tier;

  bool get isExecutable => false;
}

final class ModelPolicyRequest {
  const ModelPolicyRequest({
    required this.roleId,
    required this.stage,
    this.routeId,
    required this.riskTags,
    required this.facts,
    required this.checks,
    this.mode = 'offlinePreview',
    this.pairTier,
    this.contamination = false,
    this.attemptUnknown = false,
  });

  final String roleId;
  final String stage;
  final String? routeId;
  final String mode;
  final Set<String> riskTags;
  final Map<String, Object?> facts;
  final Map<String, Object?> checks;
  final String? pairTier;
  final bool contamination;
  final bool attemptUnknown;
}

/// Reads and evaluates the versioned, offline-only CRM model policy.
///
/// The policy is deliberately separate from [TeamCoordinator]. The existing
/// four-role fixed-input runtime keeps its own authorization and execution
/// rules. This class supplies a recommendation for a future dispatcher.
final class ModelPolicy {
  ModelPolicy._(Map<String, Object?> json) : _json = _freezeMap(json);

  static const assetPath = 'docs/ai-team-model-policy.json';
  static const _tiers = ['H', 'S', 'O', 'F'];

  final Map<String, Object?> _json;

  String get version => _string('version');
  String get promptFileSha256 => _string('promptFileSha256');
  String get appliesToPromptVersion => _string('appliesToPromptVersion');
  bool get liveCallsEnabled => _bool('liveCallsEnabled');
  bool get allowDispatch => _bool('allowDispatch');
  bool get isOfflineOnly =>
      !liveCallsEnabled &&
      !allowDispatch &&
      _int('externalConcurrency') == 0 &&
      !_bool('autoFallback') &&
      !_bool('autoRetry');

  String get defaultMode => _string('defaultMode');

  List<String> get preconditions =>
      _stringList(_map('routing')['preconditions']);

  List<String> get routeIds => [
    for (final route in _list('routes').whereType<Map>())
      route['routeId'] as String,
  ];

  static Future<ModelPolicy> load({AssetBundle? bundle}) async {
    final text = await (bundle ?? rootBundle).loadString(assetPath);
    final decoded = jsonDecode(text);
    if (decoded is! Map) {
      throw const FormatException('Policy root must be an object');
    }
    return fromJson(decoded.cast<String, Object?>());
  }

  static ModelPolicy fromJson(Map<String, Object?> json) {
    final policy = ModelPolicy._(json);
    policy._validate();
    return policy;
  }

  ModelPolicyDecision recommend(ModelPolicyRequest request) {
    if (!isOfflineOnly) {
      return const ModelPolicyDecision(
        status: 'HOLD',
        reason: 'Policy is not offline-only',
      );
    }
    if (request.contamination) {
      return const ModelPolicyDecision(
        status: 'QUARANTINE',
        reason: 'QA material or context is contaminated',
      );
    }
    if (request.attemptUnknown) {
      return const ModelPolicyDecision(
        status: 'RECONCILE',
        reason: 'A prior attempt has no trusted terminal state',
      );
    }

    final modes = _map('modes');
    if (request.mode != 'offlinePreview') {
      final mode = modes[request.mode];
      if (mode is! Map) {
        return const ModelPolicyDecision(
          status: 'HOLD',
          reason: 'Unknown or disabled policy mode',
        );
      }
      final result = mode['result'];
      return ModelPolicyDecision(
        status: result is String ? result : 'HOLD',
        reason: 'Policy mode does not dispatch a model',
      );
    }

    final checks = _boolMap(request.checks);
    if (checks == null ||
        checks.keys.toSet().difference(preconditions.toSet()).isNotEmpty ||
        preconditions.any((key) => checks[key] != true)) {
      return const ModelPolicyDecision(
        status: 'HOLD',
        reason: 'Required host checks are incomplete',
      );
    }

    final route = _route(
      request.roleId,
      request.stage,
      routeId: request.routeId,
    );
    if (route == null) {
      return const ModelPolicyDecision(
        status: 'HOLD',
        reason: 'No unique route matches the role and stage',
      );
    }

    final facts = _boolMap(request.facts);
    final holdFacts = _mapValue(route['holdIfAny']);
    final escalationFacts = _mapValue(route['escalateIfAny']);
    final expectedFactKeys = {...holdFacts.keys, ...escalationFacts.keys};
    if (facts == null ||
        facts.length != expectedFactKeys.length ||
        facts.keys.any((key) => !expectedFactKeys.contains(key))) {
      return ModelPolicyDecision(
        status: 'HOLD',
        routeId: route['routeId'] as String?,
        reason: 'Route facts are missing, extra, or not boolean',
      );
    }
    if (holdFacts.keys.any((key) => facts[key] == true)) {
      return ModelPolicyDecision(
        status: 'HOLD',
        routeId: route['routeId'] as String?,
        reason: 'A route hold condition is true',
      );
    }
    if (request.riskTags.isEmpty ||
        request.riskTags.contains('lowRiskFixed') ||
        request.riskTags.any((tag) => !_riskFloor.containsKey(tag))) {
      return ModelPolicyDecision(
        status: 'HOLD',
        routeId: route['routeId'] as String?,
        reason: 'Risk tags are empty, unsupported, or not mechanically safe',
      );
    }

    final tier = _highestTier([
      route['defaultTier'] as String,
      ...request.riskTags.map((tag) => _riskFloor[tag]!),
      if (escalationFacts.keys.any((key) => facts[key] == true))
        route['proposedTier'] as String,
    ]);

    final roleId = route['roleId'] as String;
    final stage = route['stage'] as String;
    if (_qaRoles.contains(roleId)) {
      final pairTier = request.pairTier;
      if (pairTier == null ||
          !_tiers.contains(pairTier) ||
          _tierIndex(pairTier) < _tierIndex(route['defaultTier'] as String)) {
        return ModelPolicyDecision(
          status: 'HOLD',
          routeId: route['routeId'] as String?,
          reason: 'QA pair tier is missing or below the route default',
        );
      }
      if (stage == 'review' && _tierIndex(tier) > _tierIndex(pairTier)) {
        return ModelPolicyDecision(
          status: 'HOLD_FOR_SECOND_REVIEW',
          routeId: route['routeId'] as String?,
          tier: tier,
          reason: 'Review risk is above the locked QA tier',
        );
      }
      final lockedTier = _highestTier([tier, pairTier]);
      return _preview(route['routeId'] as String, lockedTier);
    }

    return _preview(route['routeId'] as String, tier);
  }

  Map<String, String> get _riskFloor => _stringMap(_map('riskFloor'));

  Set<String> get _qaRoles => _stringList(_map('qa')['pairedRoles']).toSet();

  ModelPolicyDecision _preview(String routeId, String tier) =>
      ModelPolicyDecision(
        status: tier == 'F' ? 'REQUEST_F' : 'PREVIEW_$tier',
        routeId: routeId,
        tier: tier,
        reason: tier == 'F'
            ? 'Special review requires separate approval'
            : 'Offline recommendation only',
      );

  Map<String, Object?>? _route(String roleId, String stage, {String? routeId}) {
    final routes = _list('routes');
    final matches = routes
        .whereType<Map>()
        .where(
          (item) =>
              item['roleId'] == roleId &&
              item['stage'] == stage &&
              (routeId == null || item['routeId'] == routeId),
        )
        .toList();
    if (matches.length != 1) return null;
    return matches.single.cast<String, Object?>();
  }

  void _validate() {
    if (version != '1.2' ||
        appliesToPromptVersion != '1.0' ||
        promptFileSha256.length != 64 ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(promptFileSha256) ||
        !isOfflineOnly ||
        defaultMode != 'offlinePreview' ||
        _int('externalConcurrency') != 0 ||
        _bool('bindingsApproved') ||
        _string('purpose') != 'offline_design_only') {
      throw const FormatException(
        'Policy is not an approved offline V1.2 policy',
      );
    }
    final tiers = _map('tiers');
    if (!tiers.keys.toSet().containsAll(_tiers) ||
        tiers.values.any((value) => value is! Map)) {
      throw const FormatException('Policy tiers are incomplete');
    }
    final tierDetails = tiers.map(
      (key, value) => MapEntry(key, _mapValue(value)),
    );
    final candidateIds = <String>{};
    for (final tier in _tiers) {
      final detail = tierDetails[tier]!;
      final label = detail['label'];
      final candidateId = detail['candidateId'];
      if (label is! String ||
          label.trim().isEmpty ||
          candidateId is! String ||
          candidateId.trim().isEmpty ||
          !candidateIds.add(candidateId)) {
        throw const FormatException('Policy tier identity is invalid');
      }
    }
    final floors = _riskFloor;
    for (final key in [
      'lowRiskFixed',
      'routine',
      'money',
      'accessControl',
      'migration',
      'productionCutover',
      'crossSystem',
      'unknown',
    ]) {
      if (!floors.containsKey(key) ||
          (key == 'unknown'
              ? floors[key] != 'HOLD'
              : !_tiers.contains(floors[key]))) {
        throw const FormatException('Policy risk floors are invalid');
      }
    }
    final routes = _list('routes');
    if (routes.length != 32 ||
        routes.any((item) => item is! Map) ||
        routes
                .map((item) {
                  final route = item as Map;
                  return '${route['roleId']}.${route['stage']}';
                })
                .toSet()
                .length !=
            routes.length) {
      throw const FormatException('Policy routes are not unique and complete');
    }
    final required = {
      'roleId',
      'stage',
      'defaultTier',
      'proposedTier',
      'holdIfAny',
      'escalateIfAny',
      'promptSha256',
    };
    for (final item in routes.whereType<Map>()) {
      final roleId = item['roleId'];
      final stage = item['stage'];
      final defaultTier = item['defaultTier'];
      final proposedTier = item['proposedTier'];
      final routeId = item['routeId'];
      final promptSha = item['promptSha256'];
      final holdIfAny = item['holdIfAny'];
      final escalateIfAny = item['escalateIfAny'];
      final conditionMaps = [holdIfAny, escalateIfAny];
      if (!item.keys.toSet().containsAll(required) ||
          roleId is! String ||
          stage is! String ||
          routeId != '$roleId.$stage' ||
          defaultTier is! String ||
          !const ['S', 'O'].contains(defaultTier) ||
          proposedTier is! String ||
          !const ['O', 'F'].contains(proposedTier) ||
          holdIfAny is! Map ||
          escalateIfAny is! Map ||
          conditionMaps.any(
            (value) =>
                value.keys.any((key) => key is! String) ||
                value.values.any((entry) => entry is! String),
          ) ||
          promptSha is! String ||
          !RegExp(r'^[0-9a-f]{64}$').hasMatch(promptSha)) {
        throw const FormatException('Policy route is malformed');
      }
    }
    if (preconditions.length != 5 ||
        preconditions.toSet().length != preconditions.length ||
        _qaRoles.length != 5) {
      throw const FormatException('Policy gate definitions are incomplete');
    }
  }

  String _string(String key) {
    final value = _json[key];
    if (value is! String) throw FormatException('Missing string: $key');
    return value;
  }

  bool _bool(String key) {
    final value = _json[key];
    if (value is! bool) throw FormatException('Missing boolean: $key');
    return value;
  }

  int _int(String key) {
    final value = _json[key];
    if (value is! int) throw FormatException('Missing integer: $key');
    return value;
  }

  Map<String, Object?> _mapValue(Object? value) {
    if (value is! Map) throw FormatException('Missing object');
    return value.cast<String, Object?>();
  }

  Map<String, Object?> _map(String key) => _mapValue(_json[key]);

  List<Object?> _list(String key) {
    final value = _json[key];
    if (value is! List) throw FormatException('Missing list: $key');
    return value.cast<Object?>();
  }

  List<String> _stringList(Object? value) {
    final list = value is List ? value : const <Object?>[];
    if (list.any((item) => item is! String)) {
      throw const FormatException('Expected string list');
    }
    return list.cast<String>();
  }

  Map<String, String> _stringMap(Map<String, Object?> map) {
    if (map.values.any((value) => value is! String)) {
      throw const FormatException('Expected string map');
    }
    return map.cast<String, String>();
  }

  Map<String, bool>? _boolMap(Map<String, Object?> values) {
    if (values.values.any((value) => value is! bool)) return null;
    return values.cast<String, bool>();
  }

  static Map<String, Object?> _freezeMap(Map<String, Object?> value) =>
      Map.unmodifiable(value.map((key, item) => MapEntry(key, _freeze(item))));

  static Object? _freeze(Object? value) {
    if (value is Map) {
      return Map.unmodifiable(
        value.map((key, item) => MapEntry(key, _freeze(item))),
      );
    }
    if (value is List) return List.unmodifiable(value.map(_freeze));
    return value;
  }

  int _tierIndex(String tier) => _tiers.indexOf(tier);

  String _highestTier(Iterable<String> tiers) {
    final list = tiers.toList();
    if (list.any((tier) => !_tiers.contains(tier))) return 'F';
    return list.reduce((a, b) => _tierIndex(a) >= _tierIndex(b) ? a : b);
  }
}
