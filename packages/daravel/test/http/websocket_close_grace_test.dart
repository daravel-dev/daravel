import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/src/http/buffered_web_socket.dart';
import 'package:test/test.dart';

/// The close grace of a [BufferedWebSocket] measures a lack of progress,
/// not the time since the close (#808): with a peer whose buffers are
/// small (macOS loopback), what was queued stays in the send queue while
/// the client reads it, late but steadily, and must not be dropped then.
///
/// The clock is fake and the peer takes [_SlowPeer.capacity] bytes until
/// the test reads them, so the timing is the test's, on any system.
void main() {
  const frame = 64 << 10;
  const grace = BufferedWebSocket.closeGrace;
  const cap = BufferedWebSocket.closeGraceCap;
  late _Clock clock;
  // ignore: close_sinks (closed through the socket above it)
  late _SlowPeer peer;
  // ignore: close_sinks (each test closes it; the fake peer holds nothing)
  late BufferedWebSocket socket;

  setUp(() {
    clock = _Clock();
    // Two frames in the peer's buffers, the rest in the send queue.
    peer = _SlowPeer(capacity: 2 * frame);
    socket = BufferedWebSocket(
      peer,
      maxBufferedBytes: 64 << 20,
      timer: clock.timer,
    );
  });

  /// Queues [frames] frames of 64 KiB and closes with 1000; [done] tells
  /// when the socket's `done` completed.
  Future<void> queueAndClose(int frames, void Function() done) async {
    for (var i = 0; i < frames; i++) {
      socket.add(Uint8List(frame));
    }
    unawaited(socket.close(1000, 'bye'));
    unawaited(socket.done.then<void>((_) => done()));
    await clock.elapse(Duration.zero);
  }

  test('a client that reads late but steadily gets everything queued, '
      'then the close', () async {
    var done = false;
    await queueAndClose(12, () => done = true);
    expect(peer.held, 2 * frame);
    expect(socket.bufferedBytes, 10 * frame);
    // A frame a second: 12 s, past the 5 s of the grace.
    for (var second = 0; second < 14; second++) {
      await clock.elapse(const Duration(seconds: 1));
      await peer.read(frame);
    }
    expect(peer.delivered, 12 * frame);
    expect(peer.closedWith, 1000);
    expect(done, isTrue);
  });

  test('the grace restarts with each frame the socket takes, and ends '
      '${grace.inSeconds} s after the last one', () async {
    await queueAndClose(12, () {});
    for (var second = 0; second < 3; second++) {
      await clock.elapse(const Duration(seconds: 1));
      await peer.read(frame);
    }
    // Three frames taken, at 1, 2 and 3 s; then the client stops reading.
    expect(socket.bufferedBytes, 7 * frame);
    await clock.elapse(grace - const Duration(milliseconds: 1));
    expect(socket.bufferedBytes, 7 * frame, reason: 'within the grace');
    expect(peer.closedWith, isNull);
    await clock.elapse(const Duration(milliseconds: 2));
    expect(socket.bufferedBytes, 0, reason: 'dropped');
    expect(peer.closedWith, 1000);
  });

  test('a client that reads nothing is dropped after the grace, as '
      'before', () async {
    var done = false;
    await queueAndClose(12, () => done = true);
    await clock.elapse(grace - const Duration(milliseconds: 1));
    expect(socket.bufferedBytes, 10 * frame);
    await clock.elapse(const Duration(milliseconds: 2));
    expect(socket.bufferedBytes, 0);
    expect(peer.closedWith, 1000);
    expect(peer.delivered, 0);
    expect(done, isTrue);
  });

  test('a client that drains a trickle is dropped at the cap of '
      '${cap.inSeconds} s', () async {
    await queueAndClose(40, () {});
    // A frame every 4 s: within the grace each time, never done.
    var at = Duration.zero;
    while (at < cap - const Duration(seconds: 4)) {
      await clock.elapse(const Duration(seconds: 4));
      at += const Duration(seconds: 4);
      await peer.read(frame);
    }
    await clock.elapse(cap - at - const Duration(milliseconds: 1));
    expect(socket.bufferedBytes, greaterThan(0), reason: 'before the cap');
    expect(peer.closedWith, isNull);
    await clock.elapse(const Duration(milliseconds: 2));
    expect(socket.bufferedBytes, 0, reason: 'dropped at the cap');
    expect(peer.closedWith, 1000);
  });

  test('done waits while the client reads, and comes at the latest '
      '${grace.inSeconds} s after the cap when the last write never '
      'ends', () async {
    peer.writesEnd = false;
    var done = false;
    await queueAndClose(60, () => done = true);
    // A frame a second, past the cap: the socket never finishes writing.
    var at = Duration.zero;
    while (at < cap + grace - const Duration(seconds: 1)) {
      await clock.elapse(const Duration(seconds: 1));
      at += const Duration(seconds: 1);
      await peer.read(frame);
      if (at < cap + grace) {
        expect(done, isFalse, reason: 'at $at');
      }
    }
    await clock.elapse(cap + grace - at + const Duration(milliseconds: 1));
    expect(done, isTrue);
  });

  test('empty frames count for the limit as well', () async {
    // ignore: close_sinks (it is closed as the test ends)
    final small = BufferedWebSocket(
      peer..held = 2 * frame,
      maxBufferedBytes: 1000,
      timer: clock.timer,
    );
    small.add(Uint8List(1)); // the peer takes this one and no more
    await pumpEventQueue();
    for (var i = 0; i < 1000; i++) {
      small.add(i.isEven ? '' : Uint8List(0));
    }
    expect(small.isSlowClient, isFalse);
    small.add('');
    expect(small.isSlowClient, isTrue);
    expect(small.bufferedBytes, 0);
    await clock.elapse(const Duration(seconds: 2));
  });

  test('a write that never ends with nothing taken: done comes '
      '${(grace * 2).inSeconds} s after the close, as before', () async {
    peer.writesEnd = false;
    var done = false;
    await queueAndClose(12, () => done = true);
    await clock.elapse(grace * 2 - const Duration(milliseconds: 1));
    expect(done, isFalse);
    await clock.elapse(const Duration(milliseconds: 2));
    expect(done, isTrue);
  });

  group('addStream ends', () {
    late StreamController<Object?> source;
    late Future<dynamic> added;
    setUp(() {
      source = StreamController<Object?>();
      added = socket.addStream(source.stream);
      addTearDown(() => unawaited(source.close()));
    });

    /// That [added] ended, and the source was let go.
    Future<void> ended() async {
      await added.timeout(const Duration(seconds: 2));
      expect(source.hasListener, isFalse);
    }

    test('when the connection is destroyed while a frame waits', () async {
      for (var i = 0; i < 3; i++) {
        source.add(Uint8List(frame));
      }
      await pumpEventQueue();
      expect(socket.bufferedBytes, greaterThan(0));
      socket.abandon();
      await ended();
    });

    test('when the connection is destroyed and the source is '
        'silent', () async {
      await pumpEventQueue();
      socket.abandon();
      await ended();
    });

    test('when the socket is closed and the source is silent', () async {
      source.add(Uint8List(10));
      await pumpEventQueue();
      unawaited(socket.close(1000));
      await clock.elapse(Duration.zero);
      await ended();
      expect(peer.closedWith, 1000);
    });

    test('with the error of the source', () async {
      source.addError(StateError('it failed'));
      await expectLater(added, throwsStateError);
      expect(source.hasListener, isFalse);
    });

    test('with an error, not a throw, when the source cannot be listened '
        'to', () async {
      final again = socket.addStream(source.stream);
      await expectLater(again, throwsStateError);
    });

    test('when the peer went away before anything was sent, and the source is '
        'silent', () async {
      await pumpEventQueue();
      await peer.close(); // its own end: nobody closed the wrapper
      await ended();
      final late = StreamController<Object?>();
      addTearDown(() => unawaited(late.close()));
      await socket.addStream(late.stream).timeout(const Duration(seconds: 2));
      expect(late.hasListener, isFalse);
    });

    test('at once on a socket that is closed already', () async {
      socket.abandon();
      final late = StreamController<Object?>();
      addTearDown(() => unawaited(late.close()));
      await socket.addStream(late.stream).timeout(const Duration(seconds: 2));
      expect(late.hasListener, isFalse);
    });

    test('after its last frame, no faster than the socket takes '
        'them', () async {
      for (var i = 0; i < 6; i++) {
        source.add(Uint8List(frame));
      }
      unawaited(source.close());
      await pumpEventQueue();
      expect(socket.bufferedBytes, frame, reason: 'one waits, no more');
      for (var i = 0; i < 6; i++) {
        await peer.read(frame);
      }
      await ended();
      expect(peer.delivered + peer.held, 6 * frame);
    });
  });
}

