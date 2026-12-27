import 'dart:async';
import 'dart:convert';

import '../foundation/detached.dart';
import '../foundation/untrusted_json.dart';
import '../server/coordinator.dart';
import '../server/worker_reports.dart';

/// Told what a Pusher server does, per application (its id): for metrics,
/// dashboards and Pulse. Every method does nothing unless overridden, so an
/// observer implements only what it needs; none is awaited, and they run on
/// the server's hot paths, so they must be quick.
class PusherObserver {
  /// An observer that ignores everything.
  const PusherObserver();

  /// A client connected (after the quota and origin checks).
  void connectionOpened(String app) {}

  /// A connected client went away.
  void connectionClosed(String app) {}

  /// A connection joined [channel].
  void subscribed(String app, String channel) {}

  /// A connection left [channel].
  void unsubscribed(String app, String channel) {}

  /// A client sent a message.
  void received(String app) {}

  /// A frame went out to a client.
  void sent(String app) {}

  /// A frame was published to its channel's subscribers in every isolate
  /// (and the other servers), which took [took].
  void published(String app, Duration took) {}

  /// A connection, message or subscription was refused for [reason]
  /// (`connection_quota`, `rate_limit`, `client_event_rate`,
  /// `channel_limit`).
  void rejected(String app, String reason) {}

  /// A frame of connection [socketId] went [direction] (`in` from the
  /// client, `out` to it) with [payload]: for `reverb:start --debug`.
  void frame(String app, String socketId, String direction, Object? payload) {}

  /// The kind of [channel]: `presence`, `encrypted`, `private` or `public`.
  static String channelType(String channel) => switch (channel) {
    _ when channel.startsWith('presence-') => 'presence',
    _ when channel.startsWith('private-encrypted-') => 'encrypted',
    _ when channel.startsWith('private-') => 'private',
    _ => 'public',
  };
}

/// Several observers as one.
final class PusherObservers extends PusherObserver {
  /// [observers], told in order.
  const PusherObservers(this.observers);

  /// The observers.
  final List<PusherObserver> observers;

  @override
  void connectionOpened(String app) {
    for (final o in observers) {
      o.connectionOpened(app);
    }
  }

  @override
  void connectionClosed(String app) {
    for (final o in observers) {
      o.connectionClosed(app);
    }
  }

  @override
  void subscribed(String app, String channel) {
    for (final o in observers) {
      o.subscribed(app, channel);
    }
  }

  @override
  void unsubscribed(String app, String channel) {
    for (final o in observers) {
      o.unsubscribed(app, channel);
    }
  }

  @override
  void received(String app) {
    for (final o in observers) {
      o.received(app);
    }
  }

  @override
  void sent(String app) {
    for (final o in observers) {
      o.sent(app);
    }
  }

  @override
  void published(String app, Duration took) {
    for (final o in observers) {
      o.published(app, took);
    }
  }

  @override
  void rejected(String app, String reason) {
    for (final o in observers) {
      o.rejected(app, reason);
    }
  }

  @override
  void frame(String app, String socketId, String direction, Object? payload) {
    for (final o in observers) {
      o.frame(app, socketId, direction, payload);
    }
  }
}

/// Writes every frame and connection to [log] (`reverb:start --debug`, as
/// Laravel's `reverb:start --debug`), with the `auth` signature and
/// `channel_data` of subscriptions, the members of presence channels, the
/// `user_data` of a sign-in, and any secret, masked. It never throws: a
/// frame it cannot show is logged as a placeholder.
final class PusherFrameLog extends PusherObserver {
  /// Frames written to [log].
  const PusherFrameLog(this.log);

  /// Where the lines go (the application's logger at `info`).
  final void Function(String line) log;

  static const Set<String> _masked = {
    'auth',
    'channel_data',
    'secret',
    'app_secret',
    // Presence members: `user_info` of member_added, and the `hash` of
    // every member's info in subscription_succeeded.
    'user_info',
    'hash',
    // pusher:signin and pusher:signin_success.
    'user_data',
  };

