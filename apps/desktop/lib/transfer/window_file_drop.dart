import 'dart:async';

import 'package:flutter/rendering.dart' show RenderAbstractViewport;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../preview/native_preview.dart';

/// The runner has one drop channel per window. Route its logical coordinates
/// to the active region, with modal pickers taking precedence over the page.
class WindowFileDrop extends StatefulWidget {
  const WindowFileDrop({
    super.key,
    required this.onDrop,
    required this.builder,
    this.enabled = true,
    this.priority = 0,
    this.acceptLegacyDrop = true,
    this.exclusive = false,
  });

  final ValueChanged<List<String>> onDrop;
  final Widget Function(BuildContext context, bool hovering) builder;
  final bool enabled, acceptLegacyDrop, exclusive;
  final int priority;

  @override
  State<WindowFileDrop> createState() => _WindowFileDropState();
}

class _WindowFileDropState extends State<WindowFileDrop> {
  static final _regions = <_WindowFileDropState>{};
  static _WindowFileDropState? _hovered;
  static bool _watching = false;
  static bool _syncPending = false;
  bool _highlighted = false;

  @override
  void initState() {
    super.initState();
    _regions.add(this);
    _sync();
  }

  @override
  void didUpdateWidget(WindowFileDrop oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.enabled && _hovered == this) {
      _hovered = null;
      _highlighted = false;
    }
    if (oldWidget.enabled != widget.enabled) _sync();
  }

  @override
  void dispose() {
    _regions.remove(this);
    if (_hovered == this) _hovered = null;
    _sync();
    super.dispose();
  }

  static void _sync() {
    if (_syncPending) return;
    _syncPending = true;
    scheduleMicrotask(() {
      _syncPending = false;
      final enabled = _regions.any((region) => region.widget.enabled);
      if (_watching == enabled) return;
      _watching = enabled;
      unawaited(
        NativePreview.watchDroppedFiles(
              enabled ? _drop : null,
              onDrag: enabled ? _drag : null,
            )
            .onError<PlatformException>((_, _) {})
            .onError<MissingPluginException>((_, _) {}),
      );
    });
  }

  static _WindowFileDropState? _target(Offset? position) {
    _WindowFileDropState? winner;
    final exclusive = _regions.any(
      (region) => region.widget.enabled && region.widget.exclusive,
    );
    for (final region in _regions) {
      if (!region.widget.enabled ||
          exclusive && !region.widget.exclusive ||
          (winner != null && region.widget.priority < winner.widget.priority)) {
        continue;
      }
      if (position == null) {
        if (region.widget.acceptLegacyDrop) winner = region;
      } else if (region.context.findRenderObject() case final RenderBox box
          when _contains(box, position)) {
        winner = region;
      }
    }
    return winner;
  }

  static bool _contains(RenderBox box, Offset position) {
    bool inside(RenderBox item) =>
        item.attached &&
        item.hasSize &&
        (Offset.zero & item.size).contains(item.globalToLocal(position));
    if (!inside(box)) return false;
    if (RenderAbstractViewport.maybeOf(box) case final RenderBox viewport) {
      return inside(viewport);
    }
    return true;
  }

  static void _drag(Offset? position) {
    final previous = _hovered;
    final next = position == null ? null : _target(position);
    if (previous == next) return;
    _hovered = next;
    previous?._highlight(false);
    next?._highlight(true);
  }

  static void _drop(List<String> paths, Offset? position) {
    final target = _target(position);
    _drag(null);
    if (paths.isNotEmpty) target?.widget.onDrop(paths);
  }

  void _highlight(bool value) {
    if (mounted) setState(() => _highlighted = value);
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _highlighted);
}
