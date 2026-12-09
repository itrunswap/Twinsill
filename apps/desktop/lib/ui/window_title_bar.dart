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
  const WindowTitleBar({super.key, required this.sidebarWidth});

  final double sidebarWidth;

  @override
  Widget build(BuildContext context) => SizedBox(
    height: 36,
    child: ColoredBox(
      color: context.nd.bgShell,
      child: Row(
        children: [
          Expanded(
            child: WindowDragRegion(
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
          const WindowCaptionButtons(height: 36),
        ],
      ),
    ),
  );
}

class WindowDragRegion extends StatelessWidget {
  const WindowDragRegion({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => GestureDetector(
    key: const ValueKey('window-drag-region'),
    behavior: HitTestBehavior.opaque,
    excludeFromSemantics: true,
    onPanStart: (_) => _send('startDrag'),
    onDoubleTap: () => _send('toggleMaximize'),
    child: child,
  );
}

/// Windows only. On macOS the system traffic lights remain interactive.
class WindowCaptionButtons extends StatefulWidget {
  const WindowCaptionButtons({super.key, required this.height});

  final double height;

  @override
  State<WindowCaptionButtons> createState() => _WindowCaptionButtonsState();
}

class _WindowCaptionButtonsState extends State<WindowCaptionButtons> {
  bool _maximized = false;
  bool _receivedWindowState = false;

  @override
  void initState() {
    super.initState();
    _windowChannel.setMethodCallHandler(_onWindowMessage);
    unawaited(_readInitialState());
  }

  Future<void> _readInitialState() async {
    final maximized = await _invoke('isMaximized');
    if (mounted &&
        !_receivedWindowState &&
        maximized != null &&
        maximized != _maximized) {
      setState(() => _maximized = maximized);
    }
  }

  Future<void> _onWindowMessage(MethodCall call) async {
    if (call.arguments case final bool maximized
        when mounted && call.method == 'maximizedChanged') {
      _receivedWindowState = true;
      if (_maximized != maximized) setState(() => _maximized = maximized);
    }
  }

  @override
  void dispose() {
    _windowChannel.setMethodCallHandler(null);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      _button(context, '最小化', NdGlyph.minimize, 'minimize'),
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
