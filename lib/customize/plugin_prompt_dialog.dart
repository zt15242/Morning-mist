import 'package:flutter/widgets.dart';

import '../ide/ide_button.dart';
import '../ide/ide_hover.dart';
import '../ide/ide_input.dart';
import '../ide/ide_modal.dart';
import '../ide/ide_menu.dart';
import '../kernel/plugins/plugin_status.dart'
    show
        PluginPromptFormField,
        PluginPromptFormFieldType,
        PluginPromptFormRequest,
        PluginPromptRequest;
import '../l10n/l10n.dart';
import '../settings/pages/settings_dropdown.dart';
import '../settings/pages/settings_widgets.dart' show SettingsText;
import '../theme/codicons.dart';

/// Displays a modal input dialog requested by a plugin via `host/promptInput`.
///
/// Resolves localized labels from [request] using the ambient [Locale],
/// supports masked secret input and [PluginPromptRequest.defaultValue], submits
/// on Enter, and returns the entered string or `null` when cancelled/dismissed.
Future<String?> showPluginPromptDialog(
  BuildContext context,
  PluginPromptRequest request,
) => showIdeModal<String>(
  context,
  builder: (context) => _PluginPromptModal(request: request),
);

/// Displays a `host/promptForm` request and returns only visible field values.
Future<Map<String, String>?> showPluginPromptFormDialog(
  BuildContext context,
  PluginPromptFormRequest request,
) => showIdeModal<Map<String, String>>(
  context,
  builder: (context) => _PluginPromptFormModal(request: request),
);

class _PluginPromptFormModal extends StatefulWidget {
  const _PluginPromptFormModal({required this.request});

  final PluginPromptFormRequest request;

  @override
  State<_PluginPromptFormModal> createState() => _PluginPromptFormModalState();
}

class _PluginPromptFormModalState extends State<_PluginPromptFormModal> {
  late final _inputs = {
    for (final field in widget.request.fields)
      if (field.type == PluginPromptFormFieldType.text)
        field.key: TextEditingController(text: field.defaultValue),
  };
  late final _choices = {
    for (final field in widget.request.fields)
      if (field.type == PluginPromptFormFieldType.select)
        field.key: field.defaultValue,
  };
  late final _autofocusKey = _visibleFields.firstOrNull?.key;
  bool _closed = false;

  String _value(String key) => _inputs[key]?.text ?? _choices[key] ?? '';

  Iterable<PluginPromptFormField> get _visibleFields =>
      widget.request.fields.where(
        (field) => field.showWhen.every(
          (condition) => condition.anyOf.contains(_value(condition.key)),
        ),
      );

  @override
  void dispose() {
    for (final controller in _inputs.values) {
      controller.dispose();
    }
    super.dispose();
  }

  void _close([Map<String, String>? values]) {
    if (_closed) return;
    _closed = true;
    Navigator.of(context).pop<Map<String, String>>(values);
  }

  Widget _field(PluginPromptFormField field, String locale) {
    final label = field.label.resolve(locale);
    final placeholder = field.placeholder?.resolve(locale);
    final choice = _choices[field.key];
    return Padding(
      key: ValueKey(field.key),
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(field.required ? '$label *' : label, style: SettingsText.label),
          const SizedBox(height: 5),
          if (_inputs[field.key] case final controller?)
            IdeInputBox(
              controller: controller,
              placeholder: placeholder,
              semanticsLabel: label,
              obscureText: field.secret,
              autofocus: field.key == _autofocusKey,
              onChanged: (_) => setState(() {}),
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
            )
          else
            SettingsDropdown(
              current: choice == null
                  ? placeholder ?? context.l10n.pluginsConfigSelectPlaceholder
                  : field.options
                        .firstWhere((option) => option.value == choice)
                        .label
                        .resolve(locale),
              semanticLabel: label,
              entries: () => [
                for (final option in field.options)
                  IdeMenuAction(
                    option.label.resolve(locale),
                    checked: option.value == choice,
                    onSelected: () =>
                        setState(() => _choices[field.key] = option.value),
                  ),
              ],
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final locale =
        Localizations.maybeLocaleOf(context)?.toLanguageTag() ?? 'en';
    final request = widget.request;
    final message = request.message?.resolve(locale);
    final fields = _visibleFields.toList();
    final complete = fields.every(
      (field) =>
          !field.required ||
          (field.type == PluginPromptFormFieldType.select
              ? _choices[field.key] != null
              : _value(field.key).trim().isNotEmpty),
    );
    return IdeModal(
      title: request.title.resolve(locale),
      maxWidth: 440,
      onClose: _close,
      actions: [
        IdeButton(label: l10n.commonCancel, secondary: true, onPressed: _close),
        IdeButton(
          label:
              request.submitLabel?.resolve(locale) ?? l10n.pluginsPromptConfirm,
          onPressed: complete
              ? () => _close({
                  for (final field in fields) field.key: _value(field.key),
                })
              : null,
        ),
      ],
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (message != null && message.isNotEmpty) ...[
              Text(message, style: SettingsText.description),
              const SizedBox(height: 12),
            ],
            for (final field in fields) _field(field, locale),
          ],
        ),
      ),
    );
  }
}

class _PluginPromptModal extends StatefulWidget {
  const _PluginPromptModal({required this.request});

  final PluginPromptRequest request;

  @override
  State<_PluginPromptModal> createState() => _PluginPromptModalState();
}

class _PluginPromptModalState extends State<_PluginPromptModal> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.request.defaultValue ?? '',
  );
  late bool _obscure = widget.request.secret;
  bool _closed = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    if (_closed) return;
    _closed = true;
    Navigator.of(context).pop<String>(_controller.text);
  }

  void _cancel() {
    if (_closed) return;
    _closed = true;
    Navigator.of(context).pop<String>(null);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final locale =
        Localizations.maybeLocaleOf(context)?.toLanguageTag() ?? 'en';
    final request = widget.request;
    final title = request.title.resolve(locale).trim();
    final message = request.message?.resolve(locale).trim();
    final placeholder = request.placeholder?.resolve(locale).trim();
    final confirmText = request.confirmLabel?.resolve(locale).trim();
    final confirmLabel = (confirmText != null && confirmText.isNotEmpty)
        ? confirmText
        : l10n.pluginsPromptConfirm;
    final effectivePlaceholder = (placeholder != null && placeholder.isNotEmpty)
        ? placeholder
        : null;

    return IdeModal(
      title: title,
      maxWidth: 440,
      onClose: _cancel,
      actions: [
        IdeButton(
          label: l10n.commonCancel,
          secondary: true,
          onPressed: _cancel,
        ),
        IdeButton(label: confirmLabel, onPressed: _submit),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (message != null && message.isNotEmpty) ...[
            Text(message, style: SettingsText.description),
            const SizedBox(height: 10),
          ],
          IdeInputBox(
            controller: _controller,
            placeholder: effectivePlaceholder,
            semanticsLabel: effectivePlaceholder ?? title,
            obscureText: _obscure,
            autofocus: true,
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
            onSubmitted: (_) => _submit(),
            toggles: [
              if (request.secret)
                IdeActionButton(
                  icon: _obscure ? Codicons.eye : Codicons.eyeClosed,
                  tooltip: _obscure
                      ? l10n.pluginsPromptShowSecret
                      : l10n.pluginsPromptHideSecret,
                  iconSize: 14,
                  onPressed: () => setState(() => _obscure = !_obscure),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
