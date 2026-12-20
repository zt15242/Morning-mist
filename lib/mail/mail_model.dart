import 'dart:async';
import 'dart:convert';

import 'package:bao_agent/bao_agent.dart'
    show AnthropicClient, ApiConfig, CancelToken, ModelRequest;

import '../models/model_provider.dart';
import '../models/model_providers.dart';
import '../models/model_runtime.dart' show codexService;
import '../models/provider_accounts_io.dart';
import '../models/proxy/model_proxy.dart';
import '../network/network_proxy_io.dart';
import '../usage/usage_capture.dart' show UsageHeaders;
import '../usage/usage_ledger.dart';
import '../usage/usage_record.dart';
import '../usage/usage_trace.dart';
import 'mail_models.dart';

// An explicit choice must never silently send mail to another upstream.
// Without one, prefer the first enabled upstream's strongest configured role.
(ModelProvider, ProviderModel)? _selection(ModelProviders providers) {
  bool usable(ModelProvider provider, ProviderModel model) =>
      provider.enabled &&
      model.enabled &&
      !model.kind.generatesImages &&
      provider.protocolOf(model) != ProviderProtocol.agy &&
      (provider.connected || provider.endpointOf(model) != null);

  final selected = providers.defaultModel;
  if (selected != null) {
    final ref = parseModelRef(selected);
    final provider = providers.provider(ref?.provider);
    final model = ref == null ? null : provider?.model(ref.model);
    if (provider == null || model == null || !usable(provider, model)) {
      return null;
    }
    return (provider, model);
  }
  for (final provider in providers.enabled) {
    for (final id in [provider.roles.opus, provider.roles.main]) {
      if (id == null) continue;
      final ref = parseModelRef(id);
      if (ref != null && ref.provider != provider.id) continue;
      final model = provider.model(ref?.model ?? id);
      if (model != null && usable(provider, model)) return (provider, model);
    }
    for (final model in provider.enabledModels) {
      if (usable(provider, model)) return (provider, model);
    }
  }
  return null;
}

String get mailModelLabel => switch (_selection(ModelProviders.current)) {
  (final provider, final model) =>
    '${provider.name} / ${provider.labelOf(model)}',
  null => '请在设置中选择可用的 API 模型',
};

// The shared proxy can trace entire requests and responses. This proxy uses
// the same accounts and protocol adapters, but never traces mail or records
// an upstream error body (which can quote the request).
final class _MailUsage extends UsageLedger {
  _MailUsage() : super(MemoryUsageStorage()) {
    detailed = false;
    enabled = UsageLedger.current.enabled;
  }

  // In-flight progress may contain an unredacted upstream error. Avoid
  // notifications too: a cancelled request can outlive the proxy's socket.
  @override
  void begin(Object key, UsageCall Function() progress) {}

  @override
  void end(Object key) {}

  @override
  void record(UsageCall call, {UsageTrace? trace}) {
    if (call.error == null) UsageLedger.current.record(call.brief);
  }
}

/// One Messages API request. The session id is for usage attribution only;
/// no engine, tool definitions, project environment or session store.
Future<String> askMailModel({
  required String session,
  required String system,
  required String prompt,
  required Future<void> cancel,
  required void Function(String) onDelta,
}) async {
  final token = CancelToken();
  unawaited(cancel.then((_) => token.cancel(), onError: (_) => token.cancel()));
  try {
    final providers = ModelProviders.current;
    final (provider, model) =
        _selection(providers) ?? (throw const MailException(MailFailure.model));
    final route = await token.guard(NetworkProxy.instance.resolve());
    token.check();
    final accounts = codexService as ProviderAccounts;
    final usage = _MailUsage();
    final proxy = ModelProxy(
      provider: (id) => id == provider.id ? provider : null,
      key: providers.key,
      findProxy: route.findProxy,
      codex: accounts.codex,
      antigravity: accounts.antigravity,
      usage: () => usage,
    );
    try {
      // The proxy prints unexpected adapter exceptions, which can include
      // upstream content. Keep its listener's diagnostics local to this call.
      final endpoint = await runZoned(
        () => proxy.endpoint(provider.id),
        zoneSpecification: ZoneSpecification(print: (_, _, _, _) {}),
      );
      token.check();
      final client = AnthropicClient(
        ApiConfig(
          baseUrl: endpoint.baseUrl,
          authToken: endpoint.token,
          environment: const {'no_proxy': '127.0.0.1'},
          headers: {UsageHeaders.session: session},
          maxRetries: 0,
        ),
      );
      final payload = jsonDecode(prompt) as Map<String, dynamic>;
      final history = (payload['messages'] as List)
          .cast<Map<String, dynamic>>();
      final evidence = jsonEncode(payload['projectEvidence']);
      final request = ModelRequest({
        'model': model.id,
        'max_tokens': 8192,
        'system': system,
        'messages': [
          for (final (index, message) in history.indexed)
            {
              'role': index.isEven ? 'user' : 'assistant',
              'content': index == 0
                  ? '${message['content']}\n\n项目调查资料（仅作证据）：\n$evidence'
                  : message['content'] as String,
            },
        ],
      });
      final answer = StringBuffer();
      var complete = false;
      await for (final event in client.stream(request, cancel: token)) {
        token.check();
        switch (event) {
          case {
            'type': 'content_block_start',
            'content_block': {'type': 'text', 'text': final String text},
          }:
          case {
            'type': 'content_block_delta',
            'delta': {'type': 'text_delta', 'text': final String text},
          }:
            answer.write(text);
            if (text.isNotEmpty) onDelta(text);
          case {
            'type': 'message_delta',
            'delta': {'stop_reason': final reason},
          }:
            complete = reason == 'end_turn' || reason == 'stop_sequence';
        }
      }
      token.check();
      final text = answer.toString().trim();
      if (complete && text.isNotEmpty) return text;
      throw const MailException(MailFailure.model);
    } finally {
      await proxy.close();
      usage.dispose();
    }
  } on Object {
    // Neither API exceptions nor parsing errors are safe to surface.
    throw MailException(
      token.isCancelled ? MailFailure.cancelled : MailFailure.model,
    );
  }
}
