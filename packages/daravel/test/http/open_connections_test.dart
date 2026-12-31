import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/src/http/request_framing.dart';
import 'package:daravel/src/http/stop_census.dart';
import 'package:test/test.dart';

/// The end of each connection in [OpenConnections], in the orders that a
/// server and `dart:io` seldom bring about: who tells first, and who last.
void main() {
  late OpenConnections open;
  setUp(() => open = OpenConnections());

  RequestFramingSocket connect({bool isRead = true, _Inner? inner}) {
    final socket = RequestFramingSocket(inner ?? _Inner(), connections: open);
    if (isRead) {
      socket.listen(null, onError: (_) {});
    }
    return socket;
  }

  /// The ends that are not zero.
  Map<String, Object?> ends() {
    final census = open.end(elapsed: Duration.zero, isTimedOut: false);
    return {
      for (final MapEntry(:key, :value) in census.toJson().entries)
        if ((StopCensus.ends.contains(key) || key == 'unresolved') &&
            value != 0)
          key: value,
    };
  }

  test('an end that is told after dart:io closed the connection takes the '
      'place of the guess', () {
    final socket = connect();
    open.begin();
    socket.destroy();
    socket.endedAs(.refused);
    expect(ends(), {'refused': 1});
  });

  test('an answer on its way has no end, though the connection is closed and '
      'the stop over', () {
    final socket = connect();
    open.begin();
    socket
      ..owes()
      ..destroy();
    expect(ends(), {'unresolved': 1});
  });

  test('an answer on its way that is given up failed', () {
    final socket = connect();
    open.begin();
    socket
      ..owes()
      ..giveUp()
      ..destroy()
      // Told already.
      ..giveUp();
    expect(ends(), {'write_failed': 1});
  });

  group('a refusal that dart:io never saw, still being written when that '
      'closes the connection,', () {
    // It holds nothing.
    // ignore: close_sinks
    late _Inner inner;
    setUp(() {
      inner = _Inner();
      // It holds nothing.
      // ignore: close_sinks
      final socket = RequestFramingSocket(
        inner,
        connections: open,
        refusal: (_, _) => latin1.encode('HTTP/1.1 503 \r\n\r\n'),
        closes: () => true,
      )..listen(null);
      open.begin();
      inner.receive(_get);
      expect(inner.isClosing, isTrue);
      socket.destroy();
      expect(inner.isDestroyed, isFalse);
    });

    test('is written first', () async {
      inner.written();
      await pumpEventQueue();
      expect(inner.isDestroyed, isTrue);
      expect(ends(), {'refused': 1});
    });

    // `dart:io` says so of the `close()` of a socket that is destroyed with
    // something unsent.
    test('failed when the stop waits no more, though its close went '
        'well', () async {
      open
        ..isCuttingOff = true
        ..cutEarly()
        ..isCuttingOff = false;
      expect(inner.isDestroyed, isTrue);
      await pumpEventQueue();
      expect(ends(), {'write_failed': 1});
    });
  });

  test('what was cut off in its handler stays so, whatever that says '
      'later', () {
    final socket = connect();
    open
      ..begin()
      ..isCuttingOff = true;
    socket
      ..destroy()
      ..endedAs(.writeFailed);
    expect(ends(), {'dropped_handling': 1});
  });

  test('an answer counts no more once the next request has begun', () async {
    // It holds nothing.
    // ignore: close_sinks
    final inner = _Inner();
    final socket = connect(inner: inner);
    open.begin();
    inner.receive('GET / HTTP/1.1\r\nHost: x\r\n\r\n');
    socket
      ..gives()
      ..endedAs(.answered);
    expect(socket.lastEnd, ConnectionEnd.answered);
    inner.receive('GET / HTTP/1.1\r\n');
    expect(socket.lastEnd, isNull);
    // The client closes in the middle of it.
    await inner.leave();
    socket.destroy();
    expect(ends(), {'gone': 1});
  });

  /// A request, the answer to it, and what else there is as the connection
  /// closes, which dart:io may do before the engine says how it ended.
  for (final isLate in [false, true]) {
    for (final (:more, :isLast, :end, :what) in [
      (more: '', isLast: false, end: 'answered', what: 'nothing else'),
      (more: _get, isLast: false, end: 'dropped_unread', what: 'one more'),
      (more: 'GE', isLast: false, end: 'dropped_unread', what: 'a part of one'),
      (more: _get, isLast: true, end: 'answered', what: 'one too many'),
    ]) {
      test('an answer, and $what${isLate ? ', told of late' : ''}', () {
        // It holds nothing.
        // ignore: close_sinks
        final inner = _Inner();
        final socket = connect(inner: inner);
        open.begin();
        inner.receive(_get);
        socket.gives();
        inner.receive(more);
        if (isLate) {
          socket.destroy();
        }
        socket.endedAs(.answered, isLast: isLast);
        if (!isLate) {
          socket.destroy();
        }
        expect(ends(), {end: 1});
      });
    }
  }

  test('an answer before the end of the body: the rest is no request', () {
    // It holds nothing.
    // ignore: close_sinks
    final inner = _Inner();
    final socket = connect(inner: inner);
    open.begin();
    inner.receive('POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 9\r\n\r\nbo');
    socket
      ..gives()
      ..endedAs(.answered)
      ..destroy();
    expect(ends(), {'answered': 1});
  });

  test('closed twice, it counts once', () {
    final socket = connect();
    open.begin();
    socket
      ..destroy()
      ..destroy();
    expect(ends(), {'never_used': 1});
  });

  for (final mayBeUnread in [false, true]) {
    test('one on which nothing came is '
        '${mayBeUnread ? 'dropped unread when something may wait' : 'one that '
                  'was never used'}, and one with a part is dropped', () {
      final silent = connect();
      // They hold nothing.
      // ignore: close_sinks
      final inner = _Inner();
      final half = connect(inner: inner);
      open.begin();
      inner.receive('G');
      open.mayBeUnread = mayBeUnread;
      silent.destroy();
      half.destroy();
      expect(
        ends(),
        mayBeUnread
            ? {'dropped_unread': 2}
            : {'never_used': 1, 'dropped_unread': 1},
      );
    });
  }

  test('what ended before the stop is not in it, whoever tells of it '
      'later', () {
    final before = connect();
    before.destroy();
    open.begin();
    before.endedAs(.answered);
    expect(open.length, 0);
    expect(ends(), isEmpty);
  });
}

const String _get = 'GET / HTTP/1.1\r\nHost: x\r\n\r\n';

final class _Inner extends Stream<Uint8List> implements Socket {
  final StreamController<Uint8List> _in = StreamController(sync: true);

  void receive(String text) => _in.add(latin1.encode(text));

  Future<void> leave() => _in.close();

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _in.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  final Completer<void> _closed = Completer<void>();
  bool isClosing = false;

  @override
  void add(List<int> data) {}

  @override
  Future<void> get done => _closed.future;

  @override
  Future<void> close() {
    isClosing = true;
    return _closed.future;
  }

  /// The system has all that was added.
  void written() => _closed.complete();

  bool isDestroyed = false;

  @override
  void destroy() {
    isDestroyed = true;
    if (!_closed.isCompleted) {
      _closed.complete();
    }
  }

  @override
  InternetAddress get remoteAddress => InternetAddress.loopbackIPv4;

  @override
  int get remotePort => 1;

  @override
  int get port => 2;

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
