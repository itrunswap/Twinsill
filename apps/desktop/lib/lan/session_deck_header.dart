import 'dart:async';

import 'package:flutter/material.dart';

import '../ui/theme/nd_theme.dart';

/// Keeps window chrome mounted while it slides over the fullscreen viewport.
class SessionDeckHeader extends StatefulWidget {
  const SessionDeckHeader({
    super.key,
    required this.fullscreen,
    required this.menuOpen,
    required this.child,
  });

  final bool fullscreen, menuOpen;
  final Widget child;

  @override
  State<SessionDeckHeader> createState() => _SessionDeckHeaderState();
}

class _SessionDeckHeaderState extends State<SessionDeckHeader>
    with SingleTickerProviderStateMixin {
  late final _motion = AnimationController(
    vsync: this,
    duration: NdMotion.selection,
    value: widget.fullscreen ? 0 : 1,
  );
  late bool _shown = !widget.fullscreen;
  bool _overEdge = false, _overBar = false;
  Timer? _reveal, _hide;

  @override
  void didUpdateWidget(SessionDeckHeader oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.fullscreen != widget.fullscreen) {
      _reveal?.cancel();
      _reveal = null;
      _hide?.cancel();
      _overEdge = _overBar = false;
      _shown = !widget.fullscreen;
      _motion.value = _shown ? 1 : 0;
    } else if (oldWidget.menuOpen && !widget.menuOpen) {
      _hideAfterExit();
    }
  }

  void _enterEdge() {
    _overEdge = true;
    _hide?.cancel();
    if (_shown || _reveal != null) return;
    _reveal = Timer(const Duration(milliseconds: 200), () {
      _reveal = null;
      if (!widget.fullscreen || !_overEdge) return;
      setState(() => _shown = true);
      _motion.forward();
    });
  }

  void _leaveEdge() {
    _overEdge = false;
    _reveal?.cancel();
    _reveal = null;
    _hideAfterExit();
  }

  bool get _canHide =>
      widget.fullscreen &&
      _shown &&
      !_overEdge &&
      !_overBar &&
      !widget.menuOpen;

  void _hideAfterExit() {
    _hide?.cancel();
    if (!_canHide) return;
    // The mouse can cross from the edge region into the sliding bar in one frame.
    _hide = Timer(NdMotion.press, () {
      if (!_canHide) return;
      setState(() => _shown = false);
      _motion.reverse();
    });
  }

  @override
  void dispose() {
    _reveal?.cancel();
    _hide?.cancel();
    _motion.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ClipRect(
    child: Stack(
      fit: StackFit.expand,
      children: [
        AnimatedBuilder(
          animation: _motion,
          child: MouseRegion(
            onEnter: (_) {
              _overBar = true;
              _hide?.cancel();
            },
            onExit: (_) {
              _overBar = false;
              _hideAfterExit();
            },
            child: widget.child,
          ),
          builder: (context, child) => Offstage(
            offstage: _motion.isDismissed,
            child: ExcludeFocus(
              excluding: !_shown,
              child: IgnorePointer(
                ignoring: !_shown,
                child: FractionalTranslation(
                  translation: Offset(
                    0,
                    NdMotion.slide.transform(_motion.value) - 1,
                  ),
                  child: child,
                ),
              ),
            ),
          ),
        ),
        if (widget.fullscreen)
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            height: 4,
            child: MouseRegion(
              key: const ValueKey('session-deck-fullscreen-edge'),
              opaque: false,
              hitTestBehavior: HitTestBehavior.translucent,
              onEnter: (_) => _enterEdge(),
              onExit: (_) => _leaveEdge(),
              child: const SizedBox.expand(),
            ),
          ),
      ],
    ),
  );
}
