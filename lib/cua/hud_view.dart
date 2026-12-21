import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../l10n/l10n.dart';
import '../platform/app_platform.dart';
import '../theme/app_theme.dart';
import '../workspace/window_controls.dart';
import 'hud_controller.dart';
import 'hud_planner.dart';

class HudView extends StatefulWidget {
  const HudView({super.key, required this.controller, required this.viewId});
  final HudController controller;
  final int viewId;

  @override
  State<HudView> createState() => _HudViewState();
}

class _HudViewState extends State<HudView> {
  HudController get hud => widget.controller;
  final _text = TextEditingController();
  final _focus = FocusNode(debugLabel: 'OpenSkydive command');
  int _shown = -1;
  bool _listening = false;
  bool _adjusting = false;
  final _strip = GlobalKey();
  int? _pointer;
  Offset? _grab;
  bool _moved = false;
  String _prefix = '';
  String? _hint;

  @override
  void initState() {
    super.initState();
    WindowControls.handleEditCommands(widget.viewId);
    WindowControls.setMenuCommands(widget.viewId, (command) {
      if (command.endsWith('.close') || command.endsWith('.closeWindow')) {
        hud.hide();
      }
      if (command.endsWith('.new')) _new();
    });
    hud.addListener(_sync);
    hud.host.onHudSpeech = _speech;
    _sync();
  }

