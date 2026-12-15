import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// A short-lived text client for the focused remote canvas. The platform sends
/// full editing snapshots, including any text committed since the last clear.
final class RemoteLocalIme with TextInputClient {
  static const _idle = Duration(milliseconds: 250);
  static const _empty = TextEditingValue(
    selection: TextSelection.collapsed(offset: 0),
  );
  static const _configuration = TextInputConfiguration(
    inputType: TextInputType.text,
    autocorrect: false,
    enableSuggestions: true,
    enableDeltaModel: false,
    inputAction: TextInputAction.done,
    enableIMEPersonalizedLearning: false,
  );
  static RemoteLocalIme? _active;
  static bool get composing => _active?.isComposing ?? false;

  final composingText = ValueNotifier<String>('');
  TextInputConnection? _connection;
  TextEditingValue _value = _empty;
  Future<void> Function(String)? _commit;
  Future<void>? _tail;
  int _epoch = 0;
  String _committedPrefix = '';
  String _stalePrefix = '';
  bool _typedAfterClear = false;
  Timer? _clearTimer;

  bool get attached => _connection?.attached == true;
  bool get isComposing => attached && composingText.value.isNotEmpty;

  void open(Future<void> Function(String) commit) {
    _commit = commit;
    if (attached) return;
    _active = this;
    _resetBuffer();
    _connection = TextInput.attach(this, _configuration)
      ..setEditingState(_empty)
      ..show();
  }

  void position(RenderBox box, Offset? lastAnchor) {
    if (!attached || !box.attached || !box.hasSize || box.size.isEmpty) return;
    final size = box.size;
    final anchor = lastAnchor ?? Offset(size.width / 2, size.height * .75);
    final rect = Rect.fromLTWH(
      anchor.dx.clamp(0, size.width).toDouble(),
      anchor.dy.clamp(0, size.height).toDouble(),
      2,
      20,
    );
    _connection!
      ..setEditableSizeAndTransform(size, box.getTransformTo(null))
      ..setComposingRect(rect)
      ..setCaretRect(rect);
  }

  void reset() {
    // Focus loss, viewer changes and permission revocation must never wait
    // for a previous session's text acknowledgement.
    cancelPending();
    close();
  }

  void cancelPending() {
    _epoch++;
    _tail = null;
  }

  void close() {
    if (_connection == null) return;
    _connection?.close();
    connectionClosed();
  }

  @override
  void connectionClosed() {
    if (attached) _connection?.connectionClosedReceived();
    if (_active == this) _active = null;
    _connection = null;
    _commit = null;
    _resetBuffer();
  }

  void _resetBuffer() {
    _clearTimer?.cancel();
    _clearTimer = null;
    _committedPrefix = '';
    _stalePrefix = '';
    _typedAfterClear = false;
    _value = _empty;
    composingText.value = '';
  }

  void dispose() {
    reset();
    composingText.dispose();
  }

  @override
  TextEditingValue get currentTextEditingValue => _value;

  @override
  AutofillScope? get currentAutofillScope => null;

  void _clearIfIdle() {
    if (!attached || isComposing || _committedPrefix.isEmpty) return;
    _stalePrefix = _committedPrefix;
    _typedAfterClear = false;
    _committedPrefix = '';
    _value = _empty;
    _connection!.setEditingState(_empty);
    // A late snapshot may still include the cleared text. Don't mistake an
    // identical phrase typed after a pause for that old snapshot.
    _clearTimer = Timer(_idle, () => _stalePrefix = '');
  }

  // A process key can commit an entire new phrase without an intermediate
  // composing snapshot. Key-up and synthesized events are not fresh input.
  void noteInputKey(KeyEvent event) {
    if (_stalePrefix.isNotEmpty &&
        _value.text.isEmpty &&
        event is KeyDownEvent &&
        !event.synthesized) {
      _typedAfterClear |=
          event.character == null || _stalePrefix.startsWith(event.character!);
    }
  }

  @override
  void updateEditingValue(TextEditingValue value) {
    final commit = _commit;
    if (!attached || commit == null) return;
    if (value.composing.isValid && !value.isComposingRangeValid) return;

    if (_stalePrefix.isNotEmpty) {
      final cleared = _stalePrefix.length;
      final range = value.composing;
      final fresh = _typedAfterClear && _value.text.isEmpty;
      _typedAfterClear = false;
      if (!fresh &&
          value.text.startsWith(_stalePrefix) &&
          (range.isCollapsed || range.start >= cleared)) {
        // replaced() also shifts the selection and composing range in UTF-16.
        value = value.replaced(TextRange(start: 0, end: cleared), '');
        if (value.text.isEmpty && _value.text.isEmpty) return;
      } else {
        // The platform has applied the clear and started a fresh buffer.
        _stalePrefix = '';
        _committedPrefix = '';
      }
    }
    _clearTimer?.cancel();
    _clearTimer = null;
    _value = value;
    final range = value.composing;
    final composing = range.isValid && !range.isCollapsed;
    final previous = _committedPrefix;
    final prefix = composing
        ? value.text.substring(0, range.start)
        : value.text;
    _committedPrefix = prefix;
    composingText.value = composing ? range.textInside(value.text) : '';
    if (!composing && prefix.isNotEmpty) {
      _clearTimer = Timer(_idle, _clearIfIdle);
    }

    // A shrink or replacement re-bases the buffer. Editing keys themselves
    // already travel over the physical keyboard channel.
    if (prefix.length <= previous.length || !prefix.startsWith(previous)) {
      return;
    }
    final text = prefix
        .substring(previous.length)
        .replaceAll(RegExp(r'[\x00-\x1f\x7f-\x9f]'), '');
    if (text.isEmpty) return;
    enqueue(() => commit(text));
  }

  // Ordinary keys stay synchronous on an idle connection. Once a text or paste RPC
  // is outstanding, subsequent key edges and commits share the same queue.
  bool deferKey(VoidCallback send) {
    if (_tail == null) return false;
    enqueue(send);
    return true;
  }

  void enqueue(FutureOr<void> Function() action) {
    final epoch = _epoch;
    late final Future<void> tail;
    tail = (_tail ?? Future<void>.value()).then((_) async {
      if (_epoch != epoch) return;
      try {
        await action();
      } catch (error, stack) {
        FlutterError.reportError(
          FlutterErrorDetails(
            exception: error,
            stack: stack,
            library: 'remote input',
          ),
        );
      } finally {
        if (identical(_tail, tail)) _tail = null;
      }
    });
    _tail = tail;
  }

  @override
  void performAction(TextInputAction action) {
    // Enter is either consumed by the IME or forwarded as a physical key.
  }

  @override
  void performPrivateCommand(String action, Map<String, dynamic> data) {}
  @override
  void updateFloatingCursor(RawFloatingCursorPoint point) {}
  @override
  void showAutocorrectionPromptRect(int start, int end) {}
}
