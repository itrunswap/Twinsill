import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../ui/theme/nd_theme.dart';
import 'host_transfer_notice.dart';
import 'host_transfer_notice_view.dart';

const _channel = MethodChannel('dev.nexdesk/host_notice_window');

class HostTransferNoticeHost extends StatefulWidget {
  const HostTransferNoticeHost({
    super.key,
    required this.controller,
    required this.themeMode,
    required this.child,
  });

  final HostTransferNoticeController controller;
  final ValueListenable<ThemeMode> themeMode;
  final Widget child;

  @override
  State<HostTransferNoticeHost> createState() => _HostTransferNoticeHostState();
}

class _HostTransferNoticeHostState extends State<HostTransferNoticeHost> {
  late bool _native = switch (defaultTargetPlatform) {
    TargetPlatform.windows || TargetPlatform.macOS => true,
    _ => false,
  };
  bool _visible = false;
  int _revision = 0;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_changed);
    widget.themeMode.addListener(_changed);
    if (_native) {
      _channel.setMethodCallHandler(_action);
      _changed();
    }
  }

  @override
  void didUpdateWidget(HostTransferNoticeHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    final controllerChanged = oldWidget.controller != widget.controller;
    final themeChanged = oldWidget.themeMode != widget.themeMode;
    if (controllerChanged) {
      oldWidget.controller.removeListener(_changed);
      widget.controller.addListener(_changed);
    }
    if (themeChanged) {
      oldWidget.themeMode.removeListener(_changed);
      widget.themeMode.addListener(_changed);
    }
    if (controllerChanged || themeChanged) _changed();
  }

  Future<void> _action(MethodCall call) async {
    final arguments = call.arguments;
    if (!mounted || !_native || call.method != 'action' || arguments is! Map) {
      return;
    }
    final action = HostTransferNoticeAction.values
        .where((item) => item.name == arguments['action'])
        .firstOrNull;
    final id = arguments['id'];
    if (action != null && id is String) {
      await widget.controller.act(action, id);
    }
  }

  void _changed() {
    if (!_native) return;
    final notices = widget.controller.notices;
    if (notices.isEmpty && !_visible) return;
    _visible = !notices.isEmpty;
    unawaited(_present(notices, ++_revision));
  }

  Future<bool> _send(HostTransferNotices notices, int revision) async {
    try {
      return await _channel.invokeMethod<bool>('present', {
            'revision': revision,
            'theme': widget.themeMode.value.name,
            'notices': notices.isEmpty ? null : notices.toJson(),
          }) ==
          true;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<void> _present(HostTransferNotices notices, int revision) async {
    final presented = await _send(notices, revision);
    if (mounted && revision == _revision && !presented) {
      _channel.setMethodCallHandler(null);
      setState(() => _native = false);
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_changed);
    widget.themeMode.removeListener(_changed);
    if (_native) {
      _channel.setMethodCallHandler(null);
      if (_visible) unawaited(_send(const HostTransferNotices(), ++_revision));
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_native) return widget.child;
    return ListenableBuilder(
      listenable: widget.controller,
      child: widget.child,
      builder: (context, content) {
        final notices = widget.controller.notices;
        if (notices.isEmpty) return content!;
        return LayoutBuilder(
          builder: (context, bounds) => Stack(
            fit: StackFit.expand,
            children: [
              content!,
              Positioned(
                bottom: NdSpace.lg,
                right: NdSpace.lg,
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: (bounds.maxWidth - NdSpace.lg * 2).clamp(
                      0,
                      HostTransferNoticeView.width,
                    ),
                    maxHeight: (bounds.maxHeight - NdSpace.lg * 2).clamp(
                      0,
                      double.infinity,
                    ),
                  ),
                  child: SingleChildScrollView(
                    primary: false,
                    child: HostTransferNoticeView(
                      notices: notices,
                      onAction: widget.controller.act,
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// Entry point used by the popup engine. This engine owns neither the agent
/// nor a remote session.
class HostTransferNoticeWindow extends StatefulWidget {
  const HostTransferNoticeWindow({super.key, this.bundledFontFamily});

  static const argument = '--nexdesk-host-transfer-notice';
  final String? bundledFontFamily;

  @override
  State<HostTransferNoticeWindow> createState() =>
      _HostTransferNoticeWindowState();
}

class _HostTransferNoticeWindowState extends State<HostTransferNoticeWindow> {
  late final _light = buildNexDeskTheme(
    Brightness.light,
    bundledFontFamily: widget.bundledFontFamily,
  );
  late final _dark = buildNexDeskTheme(
    Brightness.dark,
    bundledFontFamily: widget.bundledFontFamily,
  );
  final _content = GlobalKey();
  ThemeMode _theme = ThemeMode.system;
  HostTransferNotices _notices = const HostTransferNotices();
  int _revision = 0;

  @override
  void initState() {
    super.initState();
    _channel.setMethodCallHandler(_receive);
    unawaited(_channel.invokeMethod<void>('ready'));
  }

  Future<void> _receive(MethodCall call) async {
    final data = call.arguments;
    if (!mounted || call.method != 'snapshot' || data is! Map) return;
    final revision = data['revision'];
    if (revision is! int || revision < _revision) return;
    setState(() {
      _revision = revision;
      _theme =
          ThemeMode.values
              .where((mode) => mode.name == data['theme'])
              .firstOrNull ??
          ThemeMode.system;
      _notices = HostTransferNotices.fromJson(data['notices']);
    });
    if (_notices.isEmpty) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || revision != _revision) return;
      final render = _content.currentContext?.findRenderObject();
      if (render is RenderBox && render.hasSize) {
        unawaited(
          _channel.invokeMethod<void>('size', {
            'revision': revision,
            'height': render.size.height.ceil(),
          }),
        );
      }
    });
    // The runner keeps the panel hidden until it has a measured height.
    WidgetsBinding.instance.scheduleForcedFrame();
  }

  @override
  void dispose() {
    _channel.setMethodCallHandler(null);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: _light,
    darkTheme: _dark,
    themeMode: _theme,
    themeAnimationDuration: Duration.zero,
    home: Builder(
      builder: (context) => Material(
        color: context.nd.bgSubtle,
        child: OverflowBox(
          alignment: Alignment.topCenter,
          minHeight: 0,
          maxHeight: double.infinity,
          child: HostTransferNoticeView(
            key: _content,
            notices: _notices,
            onAction: (action, id) => unawaited(
              _channel.invokeMethod<void>('action', {
                'action': action.name,
                'id': id,
              }),
            ),
          ),
        ),
      ),
    ),
  );
}
