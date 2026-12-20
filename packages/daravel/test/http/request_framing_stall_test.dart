import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/src/http/request_framing.dart';
import 'package:test/test.dart';

/// A socket whose writes end when the test says, and which can close under
/// them, as a reset one does while `dart:io` is not reading it (#958).
final class StallingSocket extends Stream<Uint8List> implements Socket {
  var flushes = <Completer<void>>[];
  var streams = <Completer<void>>[];
  var peerAsks = 0;
  var destroyed = 0;
  var closedUnder = false;

  @override
  Future<void> flush() => (Completer<void>()..let(flushes.add)).future;

  @override
  Future<void> addStream(Stream<List<int>> stream) =>
      (Completer<void>()..let(streams.add)).future;

  @override
  InternetAddress get remoteAddress {
    peerAsks++;
    if (closedUnder) {
      throw const SocketException('closed');
    }
    return InternetAddress.loopbackIPv4;
  }

  @override
  void destroy() => destroyed++;

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => const Stream<Uint8List>.empty().listen(onData);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

extension<T> on T {
  void let(void Function(T value) action) => action(this);
}

const Duration check = Duration(milliseconds: 40);

Future<void> after(int checks) =>
    Future<void>.delayed(check * checks + const Duration(milliseconds: 20));

/// The checks started, each a periodic timer.
final List<Timer> checks = <Timer>[];

/// A test whose checks are kept in [checks].
void tracked(String name, Future<void> Function() body) => test(
  name,
  () => runZoned(
    body,
    zoneSpecification: ZoneSpecification(
      createPeriodicTimer: (self, parent, zone, period, callback) {
        final timer = parent.createPeriodicTimer(zone, period, callback);
        checks.add(timer);
        return timer;
      },
    ),
  ),
);

void main() {
  // A fake: nothing to close.
  // ignore: close_sinks
  late StallingSocket inner;
  late RequestFramingSocket socket;

  tearDown(() {
    final started = checks.length;
    final running = checks.where((check) => check.isActive).length;
    // Stopped here too, so that a leak fails only its own test.
    for (final check in checks) {
      check.cancel();
    }
    checks.clear();
    expect(started, isNonZero, reason: 'a check per write');
    expect(running, 0, reason: 'every check stops with its write');
  });

  setUp(() {
    inner = StallingSocket();
    socket = RequestFramingSocket(inner, stallCheck: check);
  });

  tracked('a write that ends in time never asks the socket', () async {
    final flushed = socket.flush();
    inner.flushes.single.complete();
    await flushed;
    await after(4);
    expect(inner.peerAsks, 0);
    expect(inner.destroyed, 0);
  });

  tracked(
    'a write under way on a live socket is asked about and goes on',
    () async {
      var ended = false;
      final flushed = socket.flush().then((_) => ended = true);
      await after(3);
      expect(inner.peerAsks, inInclusiveRange(2, 4));
      expect(ended, isFalse);
      inner.flushes.single.complete();
      await flushed;
      expect(ended, isTrue);
      final asked = inner.peerAsks;
      await after(3);
      expect(inner.peerAsks, asked, reason: 'no more checks once it ended');
      expect(inner.destroyed, 0);
    },
  );

  tracked('a write that fails fails as it did', () async {
    final flushed = socket.flush();
    inner.flushes.single.completeError(const SocketException('broken pipe'));
    await expectLater(
      flushed,
      throwsA(
        isA<SocketException>().having(
          (e) => e.message,
          'message',
          'broken pipe',
        ),
      ),
    );
  });

  for (final (name, write) in [
    ('a flush', (Socket s) => s.flush()),
    ('a stream', (Socket s) => s.addStream(const Stream<List<int>>.empty())),
  ]) {
    tracked('$name under way when the socket closes under it fails', () async {
      final written = write(socket);
      final failed = expectLater(written, throwsA(isA<SocketException>()));
      await after(1);
      inner.closedUnder = true;
      await failed.timeout(check * 4);
      expect(inner.destroyed, 1);
      final asked = inner.peerAsks;
      await after(3);
      expect(inner.peerAsks, asked, reason: 'no more checks once it failed');
    });
  }

  tracked(
    'destroying the socket fails every write under way at once',
    () async {
      final first = socket.flush();
      final second = socket.addStream(const Stream<List<int>>.empty());
      final both = Future.wait([
        expectLater(first, throwsA(isA<SocketException>())),
        expectLater(second, throwsA(isA<SocketException>())),
      ]);
      socket.destroy();
      await both.timeout(check ~/ 2);
      expect(inner.destroyed, 1);
      expect(inner.peerAsks, 0);
      await after(3);
      expect(inner.peerAsks, 0, reason: 'no checks for writes that failed');
    },
  );
}
