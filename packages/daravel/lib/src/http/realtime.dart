import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../foundation/clock.dart';
import '../foundation/container.dart';
import '../foundation/drain.dart';
import 'request.dart';
import 'response.dart';

/// One server-sent event (Laravel's `StreamedEvent`): [event] defaults to
/// `update` as in Laravel's `response()->eventStream()`; [data] that is not
/// a string or number is sent as JSON.
final class SseEvent {
  /// An event carrying [data], named [event] (`update`), with an optional
  /// [id] and reconnection delay.
  const SseEvent(this.data, {this.event = 'update', this.id, this.retry})
    : comment = null;

  /// A comment line (`: text`), which clients ignore (a heartbeat).
  const SseEvent.comment(String text)
    : comment = text,
      data = null,
      event = null,
      id = null,
      retry = null;

  /// The event data: a string or number as written, anything else as JSON.
  final Object? data;

  /// The event name (`event:`), `update` by default.
  final String? event;

  /// Sent as `id:`; the browser returns it as `Last-Event-ID` when it
  /// reconnects (`request.header('last-event-id')`).
  final String? id;

  /// Asks the client to wait this long before reconnecting.
  final Duration? retry;

  /// The text of a comment frame, or null for an event.
  final String? comment;

  /// The frame on the wire. A multi-line value becomes one `data:` line per
  /// line (the EventSource format; Laravel writes them on one line).
  String encode() {
    final lines = StringBuffer();
    final text = comment;
    if (text != null) {
      for (final line in const LineSplitter().convert(text)) {
        lines.write(': $line\n');
      }
      return '${lines.isEmpty ? ':\n' : lines}\n';
    }
    if (event case final String name) {
      lines.write('event: ${name.replaceAll(RegExp('[\r\n]'), '')}\n');
    }
    if (id case final String value) {
      lines.write('id: ${value.replaceAll(RegExp('[\r\n]'), '')}\n');
    }
    if (retry case final Duration wait) {
      lines.write('retry: ${wait.inMilliseconds}\n');
    }
    final payload = switch (data) {
      final String text => text,
      final num number => '$number',
      final other => Response.encodeJson(other),
    };
    for (final line in payload.split(RegExp(r'\r\n|\r|\n'))) {
      lines.write('data: $line\n');
    }
    return '$lines\n';
  }
}

/// The latest state of a live view, for its server-sent event streams
/// (#457): a leaderboard, a dashboard, a game session.
///
/// Publish the whole state as often as it is computed; each subscriber
/// gets, at once, the last frame of each event name, then only the events
/// whose frame changed:
///
/// ```dart
/// final session = SseStateChannel(
///   throttle: {'leaderboard': const Duration(seconds: 10)},
/// );
///
/// // Every tick, the whole state:
/// session.publish([
///   SseEvent(leaderboardHtml, event: 'leaderboard'),
///   SseEvent({'phase': phase}, event: 'state'),
/// ]);
///
/// router.get('/sessions/42/events', (request) =>
///     Response.sse(session.subscribe(), endStreamWith: null));
/// ```
///
/// An event is a change when its frame differs from the last one sent
/// under its name, or, with [changeKey], when that key does (compared with
/// `==`: a string or a record, not a map). Each frame is encoded once, for
/// every subscriber. An event named in [throttle] goes out at most once per
/// its period while anyone subscribes: a change within the period waits
/// for its end, and only the latest one is sent. Time is read from
/// [Clock.now]. When the last subscriber leaves, what waits is kept as the
/// state and the throttle starts afresh.
///
/// A channel lives in one isolate. With several isolates, publish the state
/// through `Broadcast` and keep one channel per isolate fed from one
/// subscription (the guide's "State channels").
final class SseStateChannel {
  /// A channel that sends the events named in [throttle] at most once per
  /// their period, and compares events by [changeKey] if given, by their
  /// frame otherwise.
  SseStateChannel({
    Map<String, Duration> throttle = const <String, Duration>{},
    this._changeKey,
  }) : _throttle = Map<String, Duration>.of(throttle);

