import '../lan/native_desktop.dart';
import '../lan/remote_modifiers.dart';
import '../lan/remote_surface.dart';

/// Routes input from one surface to explicitly selected live viewers.
final class SynchronizedInput {
  SynchronizedInput(this._send, {this.keyMapper});

  final DesktopActionSender _send;
  final int Function(int viewer, int usage)? keyMapper;
  final _active = <int, int>{};
  final _pressed = <int, Map<int, int>>{};

  void release() {
    for (final viewer in _active.keys) {
      _send(viewer, DesktopAction.release);
    }
    _active.clear();
    _pressed.clear();
  }

  void reconcile(Map<int, int> eligible) {
    if (_active.entries.any((entry) => eligible[entry.key] != entry.value)) {
      release();
    }
  }

  bool dispatch(
    int source,
    DesktopAction action, {
    required Map<int, int> eligible,
    required int generation,
    required int x,
    required int y,
    required int code,
    required bool down,
    bool remapKeys = true,
  }) {
    if (action == DesktopAction.release) {
      final sent = _active.containsKey(source);
      release();
      return sent || _send(source, DesktopAction.release);
    }
    reconcile(eligible);
    if (action == DesktopAction.select || eligible[source] != generation) {
      return false;
    }

    for (final viewer in [
      source,
      ...eligible.keys.where((id) => id != source),
    ]) {
      final current = eligible[viewer]!;
      bool send(int usage) => _send(
        viewer,
        action,
        generation: current,
        x: x,
        y: y,
        code: usage,
        down: down,
      );
      final mapper = remapKeys ? keyMapper : null;
      final sent = action == DesktopAction.key && mapper != null
          ? sendMappedKey(
              _pressed.putIfAbsent(viewer, () => {}),
              code,
              mapper(viewer, code),
              down: down,
              send: send,
            )
          : send(code);
      if (!sent) {
        _send(viewer, DesktopAction.release);
        release();
        return false;
      }
      _active[viewer] = current;
    }
    return true;
  }
}