  /// [payload] with its signatures and secrets masked. A frame that is not
  /// JSON (it could hold a secret) is shown as its length, a binary one as
  /// its size, and a number JSON cannot write (`1e999` decodes to
  /// infinity) as text.
  static String mask(Object? payload) {
    if (payload is List<int>) {
      return '[binary frame, ${payload.length} bytes]';
    }
    if (payload is! String) {
      return '$payload';
    }
    final Object? decoded;
    try {
      decoded = decodeUntrustedJsonText(payload);
    } on FormatException {
      return _notJson(payload);
    }
    return jsonEncode(_walk(decoded));
  }

  static String _notJson(String text) =>
      '[not JSON, ${text.length} characters]';

  /// How deep [mask] looks; what is deeper is shown as [_tooDeep], never
  /// as it is (it could hold a secret). Pusher frames are a few levels
  /// deep. Recursing without a bound overflowed the stack on 4 500 nested
  /// arrays, under 10 KB.
  static const int _maxDepth = 32;
  static const String _tooDeep = '[deeper than 32 levels]';

  static Object? _walk(Object? value, [int depth = 0]) {
    if (depth >= _maxDepth) {
      return (value is num && value.isFinite) || value is bool || value == null
          ? value
          : _tooDeep;
    }
    switch (value) {
      // Infinity or NaN, which jsonEncode refuses.
      case final double number when !number.isFinite:
        return '$number';
      case final Map<String, Object?> map:
        return {
          for (final MapEntry(:key, :value) in map.entries)
            key: _masked.contains(key) && value != null
                ? '***'
                : _walk(value, depth + 1),
        };
      case final List<Object?> list:
        return [for (final v in list) _walk(v, depth + 1)];
      // Pusher sends `data` as JSON text inside the frame: an object, or an
      // array, after any white space JSON allows (a secret inside must not
      // show because the text began with a space or a `[`).
      case final String text when _isJsonContainer(text):
        try {
          return jsonEncode(_walk(decodeUntrustedJsonText(text), depth + 1));
        } on FormatException {
          return _notJson(text);
        }
      default:
        return value;
    }
  }

  /// Whether [text]'s first character that is not JSON white space opens
  /// an object or an array.
  static bool _isJsonContainer(String text) {
    for (var i = 0; i < text.length; i++) {
      switch (text.codeUnitAt(i)) {
        case 0x20 || 0x09 || 0x0A || 0x0D:
          continue;
        case 0x7B || 0x5B:
          return true;
        default:
          return false;
      }
    }
    return false;
  }

  @override
  void connectionOpened(String app) => _write('[$app] connection opened');

  @override
  void connectionClosed(String app) => _write('[$app] connection closed');

  @override
  void frame(String app, String socketId, String direction, Object? payload) {
    String shown;
    try {
      shown = mask(payload);
    } on Object {
      shown = '[frame not shown]';
    }
    _write('[$app] $socketId ${direction == 'in' ? '<-' : '->'} $shown');
  }

  /// [log], which must not throw: an observer that throws closes the
  /// client's connection.
  void _write(String line) {
    try {
      log(line);
    } on Object {
      // Nowhere to report it; the connection goes on.
    }
  }
}

/// This isolate's Pusher activity by application, reported to the
/// coordinator as topic [topic] of `WorkerReports` every [interval] while
/// it has connections (`REVERB_PULSE_INGEST_INTERVAL`), for Pulse's
/// *Reverb* card and the Reverb dashboard.
final class ReverbStats extends PusherObserver {
  /// Stats sent through [channel] every [interval]; [worker] names this
  /// isolate (its debug name by default).
  ReverbStats(
    this.channel, {
    this.interval = const Duration(seconds: 15),
    String? worker,
  }) : _reports = WorkerReports(channel, worker: worker);

  /// The topic of the reports.
  static const String topic = 'reverb';

  /// The channel to the coordinator.
  final CoordinatorChannel channel;

  /// How often a report is sent while there are connections.
  final Duration interval;

