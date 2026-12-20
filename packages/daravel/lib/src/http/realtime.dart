import 'dart:async';
import 'dart:collection';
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
/// under its name, or, with [changeKey], when that key does. The key is
/// compared with `==`, so it must be a value compared by value: a string,
/// a number or a record of them, not a map or a list (which `==` compares
/// by identity, so every event would be a change; an assert refuses them).
/// Each frame is encoded once, for every subscriber: the bytes
/// `Response.sse` writes are one unmodifiable buffer shared by every
/// stream. An event named in [throttle] goes out at most once per
/// its period while anyone subscribes: a change within the period waits
/// for its end, and only the latest one is sent. Time is read from
/// [Clock.now]. When the last subscriber leaves, what waits is kept as the
/// state and the throttle starts afresh.
///
/// A publish from inside a subscriber's listener goes out once the
/// current one has reached every subscriber, so all of them see the
/// changes in the same order.
///
/// A subscriber that stops reading (its subscription paused, as
/// `Response.sse` with `maxBufferedBytes: null` does for a client that
/// falls behind) is held one frame per event name, the latest: when it
/// reads on it gets the state, not every change it missed.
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

  /// A throttled change, encoded when it was published, with its key.
  final Map<String, (_EncodedSseEvent, Object?)> _waiting =
      <String, (_EncodedSseEvent, Object?)>{};
  final Map<String, Timer> _timers = <String, Timer>{};
  final Set<_StateSubscriber> _subscribers = <_StateSubscriber>{};
  bool _closed = false;

  /// Work published while a fan-out runs (from a listener), done in order
  /// once it ends.
  final Queue<void Function()> _queue = Queue<void Function()>();
  bool _running = false;

  /// How many streams from [subscribe] are being listened to.
  int get subscribers => _subscribers.length;

  /// The state a new subscriber gets first: the last event sent under each
  /// name.
  List<SseEvent> get snapshot => List<SseEvent>.unmodifiable(_sent.values);

  /// Takes [events] as the current state: each one that changed goes to
  /// every subscriber, now or, if its name is throttled, at the end of its
  /// period. Events have a name (`SseEvent.comment` is refused); a name
  /// given twice keeps the last. The whole batch is checked and encoded
  /// first: one that throws changes nothing.
  void publish(Iterable<SseEvent> events) {
    if (_closed) {
      throw StateError('The state channel is closed.');
    }
    final batch = <String, SseEvent>{};
    for (final event in events) {
      if (_closed) {
        return; // closed while [events] was read: nothing more to change
      }
      final name = event.event;
      if (name == null) {
        throw ArgumentError.value(
          event,
          'events',
          'A state event needs a name, not a comment',
        );
      }
      batch[name] = event;
    }
    // Closed after the last event: _run does nothing.
    final changes = <(String, Object?, _EncodedSseEvent?)>[];
    batch.forEach((name, event) {
      final key = _keyOf(event);
      // Encoded now, once: data changed after publish does not count, and
      // an event that cannot be encoded throws here, not in a timer.
      final frame = _isSent(name, key) ? null : _encode(event, key);
      changes.add((name, key, frame));
    });
    _run(() => _apply(changes, batch));
  }

  bool _isSent(String name, Object? key) =>
      _sent.containsKey(name) && _sentKeys[name] == key;

  /// Does [work] now, or after the fan-out running (when a listener
  /// publishes), in the order it came.
  void _run(void Function() work) {
    _queue.add(work);
    if (_running) {
      return;
    }
    _running = true;
    try {
      while (_queue.isNotEmpty && !_closed) {
        _queue.removeFirst()();
      }
    } finally {
      _running = false;
      if (_closed) {
        _queue.clear();
      }
    }
  }

  void _apply(
    List<(String, Object?, _EncodedSseEvent?)> changes,
    Map<String, SseEvent> events,
  ) {
    final changed = <_EncodedSseEvent>[];
    for (final (name, key, encoded) in changes) {
      if (_isSent(name, key)) {
        // Back to what subscribers have: a waiting change is void.
        _waiting.remove(name);
        _timers.remove(name)?.cancel();
        continue;
      }
      // Unencoded only when it was sent at publish and a change queued
      // before it has changed the state since.
      final frame = encoded ?? _encode(events[name]!, key);
      final period = _throttle[name];
      // Set only while someone subscribes: nothing is throttled otherwise.
      final last = _sentAt[name];
      if (period != null && last != null) {
        var elapsed = Clock.now().difference(last);
        if (elapsed.isNegative) {
          // The clock went back: wait one period at most.
          elapsed = Duration.zero;
        }
        if (elapsed < period) {
          _waiting[name] = (frame, key);
          _timers[name] ??= Timer(
            period - elapsed,
            () => _run(() => _sendWaiting(name)),
          );
          continue;
        }
      }
      changed.add(_record(name, frame, key));
    }
    _fanOut(changed);
  }

  /// The events of this channel: the last frame of each name at once, then
  /// each change. Cancelling it (the client went away) leaves the channel.
  Stream<SseEvent> subscribe() {
    late final _StateSubscriber subscriber;
    final controller = StreamController<SseEvent>(
      // Synchronous: publish hands every frame on without a task per
      // subscriber, and the snapshot comes before any later change.
      sync: true,
      onListen: () {
        if (_closed) {
          unawaited(subscriber.controller.close());
          return;
        }
        _subscribers.add(subscriber);
        _sent.values.forEach(subscriber.controller.add);
      },
      onResume: () => subscriber.resume(),
      onCancel: () => _leave(subscriber),
    );
    subscriber = _StateSubscriber(controller);
    return controller.stream;
  }

  /// Ends every subscriber's stream and stops the throttle; [publish]
  /// throws after.
  Future<void> close() async {
    if (_closed) {
      return;
    }
    _closed = true;
    for (final timer in _timers.values) {
      timer.cancel();
    }
    _timers.clear();
    final subscribers = [..._subscribers];
    _subscribers.clear();
    await Future.wait([
      for (final s in subscribers) (s..handOnHeld()).controller.close(),
    ]);
  }

  Object? _keyOf(SseEvent event) {
    final changeKey = _changeKey;
    if (changeKey == null) {
      return event.encode();
    }
    final key = changeKey(event);
    assert(
      key is! Map && key is! Iterable,
      'changeKey returned a ${key.runtimeType}, which == compares by '
      'identity: return a string, a number or a record.',
    );
    return key;
  }

  _EncodedSseEvent _encode(SseEvent event, Object? key) {
    final text = key is String && _changeKey == null ? key : event.encode();
    return _EncodedSseEvent(event, utf8.encode(text).asUnmodifiableView());
  }

  /// Makes [frame] the state of [name] and returns it, for [_fanOut].
  _EncodedSseEvent _record(String name, _EncodedSseEvent frame, Object? key) {
    _waiting.remove(name);
    _timers.remove(name)?.cancel();
    _sent[name] = frame;
    _sentKeys[name] = key;
    if (_subscribers.isNotEmpty && _throttle.containsKey(name)) {
      _sentAt[name] = Clock.now();
    }
    return frame;
  }

  void _fanOut(List<_EncodedSseEvent> frames) {
    if (frames.isEmpty || _subscribers.isEmpty) {
      return;
    }
    // A copy, once: a subscriber cut off as a slow client leaves during
    // the loop.
    final subscribers = [..._subscribers];
    for (final frame in frames) {
      for (final subscriber in subscribers) {
        if (_closed) {
          return; // a listener closed the channel
        }
        subscriber.add(frame);
      }
    }
  }

  void _sendWaiting(String name) {
    _timers.remove(name);
    final waiting = _waiting.remove(name);
    if (waiting != null && !_closed) {
      final (frame, key) = waiting;
      _fanOut([_record(name, frame, key)]);
    }
  }

  void _leave(_StateSubscriber subscriber) {
    if (!_subscribers.remove(subscriber) || _subscribers.isNotEmpty) {
      return;
    }
    // Nobody listens: what waited is the state, and the throttle restarts.
    for (final timer in _timers.values) {
      timer.cancel();
    }
    _timers.clear();
    _sentAt.clear();
    for (final MapEntry(key: name, value: (frame, key))
        in _waiting.entries.toList()) {
      _record(name, frame, key);
    }
  }
}

