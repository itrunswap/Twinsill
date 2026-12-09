import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../ui/components/nd_popover.dart';
import '../ui/theme/nd_theme.dart';
import 'session_diagnostics_card.dart';
import 'session_display_controller.dart';
import 'session_security_popover.dart';

final class SessionPopoverController {
  SessionPopoverController({required this.focusRemote});

  final VoidCallback focusRemote;
  final tapGroup = Object();
  final _diagnostics = OverlayPortalController(
    debugLabel: 'network diagnostics',
  );
  final _security = OverlayPortalController(debugLabel: 'session security');
  Rect? _diagnosticsAnchor, _securityAnchor;
  bool _pinned = false;
  PhysicalKeyboardKey? _dismissKey;

  static Rect? anchorOf(BuildContext context) {
    final box = context.findRenderObject();
    return box is RenderBox && box.hasSize
        ? MatrixUtils.transformRect(
            box.getTransformTo(null),
            Offset.zero & box.size,
          )
        : null;
  }

  void toggleDiagnostics({Rect? anchor}) {
    if (_diagnostics.isShowing) {
      _closeDiagnostics();
    } else {
      _security.hide();
      _diagnosticsAnchor = anchor;
      _diagnostics.show();
      focusRemote();
    }
  }

  void toggleSecurity({Rect? anchor}) {
    if (_security.isShowing) {
      _security.hide();
    } else {
      if (!_pinned) _closeDiagnostics();
      _securityAnchor = anchor;
      _security.show();
      focusRemote();
    }
  }

  void closeAll() {
    _closeDiagnostics();
    _security.hide();
    _dismissKey = null;
  }

  void sessionChanged() {
    _dismissTransient();
    _dismissKey = null;
  }

  bool handleEscape(KeyEvent event) {
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.escape) {
      _dismissKey = _dismissTransient() ? event.physicalKey : null;
      if (_dismissKey == null) return false;
      focusRemote();
      return true;
    }
    if (event.physicalKey != _dismissKey) return false;
    if (event is KeyUpEvent) _dismissKey = null;
    return true;
  }

  void _closeDiagnostics() {
    _diagnostics.hide();
    _pinned = false;
  }

  bool _dismissTransient() {
    final hideDiagnostics = _diagnostics.isShowing && !_pinned;
    final hideSecurity = _security.isShowing;
    if (hideDiagnostics) _closeDiagnostics();
    if (hideSecurity) _security.hide();
    return hideDiagnostics || hideSecurity;
  }
}

/// Hosts only the panels' hit regions. The viewport stays in the same tap group,
/// so interacting with the remote desktop neither dismisses nor hits an overlay.
class SessionPopovers extends StatelessWidget {
  const SessionPopovers({
    super.key,
    required this.controller,
    required this.session,
    required this.paused,
    required this.onToggleControl,
    required this.child,
    this.topInset = 0,
  });

  final SessionPopoverController controller;
  final SessionDisplayController? session;
  final bool paused;
  final VoidCallback onToggleControl;
  final double topInset;
  final Widget child;

  @override
  Widget build(BuildContext context) => OverlayPortal.overlayChildLayoutBuilder(
    controller: controller._diagnostics,
    overlayChildBuilder: (context, layout) => _panel(
      context,
      layout,
      width: SessionDiagnosticsCard.width,
      anchor: controller._diagnosticsAnchor,
      scrollContent: false,
      builder: (drag) => SessionDiagnosticsCard(
        key: const ValueKey('session-diagnostics-card'),
        session: session,
        onPinnedChanged: (pinned) => controller._pinned = pinned,
        onDrag: drag,
        onClose: controller._closeDiagnostics,
      ),
    ),
    child: OverlayPortal.overlayChildLayoutBuilder(
      controller: controller._security,
      overlayChildBuilder: (context, layout) => session == null
          ? const SizedBox.shrink()
          : _panel(
              context,
              layout,
              width: SessionSecurityPopover.width,
              anchor: controller._securityAnchor,
              builder: (_) => SessionSecurityPopover(
                key: const ValueKey('session-security-popover'),
                session: session!,
                paused: paused,
                onToggleControl: onToggleControl,
                onClose: controller._security.hide,
              ),
            ),
      child: TapRegion(
        groupId: controller.tapGroup,
        behavior: HitTestBehavior.translucent,
        child: child,
      ),
    ),
  );

