import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'components/nd_button.dart';
import 'components/nd_popover.dart';
import 'theme/nd_theme.dart';

class AnchoredPopover extends StatefulWidget {
  const AnchoredPopover({
    super.key,
    required this.width,
    required this.anchor,
    required this.panel,
    this.padding = const EdgeInsets.all(NdSpace.lg),
    this.onOpen,
    this.onClose,
  });

  final double width;
  final EdgeInsets padding;
  final Widget Function(BuildContext, MenuController) anchor, panel;
  final VoidCallback? onOpen, onClose;

  @override
  State<AnchoredPopover> createState() => _AnchoredPopoverState();
}

class _AnchoredPopoverState extends State<AnchoredPopover>
    with SingleTickerProviderStateMixin {
  final _portal = OverlayPortalController();
  final _tapGroup = Object();
  final _scope = FocusScopeNode(debugLabel: 'AnchoredPopover');
  late final _menu = _PopoverController(this);
  late final AnimationController _animation;
  late final CurvedAnimation _progress;
  FocusNode? _previousFocus;
  Offset? _position;
  bool _open = false;

  @override
  void initState() {
    super.initState();
    _animation = AnimationController(vsync: this, duration: NdMotion.feedback)
      ..addStatusListener((status) {
        if (status == AnimationStatus.dismissed && !_open) _portal.hide();
      });
    _progress = CurvedAnimation(parent: _animation, curve: NdMotion.slide);
  }

  void _show(Offset? position) {
    if (!mounted || _open) return;
    _previousFocus = FocusManager.instance.primaryFocus;
    setState(() {
      _position = position;
      _open = true;
    });
    _portal.show();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _open) _scope.requestFocus();
    });
    _animation.forward();
    widget.onOpen?.call();
  }

  void _close() {
    if (!mounted || !_open) return;
    setState(() => _open = false);
    if (_scope.hasFocus) {
      _scope.unfocus(disposition: UnfocusDisposition.previouslyFocusedChild);
      final previous = _previousFocus;
      if (previous != null && previous.context != null) previous.requestFocus();
    }
    _previousFocus = null;
    if (_animation.isDismissed) {
      _portal.hide();
    } else {
      _animation.reverse();
    }
    widget.onClose?.call();
  }

  @override
  void dispose() {
    _progress.dispose();
    _animation.dispose();
    _scope.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => OverlayPortal.overlayChildLayoutBuilder(
    controller: _portal,
    overlayChildBuilder: _buildPanel,
    child: TapRegion(
      groupId: _tapGroup,
      consumeOutsideTaps: _open,
      onTapOutside: _open ? (_) => _close() : null,
      child: Builder(builder: (context) => widget.anchor(context, _menu)),
    ),
  );

  Widget _buildPanel(BuildContext context, OverlayChildLayoutInfo info) {
    final anchor = MatrixUtils.transformRect(
      info.childPaintTransform,
      Offset.zero & info.childSize,
    );
    final viewport = (Offset.zero & info.overlaySize).deflate(NdSpace.sm);
    if (viewport.isEmpty || !viewport.overlaps(anchor)) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _close());
      return const SizedBox.shrink();
    }
    return CustomSingleChildLayout(
      delegate: _PopoverPlacement(
        anchor: switch (_position) {
          final position? =>
            MatrixUtils.transformPoint(info.childPaintTransform, position) &
                Size.zero,
          null => anchor,
        },
        viewport: viewport,
        width: math.min(widget.width, viewport.width),
      ),
      child: IgnorePointer(
        ignoring: !_open,
        child: ExcludeFocus(
          excluding: !_open,
          child: NdPopoverRegion(
            groupId: _tapGroup,
            child: NdPopoverSurface(
              progress: _progress,
              child: FocusScope(
                node: _scope,
                onKeyEvent: (_, event) {
                  if (event is KeyDownEvent &&
                      event.logicalKey == LogicalKeyboardKey.escape) {
                    _close();
                    return KeyEventResult.handled;
                  }
                  return KeyEventResult.ignored;
                },
                child: SingleChildScrollView(
                  primary: false,
                  padding: widget.padding,
                  child: Builder(
                    builder: (context) => widget.panel(context, _menu),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// Retains the public builder contract while the overlay owns the popup.
class _PopoverController extends MenuController {
  _PopoverController(this._state);

  final _AnchoredPopoverState _state;

  @override
  bool get isOpen => _state.mounted && _state._open;

  @override
  void open({Offset? position}) => _state._show(position);

  @override
  void close() => _state._close();

  @override
  void closeChildren() {}
}

class _PopoverPlacement extends SingleChildLayoutDelegate {
  const _PopoverPlacement({
    required this.anchor,
    required this.viewport,
    required this.width,
  });

  final Rect anchor, viewport;
  final double width;

  double get _above => anchor.top - NdSpace.xs - viewport.top;
  double get _below => viewport.bottom - anchor.bottom - NdSpace.xs;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      BoxConstraints.tightFor(width: width).copyWith(
        maxHeight: math.max(
          0,
          math.min(viewport.height, math.max(_above, _below)),
        ),
      );

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final flip = _below < childSize.height && _above > _below;
    final top = flip
        ? anchor.top - NdSpace.xs - childSize.height
        : anchor.bottom + NdSpace.xs;
    return Offset(
      anchor.left
          .clamp(viewport.left, viewport.right - childSize.width)
          .toDouble(),
      top.clamp(viewport.top, viewport.bottom - childSize.height).toDouble(),
    );
  }

  @override
  bool shouldRelayout(_PopoverPlacement oldDelegate) =>
      anchor != oldDelegate.anchor ||
      viewport != oldDelegate.viewport ||
      width != oldDelegate.width;
}

class PopoverOption extends StatelessWidget {
  const PopoverOption(
    this.label, {
    super.key,
    required this.onPressed,
    this.selected = false,
  });

  final String label;
  final VoidCallback? onPressed;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    return NdButton(
      active: selected,
      size: NdButtonSize.lg,
      onPressed: onPressed,
      child: Text(label, textAlign: TextAlign.center, style: NdTextStyle.tnum),
    );
  }
}

class PopoverGrid extends StatelessWidget {
  const PopoverGrid({super.key, required this.columns, required this.children});
  final int columns;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    spacing: NdSpace.sm,
    children: [
      for (var first = 0; first < children.length; first += columns)
        Row(
          spacing: NdSpace.sm,
          children: [
            for (var index = first; index < first + columns; index++)
              Expanded(
                child: index < children.length
                    ? children[index]
                    : const SizedBox.shrink(),
              ),
          ],
        ),
    ],
  );
}