  void _sync() {
    if (!hud.visible) {
      _pointer = null;
      _adjusting = false;
      _stopListening();
    } else if (_shown != hud.presentation) {
      _shown = hud.presentation;
      _hint = null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && hud.visible) _focus.requestFocus();
      });
    }
    setState(() {});
  }

  @override
  void dispose() {
    _stopListening();
    hud.host.onHudSpeech = null;
    hud.removeListener(_sync);
    WindowControls.setMenuCommands(widget.viewId, null);
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _stopListening() {
    if (!_listening) return;
    _listening = false;
    unawaited(hud.host.stopListeningHud());
  }

  void _speech(String text, String state) {
    if (!mounted || !hud.visible || !_listening) return;
    if (text.isNotEmpty) {
      final draft = _prefix + text;
      _text.value = TextEditingValue(
        text: draft,
        selection: TextSelection.collapsed(offset: draft.length),
      );
    }
    setState(() {
      _listening = state == 'partial';
      _hint = switch (state) {
        'denied' => context.l10n.hudDenied,
        'unavailable' => context.l10n.hudUnavailable,
        _ => null,
      };
    });
    if (!_listening) _focus.requestFocus();
  }

  Future<void> _dictate() async {
    _focus.requestFocus();
    if (_listening) {
      setState(_stopListening);
      return;
    }
    if (AppPlatform.isWindows) {
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted || !hud.visible || !_focus.hasFocus) return;
      if (!await hud.windows.host.dictateHud() && mounted) {
        setState(() => _hint = context.l10n.hudWindowsVoice);
      }
      return;
    }
    final locale = Localizations.localeOf(context);
    setState(() {
      _hint = null;
      _prefix = _text.text;
      _listening = true;
    });
    if (await hud.host.listenHud(
          locale.languageCode == 'zh' ? 'zh-CN' : 'en-US',
        ) !=
        true) {
      _speech('', 'unavailable');
    }
  }

  void _new() {
    if (hud.busy || hud.approval) return;
    _stopListening();
    _hint = null;
    hud.newTask();
    _text.clear();
    _focus.requestFocus();
  }

  void _send() {
    if (_listening || !_text.value.composing.isCollapsed) return;
    if (hud.send(_text.text, context.l10n, steer: hud.busy)) {
      _text.clear();
      _focus.requestFocus();
    }
  }

  KeyEventResult _key(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent || !_text.value.composing.isCollapsed) {
      return KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.escape) {
      if (hud.choosing) {
        hud.menu(false);
      } else if (hud.reading) {
        hud.details();
      } else if (_adjusting) {
        _toggleTransparency();
      } else if (_listening) {
        setState(_stopListening);
      } else {
        hud.hide();
      }
      return KeyEventResult.handled;
    }
    if (AppPlatform.isMacOS
        ? HardwareKeyboard.instance.isMetaPressed
        : HardwareKeyboard.instance.isControlPressed) {
      final zoom = switch (event.logicalKey) {
        LogicalKeyboardKey.minus => hud.zoom - 10,
        LogicalKeyboardKey.equal => hud.zoom + 10,
        LogicalKeyboardKey.digit0 => 100,
        _ => null,
      };
      if (zoom != null) {
        hud.setZoom(zoom);
        return KeyEventResult.handled;
      }
    }
    if (event.logicalKey == LogicalKeyboardKey.keyN &&
        (AppPlatform.isMacOS
            ? HardwareKeyboard.instance.isMetaPressed
            : HardwareKeyboard.instance.isControlPressed)) {
      _new();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  // Only the grip and project title move the panel. The field keeps its
  // text-selection gestures, and action buttons keep their own presses.
  Widget _dragRegion(Widget child) => MouseRegion(
    cursor: SystemMouseCursors.grab,
    child: Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: (event) {
        if (event.buttons != kPrimaryButton || _pointer != null) return;
        final strip = _strip.currentContext!.findRenderObject()! as RenderBox;
        _grab = event.position - strip.localToGlobal(Offset.zero);
        _pointer = event.pointer;
        _moved = false;
      },
      onPointerMove: (event) {
        if (event.pointer != _pointer || event.buttons != kPrimaryButton) {
          return;
        }
        _moved = true;
        unawaited(hud.layout(grab: _grab));
      },
      onPointerUp: (event) {
        if (event.pointer != _pointer) return;
        _pointer = null;
        if (_moved) unawaited(hud.layout(grab: _grab, save: true));
      },
      onPointerCancel: (event) {
        if (event.pointer == _pointer) _pointer = null;
      },
      child: child,
    ),
  );

  void _toggleTransparency() {
    setState(() => _adjusting = !_adjusting);
    if (!_adjusting) _focus.requestFocus();
  }

  // The overlay is the native panel itself. At small zoom levels neither
  // side of the icon has enough vertical space for a full line of text.
  static Offset _hintPosition(TooltipPositionContext layout) {
    final panel = layout.overlaySize;
    final tip = layout.tooltipSize;
    final target = layout.target;
    final scale = panel.width / 560;
    final gap = 9 * scale + 3; // Half the painted icon plus breathing room.
    final below = target.dy + gap;
    final above = target.dy - gap - tip.height;
    final roomX = panel.width - tip.width;
    final roomY = panel.height - tip.height;
    final inset = (roomX / 2).clamp(0.0, 18.0);
    final x = (target.dx - tip.width / 2).clamp(inset, roomX - inset);
    if (below <= roomY - 4) return Offset(x, below);
    if (above >= 4) return Offset(x, above);
    return Offset(
      (target.dx - 16 * scale - 4 - tip.width).clamp(inset, roomX - inset),
      (target.dy - tip.height / 2).clamp(0.0, roomY),
    );
  }

  Widget _button(
    IconData icon,
    String title,
    VoidCallback? tap, {
    bool filled = false,
  }) => Semantics(
    container: true,
    child: Tooltip(
      message: title,
      positionDelegate: _hintPosition,
      constraints: const BoxConstraints(minHeight: 20, maxWidth: 248),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      ignorePointer: true,
      child: IconButton(
        onPressed: tap,
        icon: Icon(icon, size: 18),
        style: IconButton.styleFrom(
          fixedSize: const Size.square(32),
          minimumSize: const Size.square(32),
          padding: EdgeInsets.zero,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          foregroundColor: filled ? AppColors.code : AppColors.textMuted,
          backgroundColor: filled ? AppColors.accent : null,
          disabledForegroundColor: AppColors.textFaint,
        ),
      ),
    ),
  );

  Widget _sheet(String title, VoidCallback close, Widget content) => Column(
    children: [
      Row(
        children: [
          const SizedBox(width: 16),
          Expanded(
            child: _dragRegion(
              Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: AppColors.text,
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
          _button(Icons.close_rounded, context.l10n.commonClose, close),
          const SizedBox(width: 8),
        ],
      ),
      Expanded(child: content),
    ],
  );

  Widget _picker() {
    final l = context.l10n;
    final models = hudModels();
    final chat = hud.chatChoices;
    Widget row(
      String label,
      bool selected,
      VoidCallback tap, {
      bool live = false,
    }) => InkWell(
      onTap: () {
        tap();
        _focus.requestFocus();
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 5),
        child: Row(
          children: [
            Icon(
              selected
                  ? Icons.check_rounded
                  : live
                  ? Icons.videocam_outlined
                  : Icons.circle_outlined,
              size: 14,
              color: selected ? AppColors.accent : AppColors.textMuted,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                label,
                style: TextStyle(color: AppColors.text, fontSize: 13),
              ),
            ),
          ],
        ),
      ),
    );
    return _sheet(
      l.hudModels,
      () => hud.menu(false),
      ListView(
        padding: const EdgeInsets.only(bottom: 12),
        children: [
          row(l.hudDefault, !hud.native, () => hud.choose(null)),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 5, 16, 3),
            child: Text(
              l.hudNative,
              style: TextStyle(fontSize: 11, color: AppColors.textMuted),
            ),
          ),
          if (models.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Text(l.hudNoModels),
            ),
          for (final model in models)
            row(
              model.live ? '${model.label} · ${l.hudLive}' : model.label,
              model == hud.nativeModel,
              () => hud.choose(model),
              live: model.live,
            ),
          if (chat != null) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 5, 16, 3),
              child: Text(
                l.hudDefault,
                style: TextStyle(fontSize: 11, color: AppColors.textMuted),
              ),
            ),
            for (final option in chat.options)
              row(
                option.label,
                !hud.native && hud.modelName == option.label,
                () => hud.chooseChat(option.id, option.label),
              ),
          ],
        ],
      ),
    );
  }

  Widget _approval(HudGate gate) {
    final l = context.l10n;
    return Column(
      children: [
        Expanded(
          child: SingleChildScrollView(
            key: ValueKey(gate.id),
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 2),
            child: SelectableText(
              gate.detail,
              style: TextStyle(color: AppColors.text, fontSize: 13),
            ),
          ),
        ),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            if (hud.bridge.approval == null)
              _button(Icons.stop_rounded, l.hudStop, hud.stop),
            TextButton(
              onPressed: () => hud.approve(gate.id, false),
              child: Text(l.hudDeny),
            ),
            Flexible(
              child: TextButton(
                onPressed: () => hud.approve(gate.id, true),
                child: Text(
                  hud.bridge.approval == null && hud.nativeModel?.live == true
                      ? l.hudLiveWarn
                      : l.hudAllow,
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }

  void _openResult() {
    if (hud.native) {
      hud.details();
    } else {
      hud.openChat();
    }
  }

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      onEnter: (_) => hud.hover(true),
      onExit: (_) => hud.hover(false),
      child: Material(
        color: AppColors.surface.withValues(
          alpha: AppPlatform.isMacOS ? 0.88 : 1,
        ),
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppPlatform.isMacOS ? 22 : 10),
          side: BorderSide(color: AppColors.border),
        ),
        child: Focus(
          onKeyEvent: _key,
          child: LayoutBuilder(
            builder: (context, panel) {
              // Scale from the actual native bounds so resize notifications
              // and mixed-DPI monitor changes never clip the input strip.
              final tall = panel.maxHeight > panel.maxWidth * 100 / 560;
              return FittedBox(
                fit: BoxFit.fill,
                child: SizedBox(
                  width: 560,
                  height: tall ? 162 : 76,
                  child: _content(tall),
                ),
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _content(bool tall) {
    final l = context.l10n;
    final follow = hud.hasTask;
    final newKey = AppPlatform.isMacOS ? '⌘N' : 'Ctrl+N';
    final label = _listening
        ? l.hudListening
        : _hint ??
              [
                if (hud.modelName case final name?) name else 'OpenSkydive',
                ?hud.project?.name,
                if (follow) '${l.hudNew} $newKey',
              ].join('   ·   ');
    if (tall) {
      if ((hud.bridge.approval ?? hud.planner.approval) case final gate?) {
        return _approval(gate);
      }
      if (hud.choosing) return _picker();
      if (hud.reading) {
        return _sheet(
          l.hudHistory,
          hud.details,
          SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
            child: SelectableText(
              hud.planner.history.join('\n\n'),
              style: TextStyle(fontSize: 13, color: AppColors.text),
            ),
          ),
        );
      }
    }
    final showResult = hud.expanded && tall;
    return Column(
      verticalDirection: hud.resultAbove
          ? VerticalDirection.up
          : VerticalDirection.down,
      children: [
        SizedBox(
          key: _strip,
          height: 76,
          child: Padding(
            padding: const EdgeInsets.only(right: 12),
            child: Row(
              children: [
                _dragRegion(
                  SizedBox(
                    width: 50,
                    height: double.infinity,
                    child: Center(
                      child: hud.busy
                          ? SizedBox.square(
                              dimension: 20,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: AppColors.accent,
                              ),
                            )
                          : Icon(
                              Icons.drag_indicator_rounded,
                              color: AppColors.textMuted,
                              size: 22,
                            ),
                    ),
                  ),
                ),
                if (_adjusting)
                  Expanded(
                    child: Row(
                      children: [
                        Text(
                          '${hud.transparency}%',
                          style: TextStyle(color: AppColors.text),
                        ),
                        Expanded(
                          child: Slider(
                            value: hud.transparency.toDouble(),
                            max: HudController.maxTransparency.toDouble(),
                            divisions: HudController.maxTransparency ~/ 5,
                            activeColor: AppColors.accent,
                            onChanged: (value) =>
                                hud.setTransparency(value.round()),
                          ),
                        ),
                      ],
                    ),
                  )
                else
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _dragRegion(
                          Padding(
                            padding: const EdgeInsets.only(bottom: 3),
                            child: Text(
                              label,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: _listening
                                    ? AppColors.accent
                                    : AppColors.textMuted,
                              ),
                            ),
                          ),
                        ),
                        TextField(
                          controller: _text,
                          focusNode: _focus,
                          readOnly: _listening,
                          autocorrect: false,
                          textInputAction: TextInputAction.send,
                          onSubmitted: (_) => _send(),
                          onChanged: (_) {
                            if (_hint != null) {
                              setState(() => _hint = null);
                            }
                          },
                          style: TextStyle(
                            fontSize: 16,
                            height: 1.3,
                            color: AppColors.textPrimary,
                          ),
                          decoration: InputDecoration.collapsed(
                            hintText: hud.busy
                                ? l.hudSteer
                                : follow
                                ? l.hudFollow
                                : l.hudStart,
                            hintStyle: TextStyle(color: AppColors.textMuted),
                          ),
                        ),
                      ],
                    ),
                  ),
                _button(
                  _adjusting ? Icons.check_rounded : Icons.opacity_rounded,
                  l.hudTransparency,
                  _listening ? null : _toggleTransparency,
                  filled: _adjusting,
                ),
                if (!_adjusting) ...[
                  if (!hud.busy && !hud.approval)
                    _button(
                      Icons.tune_rounded,
                      l.hudModels,
                      _listening ? null : () => hud.menu(true),
                    ),
                  if (follow && !hud.busy)
                    _button(
                      Icons.history_rounded,
                      hud.native ? l.hudHistory : l.hudSeeChat,
                      _openResult,
                    ),
                  if (follow && !hud.busy)
                    _button(
                      Icons.add_rounded,
                      '${l.hudNew} ($newKey)',
                      hud.busy || hud.approval ? null : _new,
                    ),
                  _button(
                    _listening ? Icons.mic_rounded : Icons.mic_none_rounded,
                    AppPlatform.isWindows ? l.hudWindowsVoice : l.hudMic,
                    _dictate,
                    filled: _listening,
                  ),
                  if (hud.busy)
                    _button(
                      Icons.stop_rounded,
                      l.hudStop,
                      hud.stop,
                      filled: true,
                    ),
                  ValueListenableBuilder(
                    valueListenable: _text,
                    builder: (context, value, _) {
                      final ready =
                          hud.canSend &&
                          !_listening &&
                          value.text.trim().isNotEmpty;
                      return _button(
                        Icons.arrow_upward_rounded,
                        l.hudSend,
                        ready ? _send : null,
                        filled: ready,
                      );
                    },
                  ),
                ],
                _button(
                  Icons.close_rounded,
                  '${l.commonClose} (Esc)',
                  hud.hide,
                ),
              ],
            ),
          ),
        ),
        if (showResult)
          Expanded(
            child: InkWell(
              onTap: follow ? _openResult : null,
              child: Container(
                decoration: BoxDecoration(
                  border: Border(
                    top: hud.resultAbove
                        ? BorderSide.none
                        : BorderSide(color: AppColors.border),
                    bottom: hud.resultAbove
                        ? BorderSide(color: AppColors.border)
                        : BorderSide.none,
                  ),
                ),
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 6,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        hud.status(l),
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          height: 1.45,
                          color: hud.approval
                              ? AppColors.accent
                              : AppColors.text,
                        ),
                      ),
                    ),
                    if (follow)
                      _button(
                        Icons.open_in_new_rounded,
                        hud.native ? l.hudHistory : l.hudSeeChat,
                        _openResult,
                      ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }
}