  final WorkerReports _reports;
  final Map<String, _AppStats> _apps = {};

  /// The periodic flush, detached from the connection that starts it (its
  /// request's zone would outlive it otherwise, Review #149).
  Detached<Timer>? _timer;

  _AppStats _of(String app) => _apps[app] ??= _AppStats();

  /// Open connections on this isolate, every application together.
  int get connections =>
      _apps.values.fold(0, (sum, stats) => sum + stats.connections);

  @override
  void connectionOpened(String app) {
    _of(app).connections++;
    _timer ??= runDetached(
      () => Timer.periodic(interval, (_) => flush().ignore()),
      name: 'pusher metrics flush',
    );
  }

  @override
  void connectionClosed(String app) {
    final stats = _of(app);
    if (stats.connections > 0) {
      stats.connections--;
    }
    if (connections == 0) {
      // One last report with the zero, then quiet until the next client.
      _timer?.cancel().ignore();
      _timer = null;
      flush().ignore();
    }
  }

  @override
  void subscribed(String app, String channel) {
    final channels = _of(app).channels;
    final type = PusherObserver.channelType(channel);
    channels[type] = (channels[type] ?? 0) + 1;
  }

  @override
  void unsubscribed(String app, String channel) {
    final channels = _of(app).channels;
    final type = PusherObserver.channelType(channel);
    final left = (channels[type] ?? 1) - 1;
    if (left <= 0) {
      channels.remove(type);
    } else {
      channels[type] = left;
    }
  }

  @override
  void received(String app) => _of(app).received++;

  @override
  void sent(String app) => _of(app).sent++;

  /// Fan-out samples kept per application between reports: enough for the
  /// percentiles, bounded when publishes come without connections (and so
  /// without reports).
  static const int maxSamples = 1000;

  @override
  void published(String app, Duration took) {
    final samples = _of(app).fanoutMicros;
    if (samples.length < maxSamples) {
      samples.add(took.inMicroseconds);
    }
  }

  @override
  void rejected(String app, String reason) {
    final rejected = _of(app).rejected;
    rejected[reason] = (rejected[reason] ?? 0) + 1;
  }

  /// This isolate's activity since the last [report], by application:
  /// `{connections, channels: {type: n}, received, sent, rejected:
  /// {reason: n}, fanout_p50_ms, fanout_p95_ms, at}`. Counts restart from
  /// zero after each report; connections and channels are the current ones.
  Map<String, Object?> report() {
    final out = <String, Object?>{
      for (final MapEntry(key: app, value: stats) in _apps.entries)
        app: stats.take(),
    };
    _apps.removeWhere(
      (_, stats) => stats.connections == 0 && stats.channels.isEmpty,
    );
    return out;
  }

  /// Sends [report] now.
  Future<void> flush() => _reports.publish(topic, {
    'apps': report(),
    'at': DateTime.now().toUtc().toIso8601String(),
  });

  /// Stops the timer (application shutdown).
  void close() {
    _timer?.cancel().ignore();
    _timer = null;
  }

  /// Every isolate's last report (`{worker: report}`), for Pulse and the
  /// dashboard.
  static Future<Map<String, Object?>> collect(CoordinatorChannel channel) =>
      WorkerReports(channel).collect(topic);
}

final class _AppStats {
  int connections = 0;
  final Map<String, int> channels = {};
  int received = 0;
  int sent = 0;
  final Map<String, int> rejected = {};
  final List<int> fanoutMicros = [];

  Map<String, Object?> take() {
    final fanout = [...fanoutMicros]..sort();
    double? at(double q) => fanout.isEmpty
        ? null
        : fanout[((fanout.length - 1) * q).round()] / 1000;
    final report = <String, Object?>{
      'connections': connections,
      'channels': {...channels},
      'received': received,
      'sent': sent,
      'rejected': {...rejected},
      'fanout_p50_ms': at(0.5),
      'fanout_p95_ms': at(0.95),
    };
    received = 0;
    sent = 0;
    rejected.clear();
    fanoutMicros.clear();
    return report;
  }
}
