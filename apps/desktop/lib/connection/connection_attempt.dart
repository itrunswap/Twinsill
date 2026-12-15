import 'package:flutter/widgets.dart';

import '../ui/components/nd_modal.dart';

/// Owns only the modal currently shown by one add or verification request.
/// Cancellation must never pop an unrelated route, e.g. a close confirmation.
final class ConnectionAttempt {
  ConnectionAttempt([this.tab]);

  final int? tab;
  Route<dynamic>? _route;
  bool _canceled = false;
  bool get active => !_canceled;
  bool get showing => _route?.isActive == true;

  void cancel() {
    _canceled = true;
    final route = _route;
    if (route != null && route.isActive) route.navigator?.removeRoute(route);
  }

  Future<T?> show<T>(
    BuildContext context, {
    required WidgetBuilder builder,
  }) async {
    if (_canceled) return null;
    final route = NdModal.route<T>(context, builder: builder);
    _route = route;
    try {
      final value = await Navigator.of(
        context,
        rootNavigator: true,
      ).push(route);
      return _canceled ? null : value;
    } finally {
      _route = null;
    }
  }
}
