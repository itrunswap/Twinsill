import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../anchored_popover.dart';
import '../theme/nd_theme.dart';
import 'nd_button.dart';
import 'nd_file_icon.dart';
import 'nd_icons.dart';
import 'nd_tappable.dart';

class NdPathChoice {
  const NdPathChoice(this.label, this.kind, this.onPressed);

  final String label;
  final NdFileKind kind;
  final VoidCallback onPressed;
}

class NdPathBar extends StatefulWidget {
  const NdPathBar({
    super.key,
    required this.path,
    required this.rootLabel,
    required this.rootKind,
    this.onRoot,
    this.onSubmitted,
    this.volumes = const [],
    this.shortcuts = const [],
    this.onBrowse,
  });

  final String path, rootLabel;
  final NdFileKind rootKind;
  final VoidCallback? onRoot, onBrowse;
  final ValueChanged<String>? onSubmitted;
  final List<NdPathChoice> volumes, shortcuts;

  @override
  State<NdPathBar> createState() => _NdPathBarState();
}

class _NdPathBarState extends State<NdPathBar> {
  late final _text = TextEditingController(text: widget.path);
  final _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    _focus.addListener(_focusChanged);
  }

  @override
  void didUpdateWidget(NdPathBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.path != widget.path) _restore();
  }

  void _restore() {
    if (_text.text == widget.path) return;
    _text.value = TextEditingValue(
      text: widget.path,
      selection: TextSelection.collapsed(offset: widget.path.length),
    );
  }

  void _focusChanged() {
    if (_focus.hasFocus) {
      // A mouse click can move the caret after EditableText gains focus.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _focus.hasFocus && _text.text == widget.path) {
          _text.selection = TextSelection(
            baseOffset: 0,
            extentOffset: _text.text.length,
          );
        }
      });
    } else {
      _restore();
    }
    setState(() {});
  }

  void _submit(String value) {
    _focus.unfocus();
    _restore();
    widget.onSubmitted?.call(value);
  }

  @override
  void dispose() {
    _focus
      ..removeListener(_focusChanged)
      ..dispose();
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final enabled = widget.onSubmitted != null;
    final hasChoices =
        widget.volumes.isNotEmpty ||
        widget.shortcuts.isNotEmpty ||
        widget.onBrowse != null;
    return AnchoredPopover(
      width: 260,
      anchor: (context, menu) => AnimatedContainer(
        duration: NdMotion.feedback,
        curve: NdMotion.ease,
        height: NdButtonSize.md.height,
        padding: const EdgeInsets.symmetric(horizontal: NexDeskPalette.line),
        decoration: BoxDecoration(
          color: p.bgCard,
          border: Border.all(color: _focus.hasFocus ? p.borderFocus : p.border),
          borderRadius: BorderRadius.circular(NdRadius.md),
          boxShadow: [p.keyboardFocusShadow(_focus.hasFocus)],
        ),
        child: Row(
          children: [
            Tooltip(
              message: widget.rootLabel,
              excludeFromSemantics: true,
              child: NdTappable(
                key: const ValueKey('nd-path-root'),
                semanticLabel: widget.rootLabel,
                onPressed: widget.onRoot,
                builder: (context, states) => DecoratedBox(
                  decoration: BoxDecoration(
                    color: states.contains(WidgetState.hovered)
                        ? p.bgHover
                        : NexDeskPalette.clear,
                    borderRadius: BorderRadius.circular(NdRadius.sm),
                    boxShadow: [
                      p.keyboardFocusShadow(
                        states.contains(WidgetState.focused),
                      ),
                    ],
                  ),
                  child: SizedBox.square(
                    dimension: NdButtonSize.sm.height,
                    child: Center(child: NdFileIcon(widget.rootKind)),
                  ),
                ),
              ),
            ),
            _divider(p),
            Expanded(
              child: Focus(
                canRequestFocus: false,
                onKeyEvent: (_, event) {
                  if (event is! KeyDownEvent ||
                      event.logicalKey != LogicalKeyboardKey.escape) {
                    return KeyEventResult.ignored;
                  }
                  _focus.unfocus();
                  _restore();
                  return KeyEventResult.handled;
                },
                child: TextField(
                  key: const ValueKey('nd-path-input'),
                  groupId: this,
                  controller: _text,
                  focusNode: _focus,
                  enabled: enabled,
                  selectAllOnFocus: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  textInputAction: TextInputAction.go,
                  textAlignVertical: TextAlignVertical.center,
                  style: NdTextStyle.label.copyWith(color: p.text),
                  decoration: InputDecoration(
                    isCollapsed: true,
                    filled: false,
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: NdSpace.sm,
                      vertical: NdSpace.xs,
                    ),
                    hintText: widget.rootLabel,
                    hintStyle: NdTextStyle.label.copyWith(
                      color: p.textSecondary,
                    ),
                    border: InputBorder.none,
                    enabledBorder: InputBorder.none,
                    disabledBorder: InputBorder.none,
                    focusedBorder: InputBorder.none,
                  ),
                  onTapOutside: (_) => _focus.unfocus(),
                  onEditingComplete: () {},
                  onSubmitted: _submit,
                ),
              ),
            ),
            _divider(p),
            NdIconButton(
              key: const ValueKey('nd-path-menu'),
              glyph: NdGlyph.chevronDown,
              size: NdButtonSize.sm,
              tooltip: '选择位置',
              onPressed: !enabled || !hasChoices
                  ? null
                  : () => menu.isOpen ? menu.close() : menu.open(),
            ),
          ],
        ),
      ),
      panel: (context, menu) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final location in widget.volumes) _option(location, menu),
          if (widget.volumes.isNotEmpty && widget.shortcuts.isNotEmpty)
            Divider(height: NdSpace.md, color: p.border),
          for (final location in widget.shortcuts) _option(location, menu),
          if (widget.onBrowse case final browse?) ...[
            if (widget.volumes.isNotEmpty || widget.shortcuts.isNotEmpty)
              Divider(height: NdSpace.md, color: p.border),
            _option(NdPathChoice('自定义目录…', NdFileKind.folder, browse), menu),
          ],
        ],
      ),
    );
  }

  Widget _option(NdPathChoice location, MenuController menu) => NdButton(
    size: NdButtonSize.sm,
    variant: NdButtonVariant.ghost,
    expand: true,
    onPressed: () {
      menu.close();
      location.onPressed();
    },
    child: Row(
      spacing: NdSpace.sm,
      children: [
        NdFileIcon(location.kind),
        Expanded(
          child: Text(
            location.label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    ),
  );

  Widget _divider(NexDeskPalette p) => SizedBox(
    width: NexDeskPalette.line,
    height: NdSpace.lg,
    child: ColoredBox(color: p.border),
  );
}
