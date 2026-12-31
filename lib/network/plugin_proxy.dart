import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';

import 'proxy_settings.dart';

/// An in-memory override owned by a single local plugin RPC connection.
/// No login credentials or proxy passwords enter settings or the child env.
final pluginProxy = PluginProxyController();

typedef ProxyConsent = Future<bool> Function(
  String pluginId,
  String nodeId,
  int port,
  DateTime expires,
);

class PluginProxyController extends ChangeNotifier {
  ProxyConsent? consent;
  Future<({String code, DateTime expires})> Function(String pluginId)?
  issueCode;
  Object? _owner;
  String? _id;
  Timer? _timer;
  int _revision = 0;
  bool _pending = false;
  String? _plugin;
  String? _node;
  ProxyRoute? _route;
  ProxyRoute? get route => _route;
  String? get pluginId => _plugin;
  String? get nodeId => _node;

  bool owns(Object? caller) => caller != null && identical(_owner, caller);

  void clear() {
    _revision++;
    _timer?.cancel();
    _timer = null;
    if (_route == null) return;
    _owner = null;
    _id = _plugin = _node = null;
    _route = null;
    notifyListeners();
  }

  Future<Map<String, Object?>> request({
    required Object caller,
    required String pluginId,
    required Map params,
    required bool Function() allowed,
    required Future<void> Function(int port, String proof) verify,
  }) async {
    if (!allowed()) throw StateError('NETWORK_PROXY_PERMISSION_DENIED');
    final revision = _revision;
    void checkCurrent() {
      if (revision != _revision || !allowed()) {
        throw StateError('NETWORK_PROXY_STALE');
      }
    }

    switch (params['action']) {
      case 'state':
        return {
          'active': _route != null,
          'ownedByCaller': owns(caller),
          if (owns(caller)) 'nodeId': _node,
        };
      case 'authorize':
        final issue = issueCode;
        if (issue == null) throw StateError('NETWORK_AUTH_NOT_CONFIGURED');
        final ticket = await issue(pluginId);
        checkCurrent();
        return {
          'code': ticket.code,
          'expiresAt': ticket.expires.toUtc().toIso8601String(),
        };
      case 'deactivate':
        if (_owner == null) return {};
        if (!owns(caller) || params['leaseId'] != _id) {
          throw StateError('NETWORK_PROXY_NOT_OWNER');
        }
        clear();
        return {};
      case 'activate':
        if (_pending || (_owner != null && !owns(caller))) {
          throw StateError('NETWORK_PROXY_BUSY');
        }
        final port = params['port'];
        final node = params['nodeId'];
        final proof = params['proof'];
        final expires = DateTime.tryParse('${params['expiresAt']}');
        if (port is! int ||
            port < 1024 ||
            port > 65535 ||
            node is! String ||
            !RegExp(r'^[a-zA-Z0-9._-]{1,80}$').hasMatch(node) ||
            proof is! String ||
            !RegExp(r'^[a-f0-9]{64}$').hasMatch(proof) ||
            expires == null ||
            !expires.isUtc ||
            !expires.isAfter(DateTime.now()) ||
            expires.difference(DateTime.now()) > const Duration(hours: 24)) {
          throw const FormatException('INVALID_NETWORK_PROXY');
        }
        _pending = true;
        try {
          final approve = consent;
          if (approve == null ||
              !await approve(pluginId, node, port, expires)) {
            throw StateError('NETWORK_PROXY_DECLINED');
          }
          checkCurrent();
          await verify(port, proof);
          checkCurrent();
          final ttl = expires.difference(DateTime.now());
          if (ttl <= Duration.zero) throw StateError('NETWORK_PROXY_EXPIRED');
          final random = Random.secure();
          final id = List.generate(
            16,
            (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
          ).join();
          _timer?.cancel();
          _timer = Timer(ttl, clear);
          _revision++;
          _owner = caller;
          _id = id;
          _plugin = pluginId;
          _node = node;
          _route = ProxyRoute.manual(ProxyServer('127.0.0.1', port));
          notifyListeners();
          return {'leaseId': id};
        } finally {
          _pending = false;
        }
      default:
        throw const FormatException('INVALID_NETWORK_PROXY_ACTION');
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _revision++;
    super.dispose();
  }
}
