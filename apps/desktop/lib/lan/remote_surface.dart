import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../settings/workspace_preferences.dart';
import '../ui/components/nd_glass_chip.dart';
import '../ui/theme/nd_palette.dart';
import 'native_desktop.dart';
import 'remote_ime.dart';
import 'remote_local_ime.dart';
import 'remote_modifiers.dart';

enum SurfaceScale {
  fit('自动适应窗口'),
  original('1:1 原始像素'),
  enlarge('放大到 200%');

  const SurfaceScale(this.label);
  final String label;
}

typedef SurfaceGeometry = ({
  Size frame,
  Size viewport,
  Size drawn,
  double scale,
  double dpr,
  FilterQuality filter,
});

/// Sampled by diagnostics without rebuilding a texture on every video frame.
class SurfaceMeasurements {
  Object? _owner;
  SurfaceGeometry? latest;

  void record(Object owner, SurfaceGeometry geometry) {
    _owner = owner;
    latest = geometry;
  }

  void detach(Object owner) {
    if (identical(_owner, owner)) {
      latest = null;
      _owner = null;
    }
  }
}

({Size size, double physicalScale, FilterQuality filter}) remoteFrameLayout(
  Size viewport,
  Size frame,
  SurfaceScale scale,
  double pixelRatio, {
  int? zoomPercent,
}) {
  final fit = math.min(
    viewport.width * pixelRatio / frame.width,
    viewport.height * pixelRatio / frame.height,
  );
  final whole = fit.floor();
  // At most 1% margin per side avoids filtering small type for a few spare pixels.
  final factor = zoomPercent == null
      ? switch (scale) {
          SurfaceScale.fit when whole >= 1 && fit <= whole * 1.02 =>
            whole.toDouble(),
          SurfaceScale.fit => fit,
          SurfaceScale.original => 1.0,
          SurfaceScale.enlarge => 2.0,
        }
      : zoomPercent.clamp(100, 400) / 100;
  final filter = factor >= 1 && factor == factor.roundToDouble()
      ? FilterQuality.none
      : factor > 0.5
      ? FilterQuality.high
      : FilterQuality.medium;
  return (
    size: frame * (factor / pixelRatio),
    physicalScale: factor,
    filter: filter,
  );
}

typedef DesktopActionSender = bool Function(
  int viewer,
  DesktopAction action, {
  int generation,
  int x,
  int y,
  int code,
  bool down,
});

// Wire 11 also means that capture embeds the cursor. Only wire 12 allows
// local movement to override a temporary hide without painting two cursors.
const _temporarilyHidden = 12;

MouseCursor remoteCursor(int kind) {
  if (kind == _temporarilyHidden) return SystemMouseCursors.none;
  const shapes = [
    SystemMouseCursors.basic,
    SystemMouseCursors.text,
    SystemMouseCursors.click,
    SystemMouseCursors.wait,
    SystemMouseCursors.precise,
    SystemMouseCursors.resizeUpDown,
    SystemMouseCursors.resizeLeftRight,
    SystemMouseCursors.resizeUpLeftDownRight,
    SystemMouseCursors.resizeUpRightDownLeft,
    SystemMouseCursors.move,
    SystemMouseCursors.forbidden,
    SystemMouseCursors.none,
  ];
  return kind >= 0 && kind < shapes.length
      ? shapes[kind]
      : SystemMouseCursors.basic;
}

class RemoteSurface extends StatefulWidget {
  const RemoteSurface({
    super.key,
    required this.send,
    this.cursorChanges,
    required this.viewer,
    required this.texture,
    required this.focus,
    required this.frameWidth,
    required this.frameHeight,
    required this.generation,
    required this.canInput,
    this.suppressLocalIme = true,
    this.imeMode = RemoteImeMode.remote,
    this.onCommitText,
    this.scale = SurfaceScale.fit,
    this.zoomPercent,
    this.measurements,
    this.liftShadows = false,
    this.wheelSpeed = 100,
    this.invertWheel = false,
    this.swapButtons = false,
    this.forwardShortcuts = true,
    this.scaleCursor = true,
    this.remoteOs,
    this.modifierMapping,
    this.mapAtDestination = false,
    this.switchMacInputSource,
    this.ignoredShortcuts = const [],
    this.beforePaste,
    this.afterCopy,
    this.onShortcut,
    this.onSelectPreview,
    this.onOpenPreview,
  });

  final DesktopActionSender send;
  final Stream<int> Function(int viewer)? cursorChanges;
  final int viewer, texture, frameWidth, frameHeight, generation;
  final FocusNode focus;
  final bool canInput;
  final bool suppressLocalIme;
  final RemoteImeMode imeMode;
  final Future<void> Function(String text, bool Function() active)?
  onCommitText;
  final SurfaceScale scale;
  final int? zoomPercent;
  final SurfaceMeasurements? measurements;
  final bool liftShadows;
  final int wheelSpeed;
  final bool invertWheel, swapButtons, forwardShortcuts;
  final bool scaleCursor;
  final String? remoteOs;
  final RemoteKeyMapping? modifierMapping;
  // A wall sends physical keys to its controller, which maps each target.
  final bool mapAtDestination;

