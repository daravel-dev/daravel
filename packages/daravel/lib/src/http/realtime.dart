import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../foundation/clock.dart';
import '../foundation/container.dart';
import '../foundation/drain.dart';
import 'request.dart';
import 'response.dart';
import 'sse_body.dart';
import 'transport_handshake.dart';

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
/// changes in the same order. Past 1,000 publishes in a row (a
/// listener that always publishes again, on what is published, on the
/// snapshot or on what was held for it), the rest go out in a later
/// event-loop turn, so other work can run. A publish of a name that
/// waits joins what waits from there on into one batch, the latest change
/// of each name: subscribers may skip states in between but, once all of a
/// batch went out, never have one that was not, and at most a batch per
/// name waits, however long a listener goes on.
///
/// What subscribers and [snapshot] get is the data as it was published:
/// a string or a number as it is, anything else as its JSON, decoded and
/// unmodifiable.
///
/// A subscriber that stops reading (its subscription paused, as
/// `Response.sse` with `maxBufferedBytes: null` does for a client that
/// falls behind) is held one frame per event name, the latest: when it
/// reads on it gets the state, not every change it missed.
///
/// A stream carries one event after the other, so a client that shows each
/// as it comes shows a part of a batch until the last event of it is there.
/// For what was held, and for the snapshot, that part can be a state that
/// never was: the frames come in the order their names last changed (in the
/// snapshot, first came), each the newest of its name, and only once all of
/// them went out does the client have the state of the channel. What must
/// never be seen apart belongs in one event.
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

  /// A throttled change, encoded when it was published, with its key and
  /// the mark of the timer that sends it: later changes of the name take
  /// its place under the same mark until it is sent or void.
  final Map<String, (_EncodedSseEvent, Object?, Object)> _waiting =
      <String, (_EncodedSseEvent, Object?, Object)>{};
  final Map<String, Timer> _timers = <String, Timer>{};
  final Set<_StateSubscriber> _subscribers = <_StateSubscriber>{};

  /// [close] was called: a publish from outside throws, one from a
  /// listener is dropped.
  bool _closing = false;

  /// The streams have ended.
  bool _closed = false;
  Completer<void>? _closeDone;

  /// Work published while a fan-out runs (from a listener) or a cut drain
  /// waits, done in order once it ends.
  final Queue<_Queued> _queue = Queue<_Queued>();

  /// The queued batch that holds the change waiting for each name (see
  /// [_coalesce]).
  final Map<String, _Queued> _queuedBy = <String, _Queued>{};

  /// Numbers the batches queued, in order.
  int _queuedCount = 0;
  bool _running = false;

  /// A drain cut at [_drainLimit] goes on in a later event-loop turn.
  bool _scheduled = false;

  /// How much work was done since the channel last let the event loop turn,
  /// over all drains (see [_handOnSoon]).
  int _inARow = 0;

  /// The most publishes done in one go before the rest wait for a later
  /// event-loop turn.
  static const int _drainLimit = 1000;

  /// How many streams from [subscribe] are being listened to.
  int get subscribers => _subscribers.length;

  /// How much work waits behind the fan-out running or a cut drain.
  @visibleForTesting
  int get queued => _queue.length;

  /// The state a new subscriber gets first: the last event sent under each
  /// name.
  List<SseEvent> get snapshot => List<SseEvent>.unmodifiable(_sent.values);

  /// Takes [events] as the current state: each one that changed goes to
  /// every subscriber, now or, if its name is throttled, at the end of its
  /// period. Events have a name (`SseEvent.comment` is refused); a name
  /// given twice keeps the last. The whole batch is checked and encoded
  /// here, even when it goes out after the publish running: one that
  /// throws, to this caller, changes nothing. One with a change that has to
  /// wait for its throttle throws where the zone cannot make a timer: sent
  /// now, it would break the throttle. A batch that waits and is
  /// joined with others (see the class) is applied as one: a `changeKey`
  /// whose `==` throws then fails every change joined with it. The error of
  /// a batch that waited goes to the zone it was published in.
  void publish(Iterable<SseEvent> events) {
    if (_closing) {
      if (_running && !_closed) {
        return; // a listener's, while the channel closes: dropped
      }
      throw StateError('The state channel is closed.');
    }
    final batch = <String, SseEvent>{};
    for (final event in events) {
      if (_closing) {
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
    final changes = <_Change>[];
    for (final MapEntry(key: name, value: event) in batch.entries) {
      if (_closing) {
        return; // closed by the Iterable, or by a changeKey
      }
      // Encoded now, once: data changed after publish does not count, and
      // an event that cannot be encoded throws here, not in a timer or in
      // the drain of another publish.
      changes.add(_prepare(name, event));
    }
    if (_scheduled) {
      // Queued behind a drain that a changeKey's publish started and that
      // was cut (one already running had every event encoded): what was
      // left unencoded as unchanged may be a change by the time it runs.
      // Encoded now, so the data is taken as it is now, and an event that
      // cannot be encoded throws to this caller, with nothing queued.
      for (var i = 0; i < changes.length; i++) {
        changes[i] = changes[i].encoded();
      }
    }
    _run(_Queued.batch(this, changes));
  }

  bool _isSent(String name, Object? key) =>
      _sent.containsKey(name) && _sentKeys[name] == key;

  /// Does [work] now, or after the fan-out running (when a listener
  /// publishes) or a drain cut at [_drainLimit], in the order it came. An
  /// error of [work] is thrown to this caller when [work] runs now; one of
  /// another caller's work goes to the zone that queued it, and the rest
  /// still runs.
  void _run(_Queued work) {
    if (_running || _scheduled) {
      _coalesce(work);
      return;
    }
    _queue.add(work);
    _drain(work);
  }

  /// Queues [work], keeping what waits to at most one batch per name:
  /// subscribers get the state, not every step to it, so a listener that
  /// publishes again on each event holds at most a batch per name waiting,
  /// however long it goes on.
  ///
  /// A batch that shares a name with one waiting is not split, which would
  /// show states that never were: the first batch it shares a name with,
  /// every batch after that one and [work] become one batch at the end of
  /// the queue, the latest change of each name in it. Subscribers then
  /// skip the states in between, but see none out of order: the batches
  /// before that one have no name in common with the ones after, and go
  /// first as they did. The batches waiting share no name, so there are
  /// never more than names. A throttled change waiting to be sent among
  /// them goes before the batch (throttled names keep their own time).
  void _coalesce(_Queued work) {
    work.number = _queuedCount++;
    _Queued? first;
    for (final change in work.changes) {
      final waiting = _queuedBy[change.name];
      if (waiting != null && (first == null || waiting.number < first.number)) {
        first = waiting;
      }
    }
    if (first == null) {
      _queue.add(work);
      for (final change in work.changes) {
        _queuedBy[change.name] = work;
      }
      return;
    }
    final after = <_Queued>[];
    while (true) {
      final last = _queue.removeLast();
      after.add(last);
      if (identical(last, first)) {
        break;
      }
    }
    final changes = <String, _Change>{};
    for (final queued in after.reversed) {
      if (queued.isBatch) {
        for (final change in queued.changes) {
          changes[change.name] = change;
        }
      } else {
        _queue.add(queued); // a throttled change or held frames, as it was
      }
    }
    for (final change in work.changes) {
      changes[change.name] = change;
    }
    final merged = _Queued.batch(this, changes.values.toList())
      ..number = work.number;
    _queue.add(merged);
    for (final name in changes.keys) {
      _queuedBy[name] = merged;
    }
  }

  void _drain([_Queued? own]) {
    _running = true;
    (Object, StackTrace)? failed;
    try {
      for (var done = 0; _queue.isNotEmpty && !_closed; done++) {
        // Closing, the drain is not cut: no work is queued any more.
        if (done == _drainLimit && !_closing) {
          _scheduled = true;
          _nextTurn(() {
            _scheduled = false;
            if (!_running) {
              _drain();
            }
          });
          break;
        }
        _inARow++;
        final next = _queue.removeFirst();
        for (final change in next.changes) {
          // Running: a change published from now on waits after it.
          if (identical(_queuedBy[change.name], next)) {
            _queuedBy.remove(change.name);
          }
        }
        try {
          next.run();
        } on Object catch (error, stackTrace) {
          if (identical(next, own)) {
            failed = (error, stackTrace);
          } else {
            next.zone.handleUncaughtError(error, stackTrace);
          }
        }
      }
    } finally {
      _running = false;
      if (_closing && !_closed) {
        _endStreams();
      }
    }
    if (failed case (final error, final stackTrace)) {
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  void _apply(_Queued work) {
    final changes = work.changes;
    // First what can throw (a key's ==, a frame encoded late, a timer that
    // the zone does not make), for every event: a batch that throws records
    // none of them, so the snapshot never holds what subscribers were not
    // sent. Its names are distinct, so no event here changes what another
    // one is compared with.
    final frames = <_EncodedSseEvent?>[];
    for (final change in changes) {
      // Each in the zone it was published in, which gets the error: a batch
      // may be joined from several.
      work.zone = change.zone;
      frames.add(
        change.zone.run(
          () => _isSent(change.name, change.key) ? null : change.frame(),
        ),
      );
    }
    // The throttled changes that wait, with the mark of their timer.
    final marks = <String, Object>{};
    final made = <String, Timer>{};
    try {
      for (final (i, _Change(:name, :zone)) in changes.indexed) {
        final left = frames[i] == null ? null : _throttled(name);
        if (left == null) {
          continue;
        }
        final mark = marks[name] = _waiting[name]?.$3 ?? Object();
        // Closing, a change within its period is dropped: no timer for it.
        if (!_closing && !_timers.containsKey(name)) {
          work.zone = zone;
          made[name] = zone.run(
            () => Timer(
              left,
              () => _run(_Queued(() => _sendWaiting(name, mark))),
            ),
          );
        }
      }
    } on Object {
      for (final timer in made.values) {
        timer.cancel();
      }
      rethrow;
    }
    _timers.addAll(made);
    final changed = <_EncodedSseEvent>[];
    for (final (i, change) in changes.indexed) {
      final _Change(:name, :key) = change;
      final frame = frames[i];
      if (frame == null) {
        // Back to what subscribers have: a waiting change is void.
        _waiting.remove(name);
        _timers.remove(name)?.cancel();
        continue;
      }
      if (marks[name] case final mark?) {
        _waiting[name] = (frame, key, mark);
        continue;
      }
      changed.add(_record(name, frame, key));
    }
    _fanOut(changed);
  }

  /// How long a change of [name] has to wait for the end of its period, or
  /// null when it goes out now.
  Duration? _throttled(String name) {
    final period = _throttle[name];
    // Set only while someone subscribes: nothing is throttled otherwise.
    final last = _sentAt[name];
    if (period == null || last == null) {
      return null;
    }
    var elapsed = Clock.now().difference(last);
    if (elapsed.isNegative) {
      // The clock went back: wait one period at most.
      elapsed = Duration.zero;
    }
    return elapsed < period ? period - elapsed : null;
  }

  /// The events of this channel: the last frame of each name at once, then
  /// each change. Cancelling it (the client went away) leaves the channel.
  Stream<SseEvent> subscribe() {
    late final _StateSubscriber subscriber;
    final controller = StreamController<SseEvent>(
      // Synchronous: publish hands every frame on without a task per
      // subscriber.
      sync: true,
      onListen: () {
        if (_closed) {
          unawaited(subscriber.controller.close());
          return;
        }
        _subscribers.add(subscriber);
        // Held, not added: in the controller the frames would go out in
        // tasks of its own, outside the drain, and a listener that pauses
        // would have them there beside a later one of the same name.
        _sent.values.forEach(subscriber.hold);
        subscriber.snapshotWaits = subscriber.holds;
        _handOnSoon(subscriber);
      },
      onResume: () => _handOnSoon(subscriber),
      onCancel: () => _leave(subscriber),
    );
    subscriber = _StateSubscriber(controller);
    return controller.stream;
  }

  /// Hands on what is held for [subscriber], who listens now or reads on:
  /// in a microtask, since inside `onListen` and `onResume` the controller
  /// would queue every frame rather than see the listener pause again.
  ///
  /// It is work of the queue as a publish is, so what the listener publishes
  /// meanwhile waits behind it and counts for [_drainLimit]. A listener that
  /// is paused when it publishes (`await for` pauses while its body waits)
  /// begins a drain for each event instead, one microtask after the other:
  /// once that many were done, this waits for a later event-loop turn.
  void _handOnSoon(_StateSubscriber subscriber) {
    if (subscriber.handingOn || !subscriber.holds) {
      return;
    }
    subscriber.handingOn = true;
    void handOn() {
      subscriber.handingOn = false;
      if (!_closed) {
        _run(_Queued(subscriber.handOn));
      }
    }

    if (_inARow < _drainLimit) {
      scheduleMicrotask(handOn);
      return;
    }
    _inARow = 0;
    _nextTurn(handOn);
  }

  /// Runs [work] in a later event-loop turn. Others wait for it, whose
  /// publish has returned: where the current zone cannot make a timer, the
  /// root zone does, rather than that nothing is delivered any more.
  static void _nextTurn(void Function() work) {
    try {
      Timer.run(work);
    } on Object {
      Zone.root.run(() => Timer.run(work));
    }
  }

  /// Ends every subscriber's stream and stops the throttle; [publish]
  /// throws once it is called.
  ///
  /// A publish that returned before is not lost: what waits behind the
  /// fan-out running or a drain cut at 1,000 publishes goes out first, in
  /// order, as the latest of each name (at most a batch per name waits). A
  /// throttled change whose period has ended and that waits to be sent
  /// goes out with them; one still within its period is dropped, and so is
  /// a listener's publish while they go out. Called from a listener, it lets
  /// the fan-out under way reach every subscriber, then does the same once
  /// the listener returns.
  Future<void> close() {
    if (_closeDone case final done?) {
      return done.future;
    }
    final done = _closeDone = Completer<void>();
    _closing = true;
    _stopTimers();
    // A busy isolate runs a timer late: the period may be over all the same.
    for (final MapEntry(key: name, value: (_, _, mark)) in _waiting.entries) {
      if (_throttled(name) == null) {
        _queue.add(_Queued(() => _sendWaiting(name, mark)));
      }
    }
    if (!_running) {
      _drain();
    }
    return done.future;
  }

  void _stopTimers() {
    for (final timer in _timers.values) {
      timer.cancel();
    }
    _timers.clear();
  }

  void _endStreams() {
    _closed = true;
    _stopTimers();
    _queue.clear();
    _queuedBy.clear();
    final subscribers = [..._subscribers];
    _subscribers.clear();
    // Completed with no error, never with one: every caller of [close]
    // awaits it, each in its own zone, where an error of another zone
    // would never arrive. A stream that fails to close is reported here.
    final done = _closeDone!;
    Future.wait([
      for (final s in subscribers) (s..handOnAll()).controller.close(),
    ]).then(
      (_) => done.complete(),
      onError: (Object error, StackTrace stack) {
        done.complete();
        Zone.current.handleUncaughtError(error, stack);
      },
    );
  }

  /// [event] encoded, with its key.
  _Change _prepare(String name, SseEvent event) {
    final changeKey = _changeKey;
    if (changeKey == null) {
      final encoded = _Change.encode(name, event);
      return _Change(name, encoded.$1, event, encoded);
    }
    final key = changeKey(event);
    assert(
      key is! Map && key is! Iterable,
      'changeKey returned a ${key.runtimeType}, which == compares by '
      'identity: return a string, a number or a record.',
    );
    // Unchanged with nothing queued before it: applied at once, it goes
    // nowhere, so it is not encoded.
    if (!_running && !_scheduled && _isSent(name, key)) {
      return _Change(name, key, event, null);
    }
    return _Change(name, key, event, _Change.encode(name, event));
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
    // Set when this is the fan-out of a publish that close delivers.
    for (final frame in frames) {
      for (final subscriber in subscribers) {
        if (_closed) {
          return; // a listener closed the channel
        }
        subscriber.add(frame);
      }
    }
  }

  /// Sends the change of [name] that waits for the timer of [mark]. One
  /// that waits under another mark has a timer of its own: this one came
  /// late, after its change was sent or void.
  void _sendWaiting(String name, Object mark) {
    if (_waiting[name] case (final frame, final key, final own)
        when identical(own, mark) && !_closed) {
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
    for (final MapEntry(key: name, value: (frame, key, _))
        in _waiting.entries.toList()) {
      _record(name, frame, key);
    }
  }
}

/// Work of a [SseStateChannel] waiting in its queue: a batch of changes
/// to apply, a throttled change to send, or what is held for a subscriber
/// to hand on.
final class _Queued {
  _Queued(this.run) : changes = const <_Change>[], isBatch = false;

  /// [changes] applied by [channel].
  _Queued.batch(SseStateChannel channel, this.changes) : isBatch = true {
    run = () => channel._apply(this);
  }

  late final void Function() run;

  /// The zone its error goes to when another caller's drain does it.
  Zone zone = Zone.current;
  final List<_Change> changes;

  /// A batch of changes, not one of the other two.
  final bool isBatch;

  /// Its place in the order work was queued.
  int number = 0;
}

/// An event of a publish, encoded: its frame is made only when it is a
/// change.
final class _Change {
  _Change(this.name, this.key, this._event, this._encoded);

  final String name;
  final Object? key;
  final SseEvent _event;

  /// The zone it was published in.
  final Zone zone = Zone.current;

  /// The frame's text and the data's JSON (null for a string or a
  /// number), or null for an event left unencoded as unchanged.
  final (String, String?)? _encoded;

  /// [event]'s frame as `SseEvent.encode` writes it, and its data's JSON
  /// (one line), from which the data subscribers get is decoded.
  static (String, String?) encode(String name, SseEvent event) {
    final data = event.data;
    if (data is String || data is num) {
      return (event.encode(), null);
    }
    final json = Response.encodeJson(data);
    final frame = SseEvent(json, event: name, id: event.id, retry: event.retry);
    return (frame.encode(), json);
  }

  /// This change with its frame encoded.
  _Change encoded() => _encoded == null
      ? _Change(name, key, _event, encode(name, _event))
      : this;

  _EncodedSseEvent frame() {
    // Unencoded and changed only when a changeKey or a toJson published
    // while this batch was prepared, and ran to its end: this batch then
    // runs before publish returns.
    final (text, json) = _encoded ?? encode(name, _event);
    return _EncodedSseEvent(
      json == null ? _event.data : _frozen(jsonDecode(json)),
      event: name,
      id: _event.id,
      retry: _event.retry,
      bytes: utf8.encode(text).asUnmodifiableView(),
    );
  }

  static Object? _frozen(Object? value) => switch (value) {
    final Map<String, Object?> map => Map<String, Object?>.unmodifiable({
      for (final MapEntry(:key, :value) in map.entries) key: _frozen(value),
    }),
    final List<Object?> list => List<Object?>.unmodifiable([
      for (final item in list) _frozen(item),
    ]),
    _ => value,
  };
}

/// A stream of a [SseStateChannel]: while its listener has paused it, and
/// before it got the snapshot, the latest frame of each event name waits
/// here instead of every frame in the controller.
final class _StateSubscriber {
  _StateSubscriber(this.controller);

  final StreamController<SseEvent> controller;
  final Map<String, _EncodedSseEvent> _held = <String, _EncodedSseEvent>{};

  /// [handOn] is on its way.
  bool handingOn = false;

  /// What is held is the snapshot, which nothing was handed on of yet.
  bool snapshotWaits = false;

  bool get holds => _held.isNotEmpty;

  void add(_EncodedSseEvent frame) {
    if (controller.isClosed) {
      return; // left during a fan-out
    }
    if (snapshotWaits && !controller.isPaused) {
      handOn(); // published right after `listen`: the snapshot goes first
    }
    // While something is held, a new frame joins it: sent before what is
    // held, it would be overtaken by an older frame of its name.
    if (!controller.isPaused && _held.isEmpty) {
      controller.add(frame);
      return;
    }
    hold(frame);
  }

  void hold(_EncodedSseEvent frame) {
    final name = frame.event!;
    // Removed first: the names come back in the order they last changed.
    _held
      ..remove(name)
      ..[name] = frame;
  }

  /// Hands on what is held, until the listener pauses again.
  void handOn() {
    snapshotWaits = false;
    while (_held.isNotEmpty && !controller.isPaused && !controller.isClosed) {
      final name = _held.keys.first;
      controller.add(_held.remove(name)!);
    }
  }

  /// Hands on all that is held, paused or not, before the stream ends: a
  /// paused listener gets it, then the end, when it reads on.
  void handOnAll() {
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
  _EncodedSseEvent(
    super.data, {
    required String super.event,
    super.id,
    super.retry,
    required this.bytes,
  });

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
/// yet is counted, and a client that stays more than [maxBufferedBytes]
/// behind is slow: the stream ends with a `retry:` line instead of
/// `endStreamWith`, so `EventSource` reconnects, and [events] is cancelled.
/// It stays behind when what waits does not become less for a quarter of a
/// second. Much for a moment (one event larger than the limit, or several
/// at once) is no slow client: a write may end late, on a slow network and
/// always on Windows, and until then the response takes nothing, so what
/// waits becomes less by a whole event at a time. Past four times the limit
/// the stream ends at once, which bounds the memory. What waits for a client
/// that is cut off is dropped: it gets the rest of the event it is taking,
/// then the `retry:` line. A paused source would queue its events there
/// instead, unbounded and unseen. With [maxBufferedBytes] null the source is
/// paused while the client is behind (a generator that honours pause, with
/// nothing queued behind it).
Stream<List<int>> sseStream(
  Stream<Object?> events, {
  Object? endStreamWith = '</stream>',
  Duration? heartbeat = const Duration(seconds: 15),
  int? maxBufferedBytes = Response.defaultSseMaxBufferedBytes,
}) {
  late final StreamController<List<int>> controller;
  late final SseBody body;
  StreamSubscription<Object?>? subscription;
  Timer? timer;
  var closed = false;
  // The chunks the response has not taken yet, and between them the errors of
  // the source (an [AsyncError]). They wait here and not in the controller,
  // which would keep them for a client that is cut off.
  final waiting = ListQueue<Object>();
  // The bytes of them.
  var queued = 0;
  // What is left of a large chunk that the response is taking.
  Uint8List? rest;
  // Whether [handOn] is on its way, and whether the stream ends once nothing
  // waits.
  var handingOn = false;
  var ending = false;
  // While more than the limit waits: the next look at whether the client
  // catches up, the most that waited since the last one, and how many in a
  // row found no less.
  Timer? look;
  var most = 0;
  var noLess = 0;
  // Whether the source waits for the response to take what it can at once.
  var holding = false;
  // A heartbeat skipped while the response was paused, and nothing written
  // since.
  var missedBeat = false;
  void Function()? stopDraining;

  void stopListening() {
    closed = true;
    timer?.cancel();
    look?.cancel();
    stopDraining?.call();
    stopDraining = null;
  }

  // Hands on what waits, for as long as the response takes it.
  void handOn() {
    handingOn = false;
    while (!controller.isPaused) {
      if (rest case final large?) {
        // In pieces, which tell how far a client is that takes it slowly.
        final isLast = large.length <= _ssePiece;
        rest = isLast ? null : Uint8List.sublistView(large, _ssePiece);
        body.taken++;
        controller.add(
          isLast ? large : Uint8List.sublistView(large, 0, _ssePiece),
        );
      } else if (waiting.isEmpty) {
        break;
      } else {
        switch (waiting.removeFirst()) {
          case AsyncError(:final error, :final stackTrace):
            controller.addError(error, stackTrace);
          case final List<int> bytes:
            // The response took it: no longer waiting.
            queued -= bytes.length;
            if (bytes is Uint8List && bytes.length > _ssePiece) {
              rest = bytes;
            } else {
              body.taken++;
              controller.add(bytes);
            }
        }
      }
    }
    if (ending && waiting.isEmpty && rest == null) {
      unawaited(controller.close());
    }
  }

  // In a microtask of its own, one for all that comes until then.
  void handOnSoon() {
    if (!handingOn && !controller.isPaused) {
      handingOn = true;
      scheduleMicrotask(handOn);
    }
  }

  void writeBytes(List<int> bytes) {
    queued += bytes.length;
    waiting.add(bytes);
    handOnSoon();
  }

  void write(String frame) => writeBytes(utf8.encode(frame));

  void slowClient() {
    stopListening();
    // It would take what is queued late or never. EventSource comes back in a
    // second.
    waiting.clear();
    queued = 0;
    write('retry: ${_slowClientRetry.inMilliseconds}\n\n');
    final source = subscription;
    subscription = null;
    unawaited(source?.cancel());
    ending = true;
    body.onCutOff?.call();
    try {
      Container.current.tryMake<SlowClients>()?.record(SlowClients.sse);
    } on StateError {
      // No container: nothing counts slow clients.
    }
  }

  // Each look is a turn of its own, set by the one before: an event loop
  // that stood still for long does not count as time the client had.
  void lookAgain(int limit) => look = Timer(_slowClientLook, () {
    look = null;
    if (queued <= limit) {
      return;
    }
    noLess = queued < most ? 0 : noLess + 1;
    if (noLess == _slowClientLooks) {
      slowClient();
      return;
    }
    most = queued;
    lookAgain(limit);
  });

  void send(SseEvent event) {
    if (closed) {
      return;
    }
    missedBeat = false;
    final before = queued;
    if (event is _EncodedSseEvent) {
      // A state channel's frame, encoded once for every subscriber.
      writeBytes(event.bytes);
    } else {
      write(event.encode());
    }
    final limit = maxBufferedBytes;
    if (limit == null || queued <= limit) {
      return;
    }
    if (before <= limit) {
      most = queued;
      noLess = 0;
    } else {
      most = max(most, queued);
    }
    if (look == null) {
      lookAgain(limit);
    }
    if (!controller.isPaused) {
      // The response takes it before the next turn. The source waits for
      // that: one that never lets the event loop turn would go on filling
      // the memory.
      if (!holding) {
        holding = true;
        subscription?.pause();
        Timer.run(() {
          holding = false;
          subscription?.resume();
        });
      }
    } else if (before > limit && queued > limit * _slowClientBound) {
      // One event of any size may wait, not more behind it.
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
    final source = subscription?.cancel();
    ending = true;
    handOnSoon();
    // Not before the client is told: an `async*` source that waits lets go at
    // its next yield only, which may never come.
    await source;
  }

  void beat() {
    timer?.cancel();
    final every = heartbeat;
    // Below a millisecond a timer waits for nothing.
    if (every != null && every >= const Duration(milliseconds: 1) && !closed) {
      timer = Timer(every, () {
        // Not while a response without a byte limit is paused: nothing
        // would count the heartbeats piling up behind it. It goes out when
        // the response reads on, unless something else did.
        if (maxBufferedBytes != null || !controller.isPaused) {
          send(const SseEvent.comment('keep-alive'));
        } else {
          missedBeat = true;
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
    sync: true, // It is given nothing but by [handOn], in a microtask.
    onListen: () {
      // dart:io sends the headers with the first bytes: an empty comment
      // opens the stream at once (EventSource fires `open`).
      send(const SseEvent.comment(''));
      subscription = events.listen(
        (item) {
          send(item is SseEvent ? item : SseEvent(item));
          beat();
        },
        onError: (Object error, StackTrace stackTrace) {
          waiting.add(AsyncError(error, stackTrace));
          handOnSoon();
        },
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
    onResume: () {
      handOnSoon();
      if (maxBufferedBytes == null) {
        subscription?.resume();
        if (missedBeat) {
          send(const SseEvent.comment('keep-alive'));
          beat();
        }
      }
    },
    onCancel: () async {
      // The client disconnected.
      stopListening();
      waiting.clear();
      rest = null;
      final source = subscription?.cancel();
      if (!ending) {
        await source; // else [finish] has let go of it
      }
    },
  );
  return body = SseBody(controller.stream);
}

/// The most of a chunk that the response is given at once.
const int _ssePiece = 64 << 10;

/// Between two looks at a client that is more than the limit behind.
const Duration _slowClientLook = Duration(milliseconds: 50);

/// How many looks in a row that find no less waiting make a client slow.
const int _slowClientLooks = 5;

/// How many times the limit may wait for a client that is not slow yet.
const int _slowClientBound = 4;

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
bool isWebSocketUpgrade(Request request) => asksForWebSocket(
  request.originalMethod,
  request.protocolVersion,
  request.headers,
);
