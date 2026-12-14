import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../connection/directory_origin.dart';
import '../ui/brand.dart';
import '../ui/components/nd_icons.dart';

class MobileHome extends StatefulWidget {
  const MobileHome({super.key});

  @override
  State<MobileHome> createState() => _MobileHomeState();
}

class _MobileHomeState extends State<MobileHome> {
  static const _profile = MethodChannel('dev.nexdesk/mobile_profile');
  String? _origin, _issue;
  bool _loading = true;
  bool _fullscreen = false;
  int _reload = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final saved = await _profile.invokeMethod<String>('getDirectory');
      if (mounted) {
        setState(() {
          _origin = _httpsOrigin(saved ?? defaultDirectoryOrigin);
          _loading = false;
        });
      }
    } on PlatformException {
      if (mounted) {
        setState(() {
          _issue = '无法读取连接服务设置。';
          _loading = false;
        });
      }
    }
  }

  static String? _httpsOrigin(String value) {
    final origin = directoryOriginFromFields(value, '');
    return origin != null && Uri.parse(origin).scheme == 'https'
        ? origin
        : null;
  }

  Future<void> _configure() async {
    final origin = await showDialog<String>(
      context: context,
      builder: (_) => _ServiceDialog(origin: _origin, parse: _httpsOrigin),
    );
    if (!mounted) return;
    if (origin == null || origin == _origin) {
      _dismissIssue();
      return;
    }
    try {
      await _profile.invokeMethod<void>('saveDirectory', origin);
      if (mounted) {
        setState(() {
          _origin = origin;
          _issue = null;
        });
      }
    } on PlatformException {
      if (mounted) setState(() => _issue = '无法保存连接服务设置。');
    }
  }

  void _dismissIssue() {
    if (_issue != null) setState(() => _issue = null);
  }

  void _toggleFullscreen() => setState(() => _fullscreen = !_fullscreen);

  @override
  Widget build(BuildContext context) {
    final origin = _origin;
    return PopScope(
      canPop: !_fullscreen,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _fullscreen) _toggleFullscreen();
      },
      child: Scaffold(
        appBar: _fullscreen ? null : _appBar(context, origin != null),
        body: SafeArea(
          child: Stack(
            fit: StackFit.expand,
            children: [
              Column(
                children: [
                  if (_issue case final issue?)
                    MaterialBanner(
                      content: Text(issue),
                      actions: [
                        TextButton(
                          onPressed: _configure,
                          child: const Text('设置'),
                        ),
                        TextButton(
                          onPressed: _dismissIssue,
                          child: const Text('关闭'),
                        ),
                      ],
                    ),
                  Expanded(
                    child: _loading
                        ? const Center(child: CircularProgressIndicator())
                        : origin == null
                        ? Center(
                            child: FilledButton.icon(
                              onPressed: _configure,
                              icon: const NdIcon(NdGlyph.lan),
                              label: const Text('配置连接服务'),
                            ),
                          )
                        : _MobileRemoteView(
                            key: ValueKey((origin, _reload)),
                            origin: origin,
                          ),
                  ),
                ],
              ),
              if (_fullscreen)
                PositionedDirectional(
                  top: 8,
                  start: 8,
                  child: IconButton.filledTonal(
                    onPressed: _toggleFullscreen,
                    tooltip: '退出全屏',
                    icon: const NdIcon(NdGlyph.fullscreenExit),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  AppBar _appBar(BuildContext context, bool hasWebView) => AppBar(
    title: Row(
      children: [
        const TwinsillMark(size: 30),
        const SizedBox(width: 9),
        Flexible(
          child: Text(
            twinsillDisplayName,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.titleLarge,
          ),
        ),
      ],
    ),
    shape: Border(
      bottom: BorderSide(color: Theme.of(context).colorScheme.outlineVariant),
    ),
    actions: [
      if (hasWebView) ...[
        IconButton(
          onPressed: _toggleFullscreen,
          tooltip: '全屏显示',
          icon: const NdIcon(NdGlyph.fullscreen),
        ),
        IconButton(
          onPressed: () => setState(() => _reload++),
          tooltip: '重新加载连接页面',
          icon: const NdIcon(NdGlyph.refresh),
        ),
      ],
      IconButton(
        onPressed: _loading ? null : _configure,
        tooltip: '连接服务设置',
        icon: const NdIcon(NdGlyph.settings),
      ),
    ],
  );
}

class _ServiceDialog extends StatefulWidget {
  const _ServiceDialog({required this.origin, required this.parse});

  final String? origin;
  final String? Function(String) parse;

  @override
  State<_ServiceDialog> createState() => _ServiceDialogState();
}

class _ServiceDialogState extends State<_ServiceDialog> {
  late final _address = TextEditingController(text: widget.origin);
  String? _issue;

  void _save() {
    final origin = widget.parse(_address.text);
    if (origin != null) {
      Navigator.pop(context, origin);
    } else {
      setState(() => _issue = '请输入目录服务的 HTTPS 根地址。');
    }
  }

  @override
  void dispose() {
    _address.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('连接服务'),
    content: TextField(
      controller: _address,
      keyboardType: TextInputType.url,
      autocorrect: false,
      enableSuggestions: false,
      onSubmitted: (_) => _save(),
      decoration: InputDecoration(
        labelText: '服务器地址和端口',
        hintText: 'https://desk.example.test',
        errorText: _issue,
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(onPressed: _save, child: const Text('连接此服务')),
    ],
  );
}

class _MobileRemoteView extends StatefulWidget {
  const _MobileRemoteView({super.key, required this.origin});

  final String origin;

  @override
  State<_MobileRemoteView> createState() => _MobileRemoteViewState();
}

class _MobileRemoteViewState extends State<_MobileRemoteView>
    with WidgetsBindingObserver {
  static const _viewType = 'dev.nexdesk/mobile_web';
  MethodChannel? _events;
  double? _progress = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  void _ready(int viewId) {
    if (!mounted) return;
    _events?.setMethodCallHandler(null);
    final channel = MethodChannel('$_viewType/$viewId');
    _events = channel;
    channel.setMethodCallHandler((call) async {
      if (!mounted || _events != channel || call.method != 'loadProgress') {
        return;
      }
      final value = call.arguments;
      if (value != null && value is! int) return;
      final progress = value is int ? value.clamp(0, 100) / 100 : null;
      if (_progress != progress) setState(() => _progress = progress);
    });
    unawaited(
      channel.invokeMethod<void>('observeLoad').catchError((Object _) {
        if (mounted && _events == channel) setState(() => _progress = null);
      }),
    );
    didChangeAppLifecycleState(
      WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed,
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    unawaited(
      _events
              ?.invokeMethod<void>(
                'foreground',
                state == AppLifecycleState.resumed,
              )
              .catchError((Object _) {}) ??
          Future<void>.value(),
    );
  }

  @override
  void dispose() {
    didChangeAppLifecycleState(AppLifecycleState.detached);
    _events?.setMethodCallHandler(null);
    _events = null;
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final settings = {'origin': widget.origin};
    final gestures = {
      Factory<OneSequenceGestureRecognizer>(EagerGestureRecognizer.new),
    };
    return Stack(
      fit: StackFit.expand,
      children: [
        if (Platform.isAndroid)
          AndroidView(
            viewType: _viewType,
            creationParams: settings,
            creationParamsCodec: const StandardMessageCodec(),
            gestureRecognizers: gestures,
            onPlatformViewCreated: _ready,
          )
        else
          UiKitView(
            viewType: _viewType,
            creationParams: settings,
            creationParamsCodec: const StandardMessageCodec(),
            gestureRecognizers: gestures,
            onPlatformViewCreated: _ready,
          ),
        if (_progress case final progress?)
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: IgnorePointer(
              child: LinearProgressIndicator(
                value: progress > 0 ? progress : null,
                minHeight: 2,
                semanticsLabel: '加载连接页面',
              ),
            ),
          ),
      ],
    );
  }
}