  final Map<String, Duration> _throttle;
  final Object? Function(SseEvent event)? _changeKey;

  /// The last frame sent per event name, in the order the names first
  /// came: what a new subscriber gets first.
  final Map<String, _EncodedSseEvent> _sent = <String, _EncodedSseEvent>{};
  final Map<String, Object?> _sentKeys = <String, Object?>{};
  final Map<String, DateTime> _sentAt = <String, DateTime>{};
  final Map<String, SseEvent> _waiting = <String, SseEvent>{};
  final Map<String, Timer> _timers = <String, Timer>{};
  final Set<StreamController<SseEvent>> _subscribers =
      <StreamController<SseEvent>>{};
  bool _closed = false;

  /// How many streams from [subscribe] are being listened to.
  int get subscribers => _subscribers.length;

  /// The state a new subscriber gets first: the last event sent under each
  /// name.
  List<SseEvent> get snapshot => List<SseEvent>.unmodifiable(_sent.values);

  /// Takes [events] as the current state: each one that changed goes to
  /// every subscriber, now or, if its name is throttled, at the end of its
  /// period. Events have a name (`SseEvent.comment` is refused); a name
  /// given twice keeps the last.
  void publish(Iterable<SseEvent> events) {
    if (_closed) {
      throw StateError('The state channel is closed.');
    }
    for (final event in events) {
      final name = event.event;
      if (name == null) {
        throw ArgumentError.value(
          event,
          'events',
          'A state event needs a name, not a comment',
        );
      }
      final key = _keyOf(event);
      if (_sent.containsKey(name) && _sentKeys[name] == key) {
        // Back to what subscribers have: a waiting change is void.
        _waiting.remove(name);
        _timers.remove(name)?.cancel();
        continue;
      }
      final period = _throttle[name];
      // Set only while someone subscribes: nothing is throttled otherwise.
      final last = _sentAt[name];
      if (period != null && last != null) {
        final elapsed = Clock.now().difference(last);
        if (elapsed < period) {
          _waiting[name] = event;
          _timers[name] ??= Timer(period - elapsed, () => _sendWaiting(name));
          continue;
        }
      }
      _send(name, event, key);
    }
  }

  /// The events of this channel: the last frame of each name at once, then
  /// each change. Cancelling it (the client went away) leaves the channel.
  Stream<SseEvent> subscribe() {
    late final StreamController<SseEvent> controller;
    controller = StreamController<SseEvent>(
      // Synchronous: publish hands every frame on without a task per
      // subscriber, and the snapshot comes before any later change.
      sync: true,
      onListen: () {
        if (_closed) {
          unawaited(controller.close());
          return;
        }
        _subscribers.add(controller);
        _sent.values.forEach(controller.add);
      },
      onCancel: () => _leave(controller),
    );
    return controller.stream;
  }

  /// Ends every subscriber's stream and stops the throttle; [publish]
  /// throws after.
  Future<void> close() async {
    _closed = true;
    for (final timer in _timers.values) {
      timer.cancel();
    }
    _timers.clear();
    final subscribers = [..._subscribers];
    _subscribers.clear();
    await Future.wait([for (final s in subscribers) s.close()]);
  }

  Object? _keyOf(SseEvent event) {
    final changeKey = _changeKey;
    return changeKey == null ? event.encode() : changeKey(event);
  }

  void _send(String name, SseEvent event, Object? key) {
    _waiting.remove(name);
    _timers.remove(name)?.cancel();
    final text = key is String && _changeKey == null ? key : event.encode();
    final frame = _EncodedSseEvent(event, utf8.encode(text));
    _sent[name] = frame;
    _sentKeys[name] = key;
    if (_subscribers.isEmpty) {
      return;
    }
    if (_throttle.containsKey(name)) {
      _sentAt[name] = Clock.now();
    }
    // A copy: a subscriber cut off as a slow client leaves during the loop.
    for (final subscriber in [..._subscribers]) {
      subscriber.add(frame);
    }
  }

