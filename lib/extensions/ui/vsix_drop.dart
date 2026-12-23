// Dropping extensions on the workbench: a `.vsix` shows what it is (its
// manifest, whether it works with this VS Code and platform, its
// capability) and installs once confirmed; a folder with an extension's
// `package.json` is offered to run as a development extension (the
// workbench restarts the extension host with it in
// `extensionDevelopmentLocationURI`).
//
// The workbench's drop handling (lib/ide/ide_workbench.dart) calls
// [handleExtensionDrop] with the dropped paths first; it returns whether
// it took them.

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../../ide/ide_button.dart';
import '../../ide/ide_dialog.dart';
import '../../ide/ide_modal.dart';
import '../../l10n/l10n.dart';
import '../../theme/codicons.dart';
import '../../theme/workbench_theme.dart' show themeColors;
import '../capabilities/capability_analysis.dart';
import '../gallery/extension_management_backend.dart';
import '../vsix/target_platform.dart';
import '../vsix/vsix_reader.dart';
import 'extension_widgets.dart';

/// What a dropped path is.
enum ExtensionDropKind { vsix, developmentFolder, other }

Future<ExtensionDropKind> classifyExtensionDrop(String path) async {
  if (path.toLowerCase().endsWith('.vsix') && await File(path).exists()) {
    return ExtensionDropKind.vsix;
  }
  if (await FileSystemEntity.isDirectory(path) &&
      await isExtensionFolder(path)) {
    return ExtensionDropKind.developmentFolder;
  }
  return ExtensionDropKind.other;
}

/// Handles the extensions among [paths]: each .vsix through
/// [showVsixInstallSheet], each extension folder by asking, then
/// [onLoadDevelopmentFolder]. Returns false when none was an extension
/// (the workbench opens them as it would).
Future<bool> handleExtensionDrop(
  BuildContext context,
  List<String> paths, {
  required ExtensionManagementBackend backend,
  required ValueChanged<String> onLoadDevelopmentFolder,
  String? locale,
  ValueChanged<InstalledExtension>? onInstalled,
}) async {
  final kinds = [for (final path in paths) await classifyExtensionDrop(path)];
  if (kinds.every((kind) => kind == ExtensionDropKind.other)) return false;
  for (final (index, path) in paths.indexed) {
    if (!context.mounted) break;
    switch (kinds[index]) {
      case ExtensionDropKind.vsix:
        final installed = await showVsixInstallSheet(
          context,
          path,
          backend: backend,
          locale: locale,
        );
        if (installed != null) onInstalled?.call(installed);
      case ExtensionDropKind.developmentFolder:
        final l10n = context.l10n;
        final choice = await showIdeDialog(
          context,
          message: l10n.extsDevFolderTitle,
          detail: l10n.extsDevFolderDetail(p.basename(path)),
          buttons: [l10n.extsDevFolderLoad],
          type: IdeDialogType.question,
        );
        if (choice == 0) onLoadDevelopmentFolder(path);
      case ExtensionDropKind.other:
        break;
    }
  }
  return true;
}

/// Shows what the .vsix at [path] is and installs it once confirmed:
/// what it installed, or null.
Future<InstalledExtension?> showVsixInstallSheet(
  BuildContext context,
  String path, {
  required ExtensionManagementBackend backend,
  String? locale,
}) => showIdeModal<InstalledExtension>(
  context,
  alignment: const Alignment(0, -0.6),
  builder: (context) => Align(
    alignment: const Alignment(0, -0.6),
    child: VsixInstallSheet(
      path: path,
      backend: backend,
      locale: locale,
      onClose: (installed) => Navigator.pop(context, installed),
    ),
  ),
);

/// The confirmation: the package's manifest, compatibility and capability,
/// and Install.
class VsixInstallSheet extends StatefulWidget {
  const VsixInstallSheet({
    super.key,
    required this.path,
    required this.backend,
    required this.onClose,
    this.locale,
    this.platform,
  });

  final String path;
  final ExtensionManagementBackend backend;
  final ValueChanged<InstalledExtension?> onClose;
  final String? locale;

  /// This machine's when null.
  final ExtensionTargetPlatform? platform;

  @override
  State<VsixInstallSheet> createState() => _VsixInstallSheetState();
}

class _VsixInstallSheetState extends State<VsixInstallSheet> {
  late final Future<_Preview> _preview = _read();
  bool _installing = false;
  Object? _error;

  Future<_Preview> _read() async {
    final package = await ExtensionPackage.openVsix(
      widget.path,
      locale: widget.locale,
    );
    try {
      final capability = await analyzeExtensionPackage(package);
      final installed = await widget.backend.getInstalled();
      final current = installed
          .where((e) => e.key == package.manifest.key)
          .firstOrNull;
      final available = {
        for (final extension in installed)
          if (extension.enabled) extension.key,
      };
      final dependencies = [
        for (final dependency in package.manifest.extensionDependencies)
          if (!available.contains(dependency.toLowerCase())) dependency,
      ];
      return _Preview(package, capability, current, dependencies);
    } finally {
      await package.close();
    }
  }