/// A stream of a [SseStateChannel]: while its listener has paused it, the
/// latest frame of each event name waits here instead of every frame in
/// the controller.
final class _StateSubscriber {
  _StateSubscriber(this.controller);

  final StreamController<SseEvent> controller;
  final Map<String, _EncodedSseEvent> _held = <String, _EncodedSseEvent>{};

  void add(_EncodedSseEvent frame) {
    if (controller.isClosed) {
      return; // left during a fan-out
    }
    // While something is held, a new frame joins it: sent before what is
    // held, it would be overtaken by an older frame of its name.
    if (!controller.isPaused && _held.isEmpty) {
      controller.add(frame);
      return;
    }
    final name = frame.event!;
    // Removed first: the names come back in the order they last changed.
    _held
      ..remove(name)
      ..[name] = frame;
  }

  /// Hands on what was held once the listener reads on: in a microtask,
  /// since inside `onResume` the controller would queue every frame
  /// rather than see the listener pause again.
  void resume() => scheduleMicrotask(_flush);

  void _flush() {
    while (_held.isNotEmpty && !controller.isPaused && !controller.isClosed) {
      final name = _held.keys.first;
      controller.add(_held.remove(name)!);
    }
  }

  /// Hands on all that is held, paused or not, before the stream ends: a
  /// paused listener gets it, then the end, when it reads on.
  void handOnHeld() {
    if (controller.isClosed) {
      return;
    }
    // A copy: each frame goes to the listener as it is added.
    final frames = [..._held.values];
    _held.clear();
    frames.forEach(controller.add);
  }
}

/// An event of a [SseStateChannel] with its frame encoded once, which
/// `sseStream` writes as it is: [bytes] are unmodifiable and shared by
/// every stream.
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
        // Not while a response without a byte limit is paused: nothing
        // would count the heartbeats piling up behind it, and what it
        // still has to send keeps the connection busy anyway.
        if (maxBufferedBytes != null || !controller.isPaused) {
          send(const SseEvent.comment('keep-alive'));
        }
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
