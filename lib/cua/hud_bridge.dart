import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'hud_planner.dart';
import 'hud_process.dart';

/// Optional, local and session-only. Never persist the token or auto-start.
class HudBridge extends ChangeNotifier {
  HudProcess? _process;
  StreamSubscription<Map<String, dynamic>>? _events;
  int _generation = 0;
  Timer? _timeout;
  bool active = false;
  bool failed = false;
  String? url;
  String? _token;
  HudGate? approval;

  String? get config => url == null
      ? null
      : jsonEncode({
          'mcpServers': {
            'morning-mist': {
              'type': 'http',
              'url': url,
              'headers': {'Authorization': 'Bearer $_token'},
            },
          },
        });

  Future<void> start() async {
    if (active) return;
    final id = ++_generation;
    failed = false;
    active = true;
    notifyListeners();
    void fail() {
      if (_generation != id) return;
      failed = true;
      stop();
    }

    _timeout = Timer(const Duration(seconds: 10), fail);
    try {
      final process = await HudProcess.http();
      if (_generation != id) {
        process.close();
        return;
      }
      _process = process;
      _events = process.events.listen(
        (event) {
          if (_generation != id) return;
          switch (event['type']) {
            case 'ready':
              _timeout?.cancel();
              url = event['url'] as String;
              _token = event['token'] as String;
            case 'approval':
              approval = (
                id: event['id'] as String,
                detail:
                    '${event["name"]}  ${const JsonEncoder.withIndent("  ").convert(event["args"])}',
              );
            case 'resolved':
              if (event['id'] == approval?.id) approval = null;
          }
          notifyListeners();
        },
        onError: (Object _) => fail(),
        onDone: fail,
        cancelOnError: true,
      );
    } catch (_) {
      fail();
    }
  }

  void answer(String id, bool allow) {
    if (approval?.id != id) return;
    _process?.write({'type': 'approve', 'id': id, 'allow': allow});
    approval = null;
    notifyListeners();
  }

  void stop() {
    ++_generation;
    _timeout?.cancel();
    unawaited(_events?.cancel());
    _events = null;
    _process?.close();
    _process = null;
    url = _token = null;
    active = false;
    approval = null;
    notifyListeners();
  }

  @override
  void dispose() {
    stop();
    super.dispose();
  }
}