/// Fake time: timers fire when [elapse] passes their time, in order.
final class _Clock {
  Duration _now = Duration.zero;
  final List<_FakeTimer> _timers = [];

  Timer timer(Duration duration, void Function() callback) {
    final timer = _FakeTimer(_now + duration, callback);
    _timers.add(timer);
    return timer;
  }

  /// Moves the time on by [by], running each timer due on the way and
  /// what it scheduled.
  Future<void> elapse(Duration by) async {
    final end = _now + by;
    while (true) {
      await pumpEventQueue();
      _timers.removeWhere((timer) => !timer.isActive);
      final due = _timers.where((timer) => timer.at <= end).toList()
        ..sort((a, b) => a.at.compareTo(b.at));
      if (due.isEmpty) {
        break;
      }
      _now = due.first.at;
      due.first.fire();
    }
    _now = end;
    await pumpEventQueue();
  }
}

final class _FakeTimer implements Timer {
  _FakeTimer(this.at, this._callback);

  final Duration at;
  final void Function() _callback;
  bool _active = true;

  void fire() {
    _active = false;
    _callback();
  }

  @override
  void cancel() => _active = false;

  @override
  bool get isActive => _active;

  @override
  int get tick => _active ? 0 : 1;
}

/// The socket under the send queue, with a peer whose buffers take
/// [capacity] bytes until [read] frees them: dart:io pauses the stream it
/// pulls frames from while its socket cannot write.
final class _SlowPeer implements WebSocket {
  _SlowPeer({required this.capacity});

