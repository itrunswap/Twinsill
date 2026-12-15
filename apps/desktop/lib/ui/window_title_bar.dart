import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'components/nd_icons.dart';
import 'components/nd_tappable.dart';
import 'theme/nd_theme.dart';

const _windowChannel = MethodChannel('dev.nexdesk/window');

Future<bool?> _invoke(String method) async {
  try {
    return await _windowChannel.invokeMethod<bool>(method);
  } on MissingPluginException {
    return null;
  } on PlatformException {
    return null;
  }
}

void _send(String method) => unawaited(_invoke(method));

class WindowTitleBar extends StatelessWidget {
  const WindowTitleBar({
    super.key,
    required this.sidebarWidth,
    this.allowMaximize = true,
  });

  final double sidebarWidth;
  final bool allowMaximize;

  @override
  Widget build(BuildContext context) => SizedBox(
    height: 36,
    child: ColoredBox(
      color: context.nd.bgShell,
      child: Row(
        children: [
          Expanded(
            child: WindowDragRegion(
              allowMaximize: allowMaximize,
              child: Align(
                alignment: AlignmentDirectional.centerStart,
                child: SizedBox(
                  width: sidebarWidth,
                  height: 36,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: context.nd.bgSidebar,
                      border: Border(
                        right: BorderSide(color: context.nd.border),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          WindowCaptionButtons(height: 36, allowMaximize: allowMaximize),
        ],
      ),
    ),
  );
}

class WindowDragRegion extends StatelessWidget {
  const WindowDragRegion({
    super.key,
    required this.child,
    this.allowMaximize = true,
  });

  final Widget child;
  final bool allowMaximize;

  @override
  Widget build(BuildContext context) => GestureDetector(
    key: const ValueKey('window-drag-region'),
    behavior: HitTestBehavior.opaque,
    excludeFromSemantics: true,
    // Without a competing tap recognizer the pan wins on pointer down,
    // starting a native move even on an ordinary click.
    onTap: allowMaximize ? null : () {},
    onPanStart: (_) => _send('startDrag'),
    onDoubleTap: allowMaximize ? () => _send('toggleMaximize') : null,
    child: child,
  );
}

/// Windows only. On macOS the system traffic lights remain interactive.
class WindowCaptionButtons extends StatefulWidget {
  const WindowCaptionButtons({
    super.key,
    required this.height,
    this.allowMaximize = true,
  });

  final double height;
  final bool allowMaximize;

  @override
  State<WindowCaptionButtons> createState() => _WindowCaptionButtonsState();
}

class _WindowCaptionButtonsState extends State<WindowCaptionButtons> {
  bool _maximized = false;
  int _revision = 0;

  @override
  void initState() {
    super.initState();
    if (widget.allowMaximize) _subscribe();
  }

  @override
  void didUpdateWidget(WindowCaptionButtons oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.allowMaximize == oldWidget.allowMaximize) return;
    if (widget.allowMaximize) {
      _subscribe();
    } else {
      _revision++;
      _maximized = false;
      _windowChannel.setMethodCallHandler(null);
    }
  }

  void _subscribe() {
    _windowChannel.setMethodCallHandler(_onWindowMessage);
    unawaited(_readInitialState());
  }

  Future<void> _readInitialState() async {
    final revision = _revision;
    final maximized = await _invoke('isMaximized');
    if (mounted &&
        revision == _revision &&
        maximized != null &&
        maximized != _maximized) {
      setState(() => _maximized = maximized);
    }
  }

  Future<void> _onWindowMessage(MethodCall call) async {
    if (call.arguments case final bool maximized
        when mounted &&
            widget.allowMaximize &&
            call.method == 'maximizedChanged') {
      _revision++;
      if (_maximized != maximized) setState(() => _maximized = maximized);
    }
  }

  @override
  void dispose() {
    if (widget.allowMaximize) _windowChannel.setMethodCallHandler(null);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      _button(context, '最小化', NdGlyph.minimize, 'minimize'),
      if (widget.allowMaximize)
        _button(
          context,
          _maximized ? '还原窗口' : '最大化',
          _maximized ? NdGlyph.restore : NdGlyph.maximize,
          'toggleMaximize',
        ),
      _button(context, '关闭窗口', NdGlyph.close, 'close'),
    ],
  );

  Widget _button(
    BuildContext context,
    String label,
    NdGlyph glyph,
    String method,
  ) {
    final p = context.nd;
    return Tooltip(
      message: label,
      excludeFromSemantics: true,
      child: SizedBox(
        width: 44,
        height: widget.height,
        child: NdTappable(
          semanticLabel: label,
          onPressed: () => _send(method),
          builder: (context, states) {
            final hovered = states.contains(WidgetState.hovered);
            final close = method == 'close';
            final hover = close ? p.danger : p.bgHover;
            return AnimatedContainer(
              duration: NdMotion.feedback,
              curve: NdMotion.ease,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: hovered ? hover : hover.withValues(alpha: 0),
                border: Border.all(
                  color: states.contains(WidgetState.focused)
                      ? p.borderFocus
                      : NexDeskPalette.clear,
                ),
              ),
              child: NdIcon(
                glyph,
                size: 18,
                color: hovered && close ? p.accentFg : p.textSecondary,
              ),
            );
          },
        ),
      ),
    );
  }
}
