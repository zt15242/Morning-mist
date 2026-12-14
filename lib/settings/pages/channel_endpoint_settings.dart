import 'dart:async';

import 'package:flutter/material.dart';

import '../../channel/account/channel_account.dart';
import '../../ide/ide_button.dart';
import '../../l10n/l10n.dart';
import '../../network/https_latency.dart';
import '../../theme/codicons.dart';
import 'settings_widgets.dart';

extension EndpointLabel on ChannelEndpoint {
  String label(AppLocalizations l10n) => switch (this) {
    ChannelEndpoint.primary => l10n.channelEndpointPrimary,
    ChannelEndpoint.direct => l10n.channelEndpointDirect,
    _ => name,
  };
}

/// Probe only while the account page is open. Each result appears as soon
/// as it is ready, even if the other endpoint is timing out.
class ChannelEndpointSettings extends StatefulWidget {
  const ChannelEndpointSettings({
    super.key,
    required this.endpoints,
    required this.refreshEndpoints,
    required this.syncFailed,
    required this.selected,
    required this.onSelected,
    this.probe,
  });

  final List<ChannelEndpoint> endpoints;
  final Future<List<ChannelEndpoint>> Function() refreshEndpoints;
  final bool syncFailed;
  final ChannelEndpoint selected;
  final ValueChanged<ChannelEndpoint>? onSelected;
  final Future<Duration?> Function(Uri)? probe;

  @override
  State<ChannelEndpointSettings> createState() =>
      _ChannelEndpointSettingsState();
}

class _ChannelEndpointSettingsState extends State<ChannelEndpointSettings> {
  final _results = <ChannelEndpoint, Duration?>{};
  Timer? _timer;
  bool _checking = false;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
    _timer = Timer.periodic(
      const Duration(seconds: 30),
      (_) => unawaited(_refresh()),
    );
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  void didUpdateWidget(ChannelEndpointSettings oldWidget) {
    super.didUpdateWidget(oldWidget);
    // The account refresh button can also update the catalog.
    if (widget.endpoints != oldWidget.endpoints) {
      _results.removeWhere((node, _) => !widget.endpoints.contains(node));
      if (!_checking) {
        unawaited(
          _measure([
            for (final node in widget.endpoints)
              if (!_results.containsKey(node)) node,
          ]),
        );
      }
    }
  }

  Future<void> _refresh() async {
    if (_checking) return;
    setState(() => _checking = true);
    try {
      final nodes = await widget.refreshEndpoints();
      if (mounted) await _measure(nodes);
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  Future<void> _measure(List<ChannelEndpoint> nodes) async {
    await Future.wait(
      nodes.map((node) async {
        Duration? result;
        try {
          final uri = Uri.parse(node.baseUrl);
          result =
              await (widget.probe?.call(uri) ??
                  httpsLatency(uri, cancelled: () => !mounted));
        } on Exception {
          // Socket errors can contain the address. Show only reachability.
          result = null;
        }
        if (mounted) setState(() => _results[node] = result);
      }),
    );
  }

  String _latency(ChannelEndpoint node, AppLocalizations l10n) {
    if (!_results.containsKey(node)) return l10n.channelEndpointChecking;
    final elapsed = _results[node];
    if (elapsed == null) return l10n.channelEndpointUnreachable;
    if (elapsed.inMilliseconds == 0) return '<1 ms';
    return '${elapsed.inMilliseconds} ms';
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return SettingsGroup(
      title: l10n.channelEndpointTitle,
      description: widget.syncFailed
          ? l10n.channelEndpointSyncFailed
          : l10n.channelEndpointDescription,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          child: Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              for (final node in widget.endpoints)
                Semantics(
                  selected: widget.selected == node,
                  child: IdeButton(
                    label: '${node.label(l10n)}   ${_latency(node, l10n)}',
                    icon: widget.selected == node ? Codicons.check : null,
                    secondary: widget.selected != node,
                    onPressed: widget.onSelected == null
                        ? null
                        : () {
                            if (widget.selected != node) {
                              widget.onSelected!(node);
                            }
                          },
                  ),
                ),
              IdeButton(
                label: l10n.channelEndpointRefresh,
                icon: Codicons.refresh,
                spinning: _checking,
                secondary: true,
                onPressed: _checking ? null : () => unawaited(_refresh()),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