  Future<void> _install(_Preview preview) async {
    setState(() {
      _installing = true;
      _error = null;
    });
    try {
      final installed = await widget.backend.install(
        widget.path,
        options: ExtensionInstallOptions(
          preRelease: preview.package.manifest.preRelease,
        ),
      );
      if (mounted) widget.onClose(installed);
    } catch (error) {
      if (mounted) {
        setState(() {
          _installing = false;
          _error = error;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final width = math.max(
      480.0,
      math.min(600.0, MediaQuery.sizeOf(context).width * .9),
    );
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            widget.onClose(null),
      },
      child: Focus(
        autofocus: true,
        child: FutureBuilder<_Preview>(
          future: _preview,
          builder: (context, snapshot) {
            final preview = snapshot.data;
            return IdeModal(
              width: width,
              alignment: const Alignment(0, -0.35),
              title: l10n.extsVsixTitle,
              onClose: () => widget.onClose(null),
              handleEscape: false,
              autofocusScope: false,
              actions: [
                IdeButton(
                  label: l10n.commonCancel,
                  secondary: true,
                  onPressed: () => widget.onClose(null),
                ),
                IdeButton(
                  label: l10n.extInstall,
                  spinning: _installing,
                  onPressed:
                      preview == null ||
                          _installing ||
                          !preview.installable(
                            widget.platform ?? ExtensionTargetPlatform.current,
                          )
                      ? null
                      : () => unawaited(_install(preview)),
                ),
              ],
              child: snapshot.hasError
                  ? _problem(
                      l10n.extsVsixInvalid(
                        p.basename(widget.path),
                        _errorText(snapshot.error!),
                      ),
                    )
                  : preview == null
                  ? const SizedBox(
                      height: 80,
                      child: Center(
                        child: SizedBox.square(
                          dimension: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                      ),
                    )
                  : _content(context, preview),
            );
          },
        ),
      ),
    );
  }

  String _errorText(Object error) => switch (error) {
    ExtensionPackageException(:final message) => message,
    _ => '$error',
  };

  Widget _problem(String text) => Row(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Icon(Codicons.error, size: 16, color: themeColors['errorForeground']),
      const SizedBox(width: 8),
      Expanded(
        child: Text(
          text,
          style: TextStyle(fontSize: 13, color: themeColors['foreground']),
        ),
      ),
    ],
  );

  Widget _content(BuildContext context, _Preview preview) {
    final l10n = context.l10n;
    final colors = themeColors;
    final manifest = preview.package.manifest;
    final platform = widget.platform ?? ExtensionTargetPlatform.current;
    final foreground = colors['editorWidget.foreground'];
    final muted = colors['descriptionForeground'];
    final ok = colors.get('testing.iconPassed') ?? const Color(0xFF73C991);
    final bad = colors['errorForeground'];
    Widget check(bool good, String text) => Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            good ? Codicons.check : Codicons.error,
            size: 14,
            color: good ? ok : bad,
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              text,
              style: TextStyle(fontSize: 12, color: foreground),
            ),
          ),
        ],
      ),
    );
    final current = preview.current;
    final platformOk = manifest.targetPlatform.isCompatibleWith(platform);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ExtensionIcon(bytes: manifest.iconBytes, size: 48),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    manifest.label,
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                      color: foreground,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '${manifest.id} · v${manifest.version}'
                    '${manifest.preRelease ? ' · ${l10n.extsPreRelease}' : ''}',
                    style: TextStyle(fontSize: 12, color: muted),
                  ),
                  if (manifest.description case final description?)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(
                        description,
                        style: TextStyle(fontSize: 13, color: foreground),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        check(
          manifest.engineCompatible,
          manifest.engineCompatible
              ? l10n.extsEngineCompatible(manifest.engine ?? '*')
              : manifest.engineNotices
                    .map((notice) => engineNoticeText(l10n, notice))
                    .join(' '),
        ),
        check(
          platformOk,
          platformOk
              ? l10n.extsPlatformCompatible(
                  manifest.targetPlatform.isSpecific
                      ? manifest.targetPlatform.label
                      : l10n.extsPlatformUniversal,
                )
              : l10n.extsVsixPlatformMismatch(
                  manifest.targetPlatform.label,
                  platform.label,
                ),
        ),
        if (preview.dependencies.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              l10n.extsVsixDependencies(preview.dependencies.join(', ')),
              style: TextStyle(fontSize: 12, color: foreground),
            ),
          ),
        if (current != null)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Row(
              children: [
                Icon(Codicons.info, size: 14, color: muted),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    l10n.extsVsixReplaces(current.version),
                    style: TextStyle(fontSize: 12, color: foreground),
                  ),
                ),
              ],
            ),
          ),
        const SizedBox(height: 12),
        CapabilitySummary(preview.capability),
        if (_error case final error?)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: _problem(l10n.extInstallError(manifest.id, '$error')),
          ),
      ],
    );
  }
}

class _Preview {
  _Preview(this.package, this.capability, this.current, this.dependencies);

  final ExtensionPackage package;
  final CapabilityReport capability;

  /// The installed version it replaces.
  final InstalledExtension? current;
  final List<String> dependencies;

  bool installable(ExtensionTargetPlatform platform) =>
      package.manifest.engineCompatible &&
      package.manifest.targetPlatform.isCompatibleWith(platform);
}