  /// Wall surfaces supply a single-target, unmapped sender outside group control.
  final bool Function(int viewer, int generation)? switchMacInputSource;
  final List<SessionHotkey> ignoredShortcuts;
  final Future<bool> Function()? beforePaste;
  final VoidCallback? afterCopy;
  final bool Function(KeyEvent)? onShortcut;
  final VoidCallback? onSelectPreview, onOpenPreview;

  @override
  State<RemoteSurface> createState() => _RemoteSurfaceState();
}

class _RemoteSurfaceState extends State<RemoteSurface>
    with WidgetsBindingObserver {
  final _motion = Stopwatch()..start();
  int _buttons = 0;
  int _lastMove = -100;
  Offset _wheelRemainder = Offset.zero;
  final _vertical = ScrollController();
  final _horizontal = ScrollController();
  final _cursorPosition = ValueNotifier<Offset?>(null);
  final _pressedMappedKeys = <PhysicalKeyboardKey, int>{};
  final _deferredModifiers = <PhysicalKeyboardKey, bool>{};
  final _ignoredKeys = <PhysicalKeyboardKey>{};
  Timer? _capsLockHold;
  bool _skipPaste = false;
  int _pendingPastes = 0;
  int _pendingPointers = 0;
  ModalRoute<dynamic>? _route;
  bool get _current => _appActive && _route?.isCurrent != false;
  int _keyEpoch = 0;
  StreamSubscription<int>? _cursorSubscription;
  int _cursorKind = 0;
  bool _pointerActive = false;
  MouseCursor get _cursor => _cursorKind == _temporarilyHidden && _pointerActive
      ? SystemMouseCursors.basic
      : remoteCursor(_cursorKind);
  bool get _usesRemoteCursor => widget.canInput && widget.onOpenPreview == null;
  bool _appActive = true;
  final _localIme = RemoteLocalIme();
  final _canvasKey = GlobalKey();
  Offset? _lastAnchor;
  bool _positionPending = false;

  bool get _localImeEnabled =>
      widget.imeMode == RemoteImeMode.local && widget.onCommitText != null;

  void _compositionChanged() {
    // The IME may consume the key-up of a modifier pressed before composing.
    if (_localIme.isComposing &&
        (_pressedMappedKeys.isNotEmpty ||
            _deferredModifiers.isNotEmpty ||
            _pendingPastes > 0)) {
      _release();
    }
  }

  void _syncLocalIme() {
    final active = widget.canInput && widget.focus.hasPrimaryFocus && _current;
    final local = _localImeEnabled;
    final controller = RemoteImeController.instance;
    if (!active || (!local && _localIme.attached)) _localIme.reset();
    controller.setSuppressed(this, active && !local && widget.suppressLocalIme);
    if (active && local) {
      // Restore the HWND before TextInput.show, even during a focus handoff.
      if (!_localIme.attached) controller.releaseAll();
      final commit = widget.onCommitText!;
      _localIme.open((text) {
        // A suspended RPC may complete after focus has left and returned.
        // Check this same input epoch before every remaining UTF-8 chunk.
        final epoch = _keyEpoch;
        return commit(
          text,
          () =>
              mounted &&
              epoch == _keyEpoch &&
              _current &&
              widget.canInput &&
              widget.focus.hasPrimaryFocus &&
              _localIme.attached,
        );
      });
      _scheduleCaret();
    }
  }

  void _scheduleCaret() {
    if (!_localIme.attached || _positionPending) return;
    _positionPending = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _positionPending = false;
      if (mounted) _updateCaret();
    });
  }

  void _updateCaret() {
    if (!_localIme.attached) return;
    final box = _canvasKey.currentContext?.findRenderObject();
    if (box is RenderBox) _localIme.position(box, _lastAnchor);
  }

  void _listenCursor() {
    _cursorSubscription?.cancel();
    _cursorKind = 0;
    _pointerActive = false;
    _cursorSubscription = widget.cursorChanges?.call(widget.viewer).listen((
      kind,
    ) {
      if (!mounted || kind == _cursorKind) return;
      if (_usesRemoteCursor) {
        setState(() => _cursorKind = kind);
      } else {
        _cursorKind = kind;
      }
    });
  }

  // The Mac may stay hidden after synthetic mouse movement, or the hide
  // message may arrive after the user has already moved. Local activity wins
  // until typing resumes. Never rebuild the texture on every mouse move.
  void _setPointerActive(bool active) {
    if (_pointerActive == active) return;
    _pointerActive = active;
    if (_cursorKind == _temporarilyHidden && _usesRemoteCursor) {
      setState(() {});
    }
  }

  Timer? _pendingMove;
  (int, int)? _latestMove;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _appActive = lifecycle == null || lifecycle == AppLifecycleState.resumed;
    _localIme.composingText.addListener(_compositionChanged);
    widget.focus.addListener(_syncLocalIme);
    _listenCursor();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _route = ModalRoute.of(context);
    _syncLocalIme();
  }

  @override
  void didUpdateWidget(RemoteSurface old) {
    super.didUpdateWidget(old);
    if (old.focus != widget.focus) {
      old.focus.removeListener(_syncLocalIme);
      widget.focus.addListener(_syncLocalIme);
    }
    final inputChanged =
        old.imeMode != widget.imeMode ||
        (old.onCommitText == null) != (widget.onCommitText == null);
    final keyboardChanged =
        old.remoteOs != widget.remoteOs ||
        old.modifierMapping != widget.modifierMapping ||
        old.mapAtDestination != widget.mapAtDestination ||
        old.switchMacInputSource != widget.switchMacInputSource ||
        old.forwardShortcuts != widget.forwardShortcuts ||
        (old.beforePaste == null) != (widget.beforePaste == null) ||
        !listEquals(old.ignoredShortcuts, widget.ignoredShortcuts);
    if (old.viewer != widget.viewer || old.generation != widget.generation) {
      _lastAnchor = null;
    }
    if (old.viewer != widget.viewer ||
        old.generation != widget.generation ||
        old.focus != widget.focus ||
        old.canInput && !widget.canInput ||
        inputChanged) {
      _localIme.reset();
    }
    _syncLocalIme();
    if (old.viewer != widget.viewer ||
        old.generation != widget.generation ||
        old.cursorChanges != widget.cursorChanges) {
      _listenCursor();
    }
    if (old.measurements != widget.measurements) old.measurements?.detach(this);
    if (inputChanged ||
        keyboardChanged ||
        old.focus != widget.focus ||
        old.canInput && !widget.canInput ||
        old.generation != widget.generation ||
        old.scale != widget.scale ||
        old.zoomPercent != widget.zoomPercent ||
        old.viewer != widget.viewer) {
      if (old.viewer != widget.viewer) {
        old.send(old.viewer, DesktopAction.release);
      }
      _release();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appActive = state == AppLifecycleState.resumed;
    _syncLocalIme();
    if (!_appActive) {
      RemoteImeController.instance.releaseAll();
      _release();
    }
  }

  @override
  void dispose() {
    widget.focus.removeListener(_syncLocalIme);
    _localIme.composingText.removeListener(_compositionChanged);
    _localIme.dispose();
    RemoteImeController.instance.setSuppressed(this, false);
    _release();
    widget.measurements?.detach(this);
    _cursorSubscription?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _vertical.dispose();
    _horizontal.dispose();
    _cursorPosition.dispose();
    super.dispose();
  }

  void _clearKeyboard() {
    _cancelCapsLock();
    _keyEpoch++;
    if (_pendingPastes > 0) _localIme.cancelPending();
    _pendingPastes = 0;
    _pendingPointers = 0;
    _skipPaste = false;
    _deferredModifiers.clear();
    _ignoredKeys.clear();
    _pressedMappedKeys.clear();
  }

  void _release() {
    _clearKeyboard();
    _cancelMove();
    _cursorPosition.value = null;
    _buttons = 0;
    _wheelRemainder = Offset.zero;
    widget.send(widget.viewer, DesktopAction.release);
  }

  void _cancelMove() {
    _pendingMove?.cancel();
    _pendingMove = null;
    _latestMove = null;
  }

  void _flushMove() {
    _pendingMove = null;
    final point = _latestMove;
    _latestMove = null;
    if (!mounted || !_current || !widget.canInput || point == null) return;
    _lastMove = _motion.elapsedMilliseconds;
    widget.send(
      widget.viewer,
      DesktopAction.move,
      generation: widget.generation,
      x: point.$1,
      y: point.$2,
    );
  }

  KeyEventResult _key(FocusNode _, KeyEvent event) {
    if (!_current) return KeyEventResult.ignored;
    final physical = event.physicalKey;
    final caps = physical == PhysicalKeyboardKey.capsLock;
    if (!caps && event is KeyDownEvent) {
      _cancelCapsLock();
      if (widget.canInput && !event.synthesized && !_isModifier(physical)) {
        _setPointerActive(false);
      }
    }
    if (caps && _windowsToMac) {
      // Flutter synchronizes the local lock LED with synthesized down/up
      // pairs on startup and focus changes. They aren't user input.
      if (event.synthesized) {
        _cancelCapsLock();
        if (event is KeyUpEvent && _pressedMappedKeys.containsKey(physical)) {
          _sendKey(physical, false);
        }
        return KeyEventResult.handled;
      }
      if (event is KeyRepeatEvent) return KeyEventResult.handled;
    }
    // Windows can report VK_PROCESSKEY before the first composing update.
    // Let the platform handle it without running session or ancestor shortcuts.
    if (_localImeEnabled && (_localIme.isComposing || _isImeKey(event))) {
      _localIme.noteInputKey(event);
      return KeyEventResult.skipRemainingHandlers;
    }
    if (_ignoredKeys.contains(physical)) {
      if (event is KeyUpEvent) _ignoredKeys.remove(physical);
      return KeyEventResult.ignored;
    }
    if (event is KeyUpEvent && _deferredModifiers.containsKey(physical)) {
      if (_deferredModifiers.remove(physical) == true) {
        return KeyEventResult.ignored;
      }
      // A standalone modifier tap was not part of an ignored shortcut.
      _sendKey(physical, true);
      _sendKey(physical, false);
      return KeyEventResult.handled;
    }
    if (widget.canInput &&
        event is KeyUpEvent &&
        _pressedMappedKeys.containsKey(physical)) {
      _sendKey(physical, false);
      return KeyEventResult.handled;
    }
    final keyboard = HardwareKeyboard.instance;
    if (widget.canInput &&
        event is KeyDownEvent &&
        widget.ignoredShortcuts.isNotEmpty &&
        widget.ignoredShortcuts.contains(
          SessionHotkey(
            event.logicalKey.keyId,
            SessionHotkey.activeModifiers(),
          ),
        )) {
      final held = [
        ..._deferredModifiers.keys,
        ..._pressedMappedKeys.keys.where(_isModifier),
      ];
      if (_pressedMappedKeys.isNotEmpty) _release();
      // The same held modifier can still be used with a later remote chord.
      for (final key in held) {
        _deferredModifiers[key] = true;
      }
      _ignoredKeys.add(physical);
      return KeyEventResult.ignored;
    }
    if (widget.onShortcut?.call(event) == true) {
      // Session shortcuts release the destination before running an action.
      // Retire local deferred edges too, including a still-pending paste.
      if (event is KeyDownEvent) _clearKeyboard();
      return KeyEventResult.handled;
    }
    if (widget.canInput &&
        _localImeEnabled &&
        !keyboard.isControlPressed &&
        !keyboard.isAltPressed &&
        !keyboard.isMetaPressed &&
        _isPrintable(event)) {
      _localIme.noteInputKey(event);
      return KeyEventResult.skipRemainingHandlers;
    }
    if (!widget.canInput) return KeyEventResult.ignored;
    if (caps && _windowsToMac && _localImeEnabled) {
      // The local IME owns letter case. Forwarding a lock would silently
      // change the Mac's state for the next remote-IME session.
      return KeyEventResult.skipRemainingHandlers;
    }
    if (caps && _canSwitchMacSource) {
      _handleMacCapsLock(event);
      return KeyEventResult.handled;
    }
    final usage = physical.usbHidUsage;
    if (usage < 0x00070004 || usage > 0x000700e7) return KeyEventResult.ignored;
    if (!widget.forwardShortcuts) {
      final systemKey = usage == 0x000700e3 || usage == 0x000700e7;
      final systemChord =
          keyboard.isMetaPressed ||
          keyboard.isAltPressed &&
              (usage == 0x0007002b || usage == 0x0007003d) ||
          keyboard.isControlPressed && usage == 0x00070029;
      if (systemKey || systemChord) {
        _release();
        return KeyEventResult.ignored;
      }
    }
    if (event is KeyRepeatEvent && !_pressedMappedKeys.containsKey(physical)) {
      return KeyEventResult.ignored;
    }
    // Do not send even the modifier down for a local-only chord. In
    // particular, sending Windows down/up on its own opens the Start menu.
    if (event is KeyDownEvent &&
        _isModifier(physical) &&
        widget.ignoredShortcuts.isNotEmpty) {
      final mods = SessionHotkey.activeModifiers();
      if (widget.ignoredShortcuts.any(
        (binding) => binding.modifiers & mods == mods,
      )) {
        _deferredModifiers[physical] = false;
        return KeyEventResult.handled;
      }
    }
    if (event is KeyDownEvent && !_flushModifiers()) {
      return KeyEventResult.handled;
    }
    _sendKey(physical, event is! KeyUpEvent);
    return KeyEventResult.handled;
  }

  static bool _isModifier(PhysicalKeyboardKey key) =>
      key.usbHidUsage >= 0x700e0 && key.usbHidUsage <= 0x700e7;

  bool get _windowsToMac =>
      defaultTargetPlatform == TargetPlatform.windows &&
      widget.remoteOs == 'macOS';

  bool get _canSwitchMacSource =>
      _windowsToMac &&
      widget.imeMode == RemoteImeMode.remote &&
      (!widget.mapAtDestination || widget.switchMacInputSource != null) &&
      widget.canInput &&
      _current &&
      widget.focus.hasPrimaryFocus;

  void _cancelCapsLock() {
    _capsLockHold?.cancel();
    _capsLockHold = null;
  }

  void _handleMacCapsLock(KeyEvent event) {
    if (event is KeyUpEvent) {
      if (_capsLockHold != null) {
        _cancelCapsLock();
        _switchMacSource();
      }
      return;
    }
    // Do not turn a chord, drag, or overlapping keystroke into a lock.
    if (event is! KeyDownEvent ||
        _buttons != 0 ||
        _pressedMappedKeys.isNotEmpty ||
        _deferredModifiers.isNotEmpty ||
        HardwareKeyboard.instance.physicalKeysPressed.any(
          (key) => key != PhysicalKeyboardKey.capsLock,
        )) {
      return;
    }
    _capsLockHold ??= Timer(const Duration(milliseconds: 500), () {
      _capsLockHold = null;
      if (mounted && _canSwitchMacSource) {
        // Only a hold reaches the agent as a physical lock key. The matching
        // up follows the ordinary pressed-key path before shortcut handling.
        _sendKey(PhysicalKeyboardKey.capsLock, true);
      }
    });
  }

  void _switchMacSource() {
    final epoch = _keyEpoch;
    void send() {
      if (!mounted || epoch != _keyEpoch || !_canSwitchMacSource) return;
      final sent =
          widget.switchMacInputSource?.call(widget.viewer, widget.generation) ??
          sendRemoteChord(
            macInputSourceKeys,
            (code, down) => widget.send(
              widget.viewer,
              DesktopAction.key,
              generation: widget.generation,
              code: code,
              down: down,
            ),
          );
      if (!sent) _release();
    }

    // Do not overtake a queued paste or send the chord with Ctrl still held.
    if (!_localIme.deferKey(send)) send();
  }

  bool _flushModifiers() {
    if (_deferredModifiers.isEmpty) return true;
    final keys = _deferredModifiers.keys.toList();
    _deferredModifiers.clear();
    return keys.every((key) => _sendKey(key, true));
  }

  static bool _isImeKey(KeyEvent event) {
    // The CJK conversion range includes LogicalKeyboardKey.process.
    final id = event.logicalKey.keyId;
    return id >= LogicalKeyboardKey.convert.keyId &&
        id <= LogicalKeyboardKey.zenkakuHankaku.keyId;
  }

  static bool _isPrintable(KeyEvent event) {
    final character = event.character;
    if (character != null &&
        character.isNotEmpty &&
        !LogicalKeyboardKey.isControlCharacter(character)) {
      return true;
    }
    final id = event.logicalKey.keyId;
    if (id >= 0x20 && id <= 0x10ffff && id != 0x7f) return true;
    // Some desktop layouts omit character data on key-up and keypad events.
    final usage = event.physicalKey.usbHidUsage;
    return usage >= 0x70054 &&
        usage <= 0x70063 &&
        usage != 0x70058 &&
        event.logicalKey.keyLabel.startsWith('Numpad');
  }

  int _mappedUsage(int usage) =>
      remoteKeyUsage(usage, widget.remoteOs, widget.modifierMapping);

  bool get _clipboardModifier {
    final command =
        widget.remoteOs == 'macOS' ||
        widget.remoteOs == null &&
            defaultTargetPlatform == TargetPlatform.macOS;
    final expected = command ? 0x700e3 : 0x700e0;
    var held = false;
    for (final usage in _pressedMappedKeys.values) {
      if (usage < 0x700e0 || usage > 0x700e7) continue;
      final target = widget.mapAtDestination ? _mappedUsage(usage) : usage;
      if ((target & ~4) != expected) return false;
      held = true;
    }
    return held;
  }

  bool _sendKey(PhysicalKeyboardKey physical, bool down) {
    final firstDown = down && !_pressedMappedKeys.containsKey(physical);
    final paste =
        firstDown && physical == PhysicalKeyboardKey.keyV && _clipboardModifier
        ? widget.beforePaste
        : null;
    final copy =
        firstDown &&
            (physical == PhysicalKeyboardKey.keyC ||
                physical == PhysicalKeyboardKey.keyX) &&
            _clipboardModifier
        ? widget.afterCopy
        : null;
    final sent = sendMappedKey(
      _pressedMappedKeys,
      physical,
      widget.mapAtDestination
          ? physical.usbHidUsage
          : _mappedUsage(physical.usbHidUsage),
      down: down,
      send: (usage) {
        bool dispatch() {
          if (_skipPaste && physical == PhysicalKeyboardKey.keyV) {
            if (!down) _skipPaste = false;
            return true;
          }
          final ok = widget.send(
            widget.viewer,
            DesktopAction.key,
            generation: widget.generation,
            code: usage,
            down: down,
          );
          if (ok) copy?.call();
          return ok;
        }

        // Resolve key mapping synchronously so a queued key-up still matches
        // its key-down. A release cancels pending edges without delaying it.
        final epoch = _keyEpoch;
        bool active() =>
            mounted &&
            epoch == _keyEpoch &&
            widget.canInput &&
            widget.focus.hasFocus &&
            _current;
        if (paste != null) {
          _pendingPastes++;
          _localIme.enqueue(() async {
            if (!active()) return;
            var ready = false;
            try {
              ready = await paste();
            } catch (_) {
              // Never paste stale remote data on a failed local read or RPC.
            }
            if (!active()) return;
            _pendingPastes--;
            _skipPaste = !ready;
            if (!dispatch()) _release();
          });
          return true;
        }
        if (_localIme.deferKey(() {
          if (active() && !dispatch()) _release();
        })) {
          return true;
        }
        return dispatch();
      },
    );
    if (!sent) _release();
    return sent;
  }

  (int, int) _point(Offset offset, Size size) {
    int axis(double value, double span) =>
        ((value / span).clamp(0.0, 1.0) * 65535).round();
    return (axis(offset.dx, size.width), axis(offset.dy, size.height));
  }

  // A click must not pass a queued Ctrl+V or its modifier-up. Never retain
  // unbounded mouse motion while waiting for the clipboard or a text commit.
  void _orderedPointer(VoidCallback send) {
    if (_pendingPointers >= 64) {
      _release();
      return;
    }
    final epoch = _keyEpoch;
    if (_localIme.deferKey(() {
      if (!mounted || epoch != _keyEpoch) return;
      _pendingPointers--;
      if (_current && widget.canInput && widget.focus.hasPrimaryFocus) send();
    })) {
      _pendingPointers++;
    } else {
      send();
    }
  }

  void _pointer(PointerEvent event, Size size, {bool buttonEvent = false}) {
    if (!_current || size.isEmpty || event.kind != PointerDeviceKind.mouse) {
      return;
    }
    _trackCursor(event.localPosition, size);
    if (!widget.canInput) return;
    final (x, y) = _point(event.localPosition, size);
    final changed = _buttons ^ event.buttons;
    if (buttonEvent || changed != 0) {
      _cancelCapsLock();
      if (!_flushModifiers()) return;
      _cancelMove();
      _orderedPointer(() {
        for (var index = 0; index < 5; index++) {
          final bit = 1 << index;
          if (changed & bit != 0) {
            widget.send(
              widget.viewer,
              DesktopAction.button,
              generation: widget.generation,
              x: x,
              y: y,
              code: widget.swapButtons && index < 2 ? 2 - index : index + 1,
              down: event.buttons & bit != 0,
            );
          }
        }
      });
      _buttons = event.buttons;
      return;
    }
    if (_pendingPointers > 0 || _pendingPastes > 0) return;
    _latestMove = (x, y);
    final remaining = 4 - (_motion.elapsedMilliseconds - _lastMove);
    if (remaining <= 0) {
      _pendingMove?.cancel();
      _flushMove();
    } else {
      _pendingMove ??= Timer(Duration(milliseconds: remaining), _flushMove);
    }
  }

  void _trackCursor(Offset position, Size size) {
    final inside = size.contains(position);
    _cursorPosition.value = inside ? position : null;
    if (inside) _setPointerActive(true);
  }

  void _wheel(Offset position, Offset delta, Size size) {
    if (!_current || !widget.canInput || size.isEmpty || !delta.isFinite) {
      return;
    }
    _trackCursor(position, size);
    final direction = widget.invertWheel ? -1 : 1;
    final units =
        Offset(delta.dx, -delta.dy) *
            (3 * direction * widget.wheelSpeed / 100) +
        _wheelRemainder;
    final horizontal = units.dx.truncate();
    final vertical = units.dy.truncate();
    _wheelRemainder =
        units - Offset(horizontal.toDouble(), vertical.toDouble());
    if (horizontal == 0 && vertical == 0) return;
    if (!_flushModifiers()) return;
    _cancelMove();

    final (x, y) = _point(position, size);
    _orderedPointer(() {
      widget.send(
        widget.viewer,
        DesktopAction.move,
        generation: widget.generation,
        x: x,
        y: y,
      );
      widget.send(
        widget.viewer,
        DesktopAction.wheel,
        generation: widget.generation,
        x: horizontal.clamp(-1200, 1200),
        y: vertical.clamp(-1200, 1200),
      );
    });
  }

  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.expand,
    children: [
      _viewport(),
      if (_localImeEnabled)
        Positioned(
          left: 12,
          right: 12,
          bottom: 16,
          child: IgnorePointer(
            child: ValueListenableBuilder<String>(
              valueListenable: _localIme.composingText,
              builder: (_, text, _) => text.isEmpty
                  ? const SizedBox.shrink()
                  : Center(child: NdGlassChip(label: '本机输入法 · $text')),
            ),
          ),
        ),
    ],
  );

  Widget _viewport() => LayoutBuilder(
    builder: (context, constraints) {
      _scheduleCaret();
      if (constraints.maxWidth <= 0 || constraints.maxHeight <= 0) {
        widget.measurements?.detach(this);
        return const SizedBox.shrink();
      }
      final width = widget.frameWidth > 0 ? widget.frameWidth : 1280;
      final height = widget.frameHeight > 0 ? widget.frameHeight : 720;
      final ratio = MediaQuery.devicePixelRatioOf(context);
      final layout = remoteFrameLayout(
        constraints.biggest,
        Size(width.toDouble(), height.toDouble()),
        widget.scale,
        ratio,
        zoomPercent: widget.zoomPercent,
      );
      final windows = defaultTargetPlatform == TargetPlatform.windows;
      final nativePresentation =
          windows || defaultTargetPlatform == TargetPlatform.macOS;
      int physicalExtent(double drawn, double available) {
        final pixels = drawn * ratio;
        final rounded = pixels.round();
        // Keep a fitted rectangle inside the viewport at fractional DPI.
        return windows &&
                drawn <= available &&
                rounded / ratio > available + 1e-6
            ? pixels.floor()
            : rounded;
      }

      final tw = physicalExtent(layout.size.width, constraints.maxWidth);
      final th = physicalExtent(layout.size.height, constraints.maxHeight);
      final resample =
          nativePresentation &&
          layout.filter != FilterQuality.none &&
          (tw != width || th != height) &&
          tw > 0 &&
          th > 0 &&
          tw <= 4096 &&
          th <= 4096 &&
          tw * th <= 4096 * 2304;
      // Match the resampled texture's dimensions so the compositor has no
      // fractional destination edge to scale again.
      final size = windows && resample
          ? Size(tw / ratio, th / ratio)
          : layout.size;
      if (widget.frameWidth > 0 && widget.frameHeight > 0) {
        widget.measurements?.record(this, (
          frame: Size(width.toDouble(), height.toDouble()),
          viewport: constraints.biggest * ratio,
          drawn: size * ratio,
          scale: layout.physicalScale,
          dpr: ratio,
          filter: layout.filter,
        ));
      } else {
        widget.measurements?.detach(this);
      }
      Widget texture = Texture(
        textureId: widget.texture,
        filterQuality: layout.filter,
      );
      if (nativePresentation) {
        texture = _NativeVideoTexture(
          texture: widget.texture,
          source: (width, height),
          target: resample ? (tw, th) : (0, 0),
          liftShadows: widget.liftShadows,
          filter: layout.filter,
        );
      }
      final logicalScale = layout.physicalScale / ratio;
      final scaledCursor =
          _usesRemoteCursor &&
          widget.scaleCursor &&
          _cursor == SystemMouseCursors.basic &&
          (logicalScale < 0.85 || logicalScale > 1.25);
      final picture = Stack(
        fit: StackFit.expand,
        children: [
          texture,
          if (scaledCursor)
            IgnorePointer(
              child: RepaintBoundary(
                child: CustomPaint(
                  key: const ValueKey('remote-scaled-cursor'),
                  painter: _ScaledCursorPainter(
                    _cursorPosition,
                    logicalScale.clamp(0.75, 1.75),
                  ),
                  willChange: true,
                ),
              ),
            ),
        ],
      );
      double snap(double available, double drawn) {
        final centered = math.max(0.0, (available - drawn) / 2);
        return (centered * ratio).round() / ratio - centered;
      }

      final surface = Center(
        child: Transform.translate(
          offset: Offset(
            snap(constraints.maxWidth, size.width),
            snap(constraints.maxHeight, size.height),
          ),
          child: _surface(size, picture, scaledCursor: scaledCursor),
        ),
      );
      if (size.width <= constraints.maxWidth &&
          size.height <= constraints.maxHeight) {
        return surface;
      }
      return Scrollbar(
        controller: _vertical,
        thumbVisibility: size.height > constraints.maxHeight,
        child: SingleChildScrollView(
          controller: _vertical,
          physics: const NeverScrollableScrollPhysics(),
          child: Scrollbar(
            controller: _horizontal,
            thumbVisibility: size.width > constraints.maxWidth,
            notificationPredicate: (notification) =>
                notification.metrics.axis == Axis.horizontal,
            child: SingleChildScrollView(
              controller: _horizontal,
              physics: const NeverScrollableScrollPhysics(),
              scrollDirection: Axis.horizontal,
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  minWidth: constraints.maxWidth,
                  minHeight: constraints.maxHeight,
                ),
                child: surface,
              ),
            ),
          ),
        ),
      );
    },
  );

  void _focusOnPointerDown() {
    if (!_current) return;
    if (!widget.canInput && widget.onShortcut == null) return;
    final focus = widget.focus;
    if (focus.hasFocus && _localImeEnabled && !_localIme.attached) {
      _syncLocalIme();
    }
    if (defaultTargetPlatform == TargetPlatform.windows &&
        !focus.hasFocus &&
        primaryFocus?.context?.findAncestorWidgetOfExactType<EditableText>() !=
            null) {
      // The field's tap-outside handler runs later in this pointer dispatch
      // and can otherwise replace our focus request with its enclosing scope.
      scheduleMicrotask(() {
        if (mounted && widget.focus == focus && _current) {
          focus.requestFocus();
        }
      });
    } else {
      focus.requestFocus();
    }
  }

  void _previewTap(Offset position, Size size, int button) {
    if (!_current) return;
    _cancelCapsLock();
    widget.onSelectPreview?.call();
    if (!widget.canInput && widget.suppressLocalIme && _appActive) {
      RemoteImeController.instance.preparePreviewFocus(widget.focus);
    }
    widget.focus.requestFocus();
    if (!widget.canInput || size.isEmpty || !_flushModifiers()) return;
    final (x, y) = _point(position, size);
    _orderedPointer(() {
      for (final down in [true, false]) {
        widget.send(
          widget.viewer,
          DesktopAction.button,
          generation: widget.generation,
          x: x,
          y: y,
          code: widget.swapButtons ? 3 - button : button,
          down: down,
        );
      }
    });
  }

  Widget _surface(Size size, Widget texture, {required bool scaledCursor}) =>
      SizedBox.fromSize(
        key: _canvasKey,
        size: size,
        child: Focus(
          focusNode: widget.focus,
          onKeyEvent: _key,
          onFocusChange: (focused) {
            _syncLocalIme();
            if (!focused) _release();
          },
          child: MouseRegion(
            cursor: scaledCursor
                ? SystemMouseCursors.none
                : _usesRemoteCursor
                ? _cursor
                : SystemMouseCursors.basic,
            onEnter: (event) {
              if (event.kind == PointerDeviceKind.mouse) {
                _trackCursor(event.localPosition, size);
              }
            },
            onExit: (_) {
              _cursorPosition.value = null;
              _cancelMove();
              if (_buttons != 0) _release();
            },
            child: widget.onOpenPreview != null
                ? GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTapUp: (details) =>
                        _previewTap(details.localPosition, size, 1),
                    onSecondaryTapUp: (details) =>
                        _previewTap(details.localPosition, size, 2),
                    onDoubleTap: widget.onOpenPreview,
                    child: Listener(
                      onPointerSignal: (event) {
                        if (widget.canInput &&
                            widget.focus.hasFocus &&
                            event is PointerScrollEvent) {
                          GestureBinding.instance.pointerSignalResolver
                              .register(
                                event,
                                (_) => _wheel(
                                  event.localPosition,
                                  event.scrollDelta,
                                  size,
                                ),
                              );
                        }
                      },
                      child: texture,
                    ),
                  )
                : Listener(
                    behavior: HitTestBehavior.opaque,
                    onPointerDown: (event) {
                      _lastAnchor = event.localPosition;
                      _focusOnPointerDown();
                      _updateCaret();
                      _pointer(event, size, buttonEvent: true);
                    },
                    onPointerUp: (event) =>
                        _pointer(event, size, buttonEvent: true),
                    onPointerCancel: (_) => _release(),
                    onPointerMove: (event) => _pointer(event, size),
                    onPointerHover: (event) => _pointer(event, size),
                    onPointerSignal: (event) {
                      if (event is PointerScrollEvent) {
                        _wheel(event.localPosition, event.scrollDelta, size);
                      }
                    },
                    onPointerPanZoomUpdate: (event) {
                      if (event.scale == 1 && event.rotation == 0) {
                        _wheel(event.localPosition, -event.localPanDelta, size);
                      }
                    },
                    child: texture,
                  ),
          ),
        ),
      );
}

