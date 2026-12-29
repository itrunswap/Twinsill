import 'dart:async';
import 'dart:collection';

/// Only the wire fields are sent across the isolate boundary. A page may
/// withdraw its interest while the native request is queued or in flight.
final class PresenceRequest extends UnmodifiableMapView<String, Object?> {
  PresenceRequest(String origin, String device, {this.metrics})
    : super({
        'operation': 'directory_presence',
        'origin': origin,
        'device': device,
      });

  final ProbeMetrics? metrics;
  void Function()? _cancel;

  void cancel() => _cancel?.call();
}

/// Per history, counted once per coalesced job. A timeout withdraws interest
/// but only the native return releases the worker. Never retain request data.
final class ProbeMetrics {
  int _queued = 0, _started = 0, _released = 0, _timeouts = 0, _withdrawn = 0;
  int _full = 0, _waiting = 0;
  int? _queueMs, _workerMs;

  Map<String, int> toJson() => {
    'queued': _queued,
    'waiting': _waiting,
    'started': _started,
    'released': _released,
    'active': _started - _released,
    'timeouts': _timeouts,
    'withdrawn': _withdrawn,
    'full': _full,
    'last_queue_ms': ?_queueMs,
    'last_worker_ms': ?_workerMs,
  };
}

typedef _Target = (String, String);

final class _Probe {
  _Probe(this.request, this.metrics) {
    metrics?._queued++;
    metrics?._waiting++;
  }

  final ProbeMetrics? metrics;
  final elapsed = Stopwatch()..start();

  final Map<String, Object?> request;
  final listeners = <Completer<Object?>>{};
  late final Timer timeout;
  bool started = false;
}

/// Each worker executes one blocking native call at a time. All local reads
/// and writes stay on worker zero in issue order. A late HTTP reply cannot
/// release its worker early or complete another generation's request.
final class LocalRequests {
  LocalRequests(this._send);

  static const _capacity = 16;
  static const _deadline = Duration(seconds: 6);
  final Future<Object?> Function(int, Map<String, Object?>) _send;
  final _presence = <_Target, _Probe>{};
  final _idle = [1, 2];

  Future<Object?> request(Map<String, Object?> request) {
    final operation = request['operation'];
    // A blocking WebSocket read must never queue ahead of stop, local
    // settings, LAN discovery, or identity/presence probes.
    if (operation is String && operation.startsWith('account_')) {
      return _send(operation == 'account_watch_next' ? 5 : 4, request);
    }
    if (operation == 'discover_lan' || operation == 'directory_health') {
      return _send(3, request);
    }
    if (operation != 'directory_presence') return _send(0, request);
    final origin = request['origin'];
    final device = request['device'];
    if (origin is! String || device is! String) return Future.value();
    final key = (origin, device);
    var probe = _presence[key];
    if (probe == null) {
      final metrics = request is PresenceRequest ? request.metrics : null;
      if (_presence.length >= _capacity) {
        metrics?._full++;
        return Future.value();
      }
      final pending = _Probe(Map.of(request), metrics);
      pending.timeout = Timer(_deadline, () {
        metrics?._timeouts++;
        _finish(key, pending, null);
      });
      probe = _presence[key] = pending;
    }
    final job = probe;
    final reply = Completer<Object?>();
    job.listeners.add(reply);
    if (request is PresenceRequest) {
      request._cancel = () {
        if (!job.listeners.remove(reply)) return;
        reply.complete();
        if (job.listeners.isEmpty) {
          job.metrics?._withdrawn++;
          _finish(key, job, null);
        }
      };
    }
    _drain();
    return reply.future;
  }

  void _finish(_Target key, _Probe job, Object? result) {
    if (_presence[key] != job) return;
    _presence.remove(key);
    job.timeout.cancel();
    if (!job.started) job.metrics?._waiting--;
    for (final reply in job.listeners) {
      reply.complete(result);
    }
    job.listeners.clear();
  }

  void _drain() {
    while (_idle.isNotEmpty) {
      final pending = _presence.entries
          .where((e) => !e.value.started)
          .firstOrNull;
      if (pending == null) return;
      pending.value.started = true;
      unawaited(_run(_idle.removeLast(), pending.key, pending.value));
    }
  }

  Future<void> _run(int worker, _Target key, _Probe job) async {
    final metrics = job.metrics;
    metrics?._waiting--;
    metrics?._started++;
    metrics?._queueMs = job.elapsed.elapsedMilliseconds;
    job.elapsed.reset();
    Object? result;
    try {
      result = await _send(worker, job.request);
    } on StateError {
      // Older libraries may not implement the presence operation.
    } finally {
      metrics?._released++;
      metrics?._workerMs = job.elapsed.elapsedMilliseconds;
      _idle.add(worker);
      _finish(key, job, result);
      _drain();
    }
  }
}