  void _sendWaiting(String name) {
    _timers.remove(name);
    final event = _waiting.remove(name);
    if (event != null && !_closed) {
      _send(name, event, _keyOf(event));
    }
  }

  void _leave(StreamController<SseEvent> subscriber) {
    if (!_subscribers.remove(subscriber) || _subscribers.isNotEmpty) {
      return;
    }
    // Nobody listens: what waited is the state, and the throttle restarts.
    for (final timer in _timers.values) {
      timer.cancel();
    }
    _timers.clear();
    _sentAt.clear();
    for (final entry in _waiting.entries.toList()) {
      _send(entry.key, entry.value, _keyOf(entry.value));
    }
  }
}

/// An event of a [SseStateChannel] with its frame encoded once, which
/// `sseStream` writes as it is.
final class _EncodedSseEvent extends SseEvent {
  _EncodedSseEvent(SseEvent source, this.bytes)
    : super(
        source.data,
        event: source.event,
        id: source.id,
        retry: source.retry,
      );

  final List<int> bytes;
}

/// Counts realtime clients the server disconnected for reading too slowly
/// (`realtime_slow_clients_total`, by transport): WebSockets with more than
/// their route's `maxBufferedBytes` waiting to be sent, and server-sent
/// event streams with more than `Response.sse`'s.
final class SlowClients {
  /// A counter that also tells [onSlowClient] (the application's metrics).
  SlowClients({this.onSlowClient});

  /// The transport of a WebSocket.
  static const String webSocket = 'websocket';

  /// The transport of a server-sent event stream.
  static const String sse = 'sse';

  /// Called with the transport of each slow client.
  final void Function(String transport)? onSlowClient;

  final Map<String, int> _counts = <String, int>{};

  /// Slow clients of [transport] disconnected so far by this isolate.
  int count(String transport) => _counts[transport] ?? 0;

  /// Counts one slow client of [transport].
  void record(String transport) {
    _counts[transport] = count(transport) + 1;
    onSlowClient?.call(transport);
  }
}