class _ScaledCursorPainter extends CustomPainter {
  _ScaledCursorPainter(this.position, this.scale) : super(repaint: position);

  final ValueListenable<Offset?> position;
  final double scale;

  static final _arrow = Path()
    ..moveTo(0, 0)
    ..lineTo(0, 17)
    ..lineTo(4.5, 13)
    ..lineTo(7.8, 20)
    ..lineTo(10.7, 18.6)
    ..lineTo(7.5, 12)
    ..lineTo(14, 12)
    ..close();
  static final _fill = Paint()..color = NexDeskPalette.glassText;
  static final _outline = Paint()
    ..color = NexDeskPalette.glassBase
    ..style = PaintingStyle.stroke
    ..strokeJoin = StrokeJoin.round
    ..strokeWidth = 1.3;

  @override
  void paint(Canvas canvas, Size size) {
    final point = position.value;
    if (point == null || !size.contains(point)) return;
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    canvas.translate(point.dx, point.dy);
    canvas.scale(scale);
    canvas.drawPath(_arrow, _fill);
    canvas.drawPath(_arrow, _outline);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_ScaledCursorPainter oldDelegate) =>
      oldDelegate.scale != scale || oldDelegate.position != position;
}

class _NativeVideoTexture extends StatefulWidget {
  const _NativeVideoTexture({
    required this.texture,
    required this.source,
    required this.target,
    required this.liftShadows,
    required this.filter,
  });

