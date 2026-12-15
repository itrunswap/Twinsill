import 'dart:async';

import 'package:flutter/material.dart';

import '../theme/nd_theme.dart';
import 'nd_badge.dart';
import 'nd_button.dart';
import 'nd_icons.dart';

class NdToastOverlay extends StatefulWidget {
  const NdToastOverlay({super.key, required this.child});

  final Widget child;

  static void show(
    BuildContext context,
    String message, {
    NdBadgeTone tone = NdBadgeTone.neutral,
    double bottomInset = 0,
  }) => notifier(context, tone: tone, bottomInset: bottomInset)(message);

  static ValueChanged<String> notifier(
    BuildContext context, {
    NdBadgeTone tone = NdBadgeTone.neutral,
    double bottomInset = 0,
  }) {
    final overlay = context.findAncestorStateOfType<_NdToastOverlayState>();
    if (overlay != null) {
      return (message) => overlay._push(message, tone, bottomInset);
    }
    final messenger = ScaffoldMessenger.maybeOf(context);
    return (message) {
      if (messenger != null && messenger.mounted) {
        messenger.showSnackBar(SnackBar(content: Text(message)));
      }
    };
  }

  @override
  State<NdToastOverlay> createState() => _NdToastOverlayState();
}

class _NdToastOverlayState extends State<NdToastOverlay> {
  final _messages = <_ToastMessage>[];

  void _push(String text, NdBadgeTone tone, double bottomInset) {
    if (!mounted) return;
    setState(() {
      if (_messages.length == 3) _messages.removeAt(0);
      _messages.add(_ToastMessage(text, tone, bottomInset));
    });
  }

  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.expand,
    children: [
      widget.child,
      if (_messages.isNotEmpty)
        PositionedDirectional(
          end: NdSpace.lg,
          bottom:
              NdSpace.xxl +
              _messages.fold<double>(
                0,
                (inset, message) =>
                    message.bottomInset > inset ? message.bottomInset : inset,
              ),
          child: SafeArea(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: (MediaQuery.sizeOf(context).width - 2 * NdSpace.lg)
                    .clamp(0, 340),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.end,
                spacing: NdSpace.sm,
                children: [
                  for (final message in _messages)
                    _Toast(
                      key: ObjectKey(message),
                      message: message,
                      onDismissed: () =>
                          setState(() => _messages.remove(message)),
                    ),
                ],
              ),
            ),
          ),
        ),
    ],
  );
}

class _ToastMessage {
  _ToastMessage(this.text, this.tone, this.bottomInset);

  final String text;
  final NdBadgeTone tone;
  final double bottomInset;
}

class _Toast extends StatefulWidget {
  const _Toast({super.key, required this.message, required this.onDismissed});

  final _ToastMessage message;
  final VoidCallback onDismissed;

  @override
  State<_Toast> createState() => _ToastState();
}

class _ToastState extends State<_Toast> with SingleTickerProviderStateMixin {
  final _elapsed = Stopwatch();
  late final AnimationController _animation;
  late final CurvedAnimation _progress;
  Duration _remaining = NdMotion.toast;
  Timer? _timer;
  bool _closing = false;

  @override
  void initState() {
    super.initState();
    _animation = AnimationController(vsync: this, duration: NdMotion.feedback)
      ..addStatusListener((status) {
        if (status == AnimationStatus.dismissed && _closing) {
          widget.onDismissed();
        }
      });
    _progress = CurvedAnimation(parent: _animation, curve: NdMotion.slide);
    _animation.forward();
    _resume();
  }

  void _pause() {
    if (_timer == null) return;
    _timer!.cancel();
    _timer = null;
    _elapsed.stop();
    _remaining -= _elapsed.elapsed;
  }

  void _resume() {
    if (_closing || _timer != null) return;
    _elapsed
      ..reset()
      ..start();
    _timer = Timer(_remaining, _dismiss);
  }

  void _dismiss() {
    if (_closing) return;
    _pause();
    setState(() => _closing = true);
    if (_animation.isDismissed) {
      widget.onDismissed();
    } else {
      _animation.reverse();
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _elapsed.stop();
    _progress.dispose();
    _animation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final (glyph, color) = switch (widget.message.tone) {
      NdBadgeTone.green => (NdGlyph.success, p.greenText),
      NdBadgeTone.amber => (NdGlyph.alert, p.amberText),
      NdBadgeTone.danger => (NdGlyph.alert, p.dangerText),
      _ => (NdGlyph.info, p.accentText),
    };
    return IgnorePointer(
      ignoring: _closing,
      child: FadeTransition(
        opacity: _progress,
        child: SlideTransition(
          position: _progress.drive(
            Tween(begin: const Offset(0, .20), end: Offset.zero),
          ),
          child: MouseRegion(
            onEnter: (_) => _pause(),
            onExit: (_) => _resume(),
            child: Semantics(
              liveRegion: true,
              child: Material(
                type: MaterialType.transparency,
                child: Container(
                  padding: const EdgeInsets.fromLTRB(
                    NdSpace.md,
                    NdSpace.xs,
                    NdSpace.xs,
                    NdSpace.xs,
                  ),
                  decoration: BoxDecoration(
                    color: p.bgElevated,
                    border: Border.all(color: p.borderStrong),
                    borderRadius: BorderRadius.circular(NdRadius.lg),
                    boxShadow: p.elevation,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: NdSpace.sm,
                    children: [
                      NdIcon(glyph, color: color, size: 16),
                      Flexible(
                        child: Text(
                          widget.message.text,
                          style: NdTextStyle.body.copyWith(color: p.text),
                        ),
                      ),
                      NdIconButton(
                        glyph: NdGlyph.close,
                        tooltip: '关闭提示',
                        size: NdButtonSize.sm,
                        onPressed: _closing ? null : _dismiss,
                      ),
                    ],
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