/// The body of `Response.sse`: [events] (each an [SseEvent] or a value sent
/// as an `update` event), a heartbeat comment every [heartbeat] while idle,
/// then [endStreamWith] (Laravel's `</stream>`, `null` for none). Ends early
/// when the application starts draining; cancelling (the client went away)
/// cancels [events].
///
/// [events] is read as fast as it produces; what the client has not taken
/// yet is counted, and past [maxBufferedBytes] the stream ends with a
/// `retry:` line instead of `endStreamWith`, so `EventSource` reconnects,
/// and [events] is cancelled. A paused source would queue its events in
/// memory instead, unbounded and unseen. With [maxBufferedBytes] null the
/// source is paused while the client is behind (a generator that honours
/// pause, with nothing queued behind it).
Stream<List<int>> sseStream(
  Stream<Object?> events, {
  Object? endStreamWith = '</stream>',
  Duration? heartbeat = const Duration(seconds: 15),
  int? maxBufferedBytes = Response.defaultSseMaxBufferedBytes,
}) {
  late final StreamController<List<int>> controller;
  StreamSubscription<Object?>? subscription;
  Timer? timer;
  var closed = false;
  // Bytes handed to the controller that the response has not taken yet.
  var queued = 0;
  void Function()? stopDraining;

  void stopListening() {
    closed = true;
    timer?.cancel();
    stopDraining?.call();
    stopDraining = null;
  }

  void writeBytes(List<int> bytes) {
    queued += bytes.length;
    controller.add(bytes);
  }

  void write(String frame) => writeBytes(utf8.encode(frame));

  void slowClient() {
    stopListening();
    // After what is queued: EventSource comes back in a second.
    write('retry: ${_slowClientRetry.inMilliseconds}\n\n');
    final source = subscription;
    subscription = null;
    unawaited(source?.cancel());
    unawaited(controller.close());
    try {
      Container.current.tryMake<SlowClients>()?.record(SlowClients.sse);
    } on StateError {
      // No container: nothing counts slow clients.
    }
  }

  void send(SseEvent event) {
    if (closed) {
      return;
    }
    if (event is _EncodedSseEvent) {
      // A state channel's frame, encoded once for every subscriber.
      writeBytes(event.bytes);
    } else {
      write(event.encode());
    }
    final limit = maxBufferedBytes;
    if (limit != null && queued > limit) {
      slowClient();
    }
  }

  Future<void> finish() async {
    if (closed) {
      return;
    }
    if (endStreamWith != null) {
      send(endStreamWith is SseEvent ? endStreamWith : SseEvent(endStreamWith));
      if (closed) {
        return; // that last event made it a slow client
      }
    }
    stopListening();
    await subscription?.cancel();
    await controller.close();
  }

  void beat() {
    timer?.cancel();
    final every = heartbeat;
    if (every != null && !closed) {
      timer = Timer(every, () {
        send(const SseEvent.comment('keep-alive'));
        beat();
      });
    }
  }

  DrainSignal? drain;
  try {
    drain = Container.current.tryMake<DrainSignal>();
  } on StateError {
    drain = null;
  }

  controller = StreamController<List<int>>(
    onListen: () {
      // dart:io sends the headers with the first bytes: an empty comment
      // opens the stream at once (EventSource fires `open`).
      send(const SseEvent.comment(''));
      subscription = events.listen(
        (item) {
          send(item is SseEvent ? item : SseEvent(item));
          beat();
        },
        onError: (Object error, StackTrace stackTrace) =>
            controller.addError(error, stackTrace),
        onDone: finish,
      );
      beat();
      // Removed when the stream ends: a listener on DrainSignal.future
      // would hold this stream until shutdown.
      stopDraining = drain?.onDrain(() {
        // A reconnect delay of 1 to 5 s, random, before the end: the
        // clients of a server shutting down do not all come back at once.
        if (!closed) {
          write('retry: ${1000 + _drainRandom.nextInt(4001)}\n\n');
        }
        unawaited(finish());
      });
    },
    onPause: maxBufferedBytes == null ? () => subscription?.pause() : null,
    onResume: maxBufferedBytes == null ? () => subscription?.resume() : null,
    onCancel: () async {
      // The client disconnected.
      stopListening();
      await subscription?.cancel();
    },
  );
  return controller.stream.map((chunk) {
    // The response took it: no longer waiting.
    queued -= chunk.length;
    return chunk;
  });
}

/// How long `EventSource` waits before reconnecting after the server ended
/// its stream for reading too slowly.
const Duration _slowClientRetry = Duration(seconds: 1);

final Random _drainRandom = Random();

/// Handles an upgraded connection (`router.ws`).
typedef WebSocketHandler = FutureOr<void> Function(
  WebSocket socket,
  Request request,
);

/// Whether [request] asks to switch to the WebSocket protocol: GET over
/// HTTP/1.1, one `Upgrade: websocket` value, and an `upgrade` token in any
/// `Connection` line. Handshake keys and versions are checked separately.
bool isWebSocketUpgrade(Request request) {
  if (request.originalMethod != 'GET' || request.protocolVersion != '1.1') {
    return false;
  }
  final upgrade = request.headers.all('upgrade');
  return upgrade.length == 1 &&
      upgrade.single.toLowerCase() == 'websocket' &&
      request.headers
          .all('connection')
          .any(
            (line) => line
                .split(',')
                .any((token) => token.trim().toLowerCase() == 'upgrade'),
          );
}
