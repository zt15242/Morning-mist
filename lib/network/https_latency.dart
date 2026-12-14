import 'dart:async';
import 'dart:io';

import 'network_proxy_io.dart';
import 'proxy_settings.dart';
import 'tls.dart';

/// Elapsed time until a fresh, verified HTTPS connection is ready. Resolve
/// the app's proxy settings and load trust roots outside the measurement.
Future<Duration?> httpsLatency(
  Uri uri, {
  Duration timeout = const Duration(seconds: 4),
  SecurityContext? context,
  ProxyRoute? route,
  bool Function()? cancelled,
}) async {
  if (uri.scheme != 'https' || uri.host.isEmpty) return null;
  final proxy =
      route ??
      await NetworkProxy.instance.resolve(
        maxAge: NetworkProxy.connectionMaxAge,
      );
  final roots = context ?? await upstreamSecurityContext();
  final samples = <Duration>[];
  for (var i = 0; i < 3; i++) {
    if (cancelled?.call() ?? false) return null;
    // A separate client for each sample prevents connection pool reuse.
    final client = HttpClient(context: roots)
      ..findProxy = proxy.findProxy
      ..connectionTimeout = timeout;
    try {
      final watch = Stopwatch()..start();
      // headUrl completes after DNS, TCP, any proxy tunnel and TLS. Never
      // write or close the request: it must not reach the HTTP application.
      final request = await client.headUrl(uri).timeout(timeout);
      watch.stop();
      request.done.ignore();
      request.abort();
      samples.add(watch.elapsed);
    } on IOException {
      // A rejected certificate or connection isn't a fast response.
    } on TimeoutException {
      // Also bounds the proxy CONNECT and TLS handshake.
    } finally {
      client.close(force: true);
    }
  }
  return medianLatency(samples);
}

/// Require a majority of successful handshakes. With two successes the
/// median is their mean, so a single fast outlier never stands alone.
Duration? medianLatency(List<Duration> samples) {
  if (samples.length < 2) return null;
  final sorted = [...samples]..sort();
  final middle = sorted.length ~/ 2;
  if (sorted.length.isOdd) return sorted[middle];
  return (sorted[middle - 1] + sorted[middle]) ~/ 2;
}