  final int capacity;

  /// Whether the stream's end ends the write; false keeps the last write
  /// going for ever (a peer that never takes its last bytes).
  bool writesEnd = true;

  /// Bytes in the peer's buffers, not read yet.
  int held = 0;

  /// Bytes the client read.
  int delivered = 0;

  /// The code of the close the socket was given, once it was.
  int? closedWith;

  // ignore: cancel_subscriptions (the feed ends it: the socket's close)
  StreamSubscription<dynamic>? _frames;
  final Completer<void> _done = Completer<void>();

  @override
  Future<dynamic> addStream(Stream<dynamic> stream) {
    final written = Completer<void>();
    _frames = stream.listen(
      (frame) {
        held += (frame as List<int>).length;
        if (held >= capacity) {
          _frames!.pause();
        }
      },
      onDone: () {
        if (writesEnd) {
          written.complete();
        }
      },
    );
    return written.future;
  }

  /// The client reads up to [bytes] of what the peer holds.
  Future<void> read(int bytes) async {
    final taken = bytes < held ? bytes : held;
    held -= taken;
    delivered += taken;
    final frames = _frames;
    if (frames != null && frames.isPaused && held < capacity) {
      frames.resume();
    }
    await pumpEventQueue();
  }

  @override
  Future<dynamic> close([int? code, String? reason]) {
    closedWith = code;
    if (!_done.isCompleted) {
      _done.complete();
    }
    return Future<void>.value();
  }

  @override
  Future<dynamic> get done => _done.future;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