  Widget _panel(
    BuildContext context,
    OverlayChildLayoutInfo layout, {
    required double width,
    required Rect? anchor,
    bool scrollContent = true,
    required Widget Function(ValueChanged<Offset> drag) builder,
  }) {
    final visible = MatrixUtils.transformRect(
      layout.childPaintTransform,
      Offset.zero & layout.childSize,
    ).intersect(Offset.zero & layout.overlaySize);
    final viewport = visible.deflate(NdSpace.md);
    final overlay = Overlay.maybeOf(context)?.context.findRenderObject();
    final target = anchor == null
        ? null
        : overlay is RenderBox && overlay.hasSize
        ? overlay.globalToLocal(anchor.bottomLeft)
        : anchor.bottomLeft;
    final anchorTop = target == null
        ? viewport.top + topInset
        : math.max(visible.top, target.dy) + NdSpace.xs;
    final bounds = Rect.fromLTRB(
      viewport.left,
      anchorTop < viewport.bottom ? anchorTop : viewport.top,
      viewport.right,
      viewport.bottom,
    );
    if (bounds.isEmpty) return const SizedBox.shrink();
    return _ViewportPanel(
      bounds: bounds,
      width: width,
      start: Offset((target?.dx ?? bounds.left) - bounds.left, 0),
      scrollContent: scrollContent,
      controller: controller,
      builder: builder,
    );
  }
}

class _ViewportPanel extends StatefulWidget {
  const _ViewportPanel({
    required this.bounds,
    required this.width,
    required this.start,
    required this.scrollContent,
    required this.controller,
    required this.builder,
  });

  final Rect bounds;
  final double width;
  final Offset start;
  final bool scrollContent;
  final SessionPopoverController controller;
  final Widget Function(ValueChanged<Offset> drag) builder;

  @override
  State<_ViewportPanel> createState() => _ViewportPanelState();
}

class _ViewportPanelState extends State<_ViewportPanel> {
  final _panel = GlobalKey();
  Offset? _offset;

  void _move(Offset delta) {
    final size = _panel.currentContext?.size;
    if (size == null) return;
    final bounds = widget.bounds.size;
    setState(
      () => _offset = _clamp(
        _clamp(_offset ?? widget.start, bounds, size) + delta,
        bounds,
        size,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    const p = NexDeskPalette.obsidian;
    const padding = EdgeInsets.all(NdSpace.md);
    final contents = widget.builder(_move);
    return CustomSingleChildLayout(
      delegate: _PanelPlacement(
        widget.bounds,
        widget.width,
        _offset ?? widget.start,
      ),
      child: TapRegion(
        key: _panel,
        groupId: widget.controller.tapGroup,
        behavior: HitTestBehavior.opaque,
        onTapOutside: (_) => widget.controller._dismissTransient(),
        child: Theme(
          data: theme.copyWith(
            brightness: Brightness.dark,
            extensions: [
              ...theme.extensions.values.where(
                (value) => value is! NexDeskPalette,
              ),
              p,
            ],
          ),
          child: NdPopoverSurface(
            progress: const AlwaysStoppedAnimation<double>(1),
            radius: NdRadius.lg,
            frosted: true,
            child: Material(
              type: MaterialType.transparency,
              textStyle: NdTextStyle.body.copyWith(color: p.text),
              child: widget.scrollContent
                  ? SingleChildScrollView(
                      primary: false,
                      padding: padding,
                      child: contents,
                    )
                  : Padding(padding: padding, child: contents),
            ),
          ),
        ),
      ),
    );
  }
}

class _PanelPlacement extends SingleChildLayoutDelegate {
  const _PanelPlacement(this.bounds, this.width, this.offset);

  final Rect bounds;
  final double width;
  final Offset offset;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) {
    final panelWidth = math.min(width, bounds.width);
    return BoxConstraints(
      minWidth: panelWidth,
      maxWidth: panelWidth,
      maxHeight: bounds.height,
    );
  }

  @override
  Offset getPositionForChild(Size size, Size childSize) =>
      bounds.topLeft + _clamp(offset, bounds.size, childSize);

  @override
  bool shouldRelayout(_PanelPlacement oldDelegate) =>
      bounds != oldDelegate.bounds ||
      width != oldDelegate.width ||
      offset != oldDelegate.offset;
}

Offset _clamp(Offset offset, Size bounds, Size childSize) => Offset(
  offset.dx.clamp(0, math.max(0, bounds.width - childSize.width)).toDouble(),
  offset.dy.clamp(0, math.max(0, bounds.height - childSize.height)).toDouble(),
);
