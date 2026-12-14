import '../../models/model_provider.dart';

/// The account site publishes the model origins. Account management and
/// configuration requests themselves never follow a selected model route.
class ChannelEndpoint {
  const ChannelEndpoint._(this.baseUrl, this.name);

  static const primary = ChannelEndpoint._('https://ai.aijws.top', '');
  static const direct = ChannelEndpoint._('https://api.jarwu.fun', '非橙云');

  /// Offline fallback on first launch and for settings from older clients.
  static const fallback = [primary, direct];

  final String baseUrl;
  final String name;

  Map<String, String> toJson() => {'name': name, 'endpoint': baseUrl};

  static final _domain = RegExp(
    r'^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$',
  );
  static final _addressInLabel = RegExp(
    r'://|[a-z0-9-]+\.[a-z]{2,}\b|\d+\.\d+\.\d+\.\d+|[\x00-\x1f]',
    caseSensitive: false,
  );

  /// A bad response must not silently erase a working catalog. An explicit
  /// empty array, however, removes all custom origins.
  static List<ChannelEndpoint> parse(Object? entries) {
    if (entries is! List) throw const FormatException('Missing endpoints');
    final result = [primary];
    final seen = {primary.baseUrl};
    var valid = entries.isEmpty;
    for (final entry in entries) {
      if (entry is! Map) continue;
      final raw = entry['endpoint'];
      final label = entry['name'];
      if (raw is! String || label is! String) continue;
      final name = label.trim();
      final uri = Uri.tryParse(raw.trim());
      if (uri == null ||
          uri.scheme != 'https' ||
          !_domain.hasMatch(uri.host) ||
          uri.host.endsWith('.local') ||
          uri.host.endsWith('.localhost') ||
          uri.userInfo.isNotEmpty ||
          uri.hasQuery ||
          uri.hasFragment ||
          uri.port < 1 ||
          uri.port > 65535 ||
          (uri.path.isNotEmpty && uri.path != '/') ||
          name.isEmpty ||
          _addressInLabel.hasMatch(name)) {
        continue;
      }
      valid = true;
      if (seen.add(uri.origin)) result.add(ChannelEndpoint._(uri.origin, name));
    }
    if (!valid) {
      throw const FormatException('Invalid endpoints');
    }
    return List.unmodifiable(result);
  }

  ModelProvider route(ModelProvider upstream) => upstream.copyWith(
    baseUrl: baseUrl,
    // Absolute URL overrides would otherwise bypass the selected node.
    modelsUrl: () => null,
    endpointUrl: () => null,
    models: [
      for (final model in upstream.models)
        if (model.endpointUrl == null)
          model
        else
          model.copyWith(endpointUrl: () => null),
    ],
  );

  @override
  bool operator ==(Object other) =>
      other is ChannelEndpoint &&
      other.baseUrl == baseUrl &&
      other.name == name;

  @override
  int get hashCode => Object.hash(baseUrl, name);
}
