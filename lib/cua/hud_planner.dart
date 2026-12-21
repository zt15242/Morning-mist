import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../models/model_provider.dart';
import '../models/model_providers.dart';
import '../models/model_runtime.dart';
import 'hud_process.dart';

typedef HudModel = ({String id, String label, bool live});
typedef HudGate = ({String id, String detail});

bool _live(ModelProvider provider, ProviderModel model) =>
    provider.protocolOf(model) == ProviderProtocol.gemini &&
    RegExp('live|native-audio', caseSensitive: false).hasMatch(model.id) &&
    Uri.tryParse(provider.endpointOf(model) ?? provider.baseUrl)?.host ==
        'generativelanguage.googleapis.com';

List<HudModel> hudModels() => [
  for (final p in ModelProviders.current.enabled)
    for (final m in p.enabledModels)
      if (m.images && !m.missing && p.protocolOf(m) != ProviderProtocol.agy)
        (
          id: modelRef(p.id, m.id),
          label: '${p.name} · ${m.label ?? m.id}',
          live: _live(p, m),
        ),
];

Future<Map<String, Object?>> _route(HudModel model) async {
  final providers = ModelProviders.current;
  final pair = providers.resolve(model.id);
  if (pair == null || !hudModels().contains(model)) {
    throw StateError('Unavailable');
  }
  final (provider, selected) = pair;
  if (!model.live) return hudModelRoute(provider, selected);
  // Live is an explicit selection of a Google provider, never a relay key.
  if (!_live(provider, selected) ||
      provider.protocol != ProviderProtocol.gemini ||
      Uri.tryParse(provider.baseUrl)?.host !=
          'generativelanguage.googleapis.com') {
    throw StateError('Live requires a Google provider');
  }
  final key = await providers.key(provider.id);
  if (key == null || key.isEmpty) throw StateError('Missing live key');
  return {
    'name': 'Gemini Live',
    'model': selected.id,
    'apiKey': key,
    'live': true,
  };
}

/// A native run is isolated from the chat CLI. Each action is held before
/// execution, including reads and starting a live view of an application.
class HudPlanner extends ChangeNotifier {
  HudPlanner({this.start = HudProcess.start, this.route = _route});
  final Future<HudProcess> Function() start;
  final Future<Map<String, Object?>> Function(HudModel) route;
  HudProcess? _child;
  StreamSubscription<Map<String, dynamic>>? _events;
  int _epoch = 0;
  Timer? _stopping;
  bool running = false;
  bool interrupted = false;
  bool failed = false;
  bool get ready => _started && _stopping == null;
  bool _started = false;
  String output = '';
  String action = '';
  final history = <String>[];
  final _gates = <HudGate>[];
  HudGate? get approval => _gates.firstOrNull;

  bool send(HudModel model, String text, {String memory = ''}) {
    if (running && !ready) return false;
    output = action = '';
    interrupted = failed = false;
    history.add('› $text');
    if (running) {
      _gates.clear();
      _child!.write({'type': 'steer', 'text': text});
    } else {
      running = true;
      unawaited(_begin(model, text, memory));
    }
    notifyListeners();
    return true;
  }

  Future<void> _begin(HudModel model, String text, String memory) async {
    final epoch = _epoch;
    try {
      final config = await route(model);
      if (_epoch != epoch) return;
      final fresh = _child == null;
      if (fresh) {
        final child = await start();
        if (_epoch != epoch) {
          child.close();
          return;
        }
        _child = child;
        _events = child.events.listen(
          _receive,
          onError: (Object _) => _lost(child),
          onDone: () => _lost(child),
          cancelOnError: true,
        );
      }
      _child!.write({
        'type': 'start',
        'fresh': fresh,
        'text': text,
        'config': config,
        if (fresh && memory.isNotEmpty) 'memory': memory,
      });
      _started = true;
      notifyListeners();
    } catch (_) {
      if (_epoch == epoch) _finish(error: true);
    }
  }

  void _lost(HudProcess child) {
    if (_child != child) return;
    _child = null;
    child.close();
    if (running) _finish(error: true);
  }

  void _receive(Map<String, dynamic> event) {
    if (!running) return;
    switch (event['type']) {
      case 'text':
        output += event['delta'] as String;
      case 'tool':
        action = event['state'] == 'started' ? event['name'] as String : '';
      case 'approval':
        if (_stopping != null) return;
        final detail =
            '${event["name"]}  ${const JsonEncoder.withIndent("  ").convert(event["args"])}';
        _gates.add((id: event['id'] as String, detail: detail));
      case 'final':
        interrupted = event['state'] == 'stopped' || _stopping != null;
        output = event['text'] as String;
        if (output.isNotEmpty) history.add(output);
        _finish(error: event['ok'] != true && !interrupted);
        return;
      default:
        return;
    }
    notifyListeners();
  }

  void approve(String id, bool allow) {
    if (id != approval?.id || !running) return;
    _gates.removeAt(0);
    _child?.write({'type': 'approve', 'id': id, 'allow': allow});
    notifyListeners();
  }

  void stop() {
    if (!running || _stopping != null) return;
    interrupted = true;
    _gates.clear();
    if (!_started) {
      ++_epoch;
      _finish();
      return;
    }
    _child?.write({'type': 'stop'});
    _stopping = Timer(const Duration(seconds: 3), () {
      _close();
      _finish();
    });
    notifyListeners();
  }

  void _finish({bool error = false}) {
    _stopping?.cancel();
    _stopping = null;
    failed = error;
    _started = running = false;
    action = '';
    _gates.clear();
    notifyListeners();
  }

  void _close() {
    ++_epoch;
    unawaited(_events?.cancel());
    _events = null;
    if (running) _child?.write({'type': 'stop'});
    _child?.close();
    _child = null;
    _stopping?.cancel();
    _stopping = null;
  }

  void clear() {
    _close();
    _gates.clear();
    history.clear();
    output = action = '';
    _started = running = interrupted = failed = false;
  }

  @override
  void dispose() {
    _close();
    super.dispose();
  }
}