  final int texture;
  final (int, int) source, target;
  final bool liftShadows;
  final FilterQuality filter;

  @override
  State<_NativeVideoTexture> createState() => _NativeVideoTextureState();
}

class _NativeVideoTextureState extends State<_NativeVideoTexture> {
  static const _channel = MethodChannel('dev.nexdesk/m1_texture');
  Timer? _resize;
  int _revision = 0;
  bool _nativeSize = false;

  @override
  void initState() {
    super.initState();
    unawaited(_configure(++_revision));
  }

  @override
  void didUpdateWidget(_NativeVideoTexture old) {
    super.didUpdateWidget(old);
    final sameSource =
        widget.texture == old.texture && widget.source == old.source;
    final sameTone = widget.liftShadows == old.liftShadows;
    if (sameSource && sameTone && widget.target == old.target) return;
    final revision = ++_revision;
    _nativeSize = false;
    _resize?.cancel();
    if (sameSource && sameTone && widget.target != (0, 0)) {
      // While dragging, Flutter can scale the previous texture immediately.
      _resize = Timer(
        const Duration(milliseconds: 80),
        () => _configure(revision),
      );
    } else {
      unawaited(_configure(revision));
    }
  }

  Future<void> _configure(int revision) async {
    var accepted = false;
    try {
      accepted =
          await _channel.invokeMethod<bool>('presentation', {
            'texture': widget.texture,
            'sourceWidth': widget.source.$1,
            'sourceHeight': widget.source.$2,
            'targetWidth': widget.target.$1,
            'targetHeight': widget.target.$2,
            'liftShadows': widget.liftShadows,
          }) ==
          true;
    } on MissingPluginException {
      // Older runners still display the original texture.
    } on PlatformException {
      // The texture may have detached while a new layout was pending.
    }
    if (mounted &&
        revision == _revision &&
        accepted &&
        widget.target != (0, 0)) {
      setState(() => _nativeSize = true);
    }
  }

  @override
  void dispose() {
    _resize?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Texture(
    textureId: widget.texture,
    filterQuality: _nativeSize ? FilterQuality.low : widget.filter,
  );
}
