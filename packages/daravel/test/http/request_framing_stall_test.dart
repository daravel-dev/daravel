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

  /// What asking for the peer throws once the socket has closed under its
  /// writes: a SocketException once `dart:io` marked it closing, an
  /// OSError (ENOTCONN) from the system before.
  Exception? closedUnder;

  @override
  Future<void> flush() =>
      ((endsWritesAtOnce ? Completer<void>.sync() : Completer<void>())
            ..let(flushes.add))
          .future;

  /// Whether [destroy] ends the writes under way in order, and at once.
  var endsWritesAtOnce = false;

  /// Whether it takes what a stream gives as it comes, as one does while the
  /// system has room.
  var takesStreams = false;

  @override
  Future<void> addStream(Stream<List<int>> stream) => takesStreams
      ? stream.drain()
      : (Completer<void>()..let(streams.add)).future;

  @override
  InternetAddress get remoteAddress {
    peerAsks++;
    if (closedUnder case final error?) {
      throw error;
    }
    return InternetAddress.loopbackIPv4;
  }

  /// What the system tells of the connection: the bytes that arrived, the
  /// segments on their way and the bytes not sent yet, and the bytes that came;
  /// or `null` when it does not know the question.
  ({int acked, int unacked, int unsent, int received})? told;

  @override
  Uint8List getRawOption(RawSocketOption option) {
    final told = this.told;
    if (told == null) {
      throw const OSError('Protocol not available', 92);
    }
    ByteData.sublistView(option.value)
      ..setUint32(24, told.unacked, Endian.host)
      ..setUint64(120, told.acked, Endian.host)
      ..setUint64(128, told.received, Endian.host)
      ..setUint32(144, told.unsent, Endian.host);
    return option.value;
  }

  @override
  int get remotePort => 50123;

  @override
  int get port => 8080;

  @override
  void destroy() {
    destroyed++;
    if (endsWritesAtOnce) {
      for (final flush in flushes) {
        flush.complete();
      }
    }
  }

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

/// The checks armed, each a timer.
final List<Timer> checks = <Timer>[];

/// A test whose checks are kept in [checks].
void tracked(String name, Future<void> Function() body) => test(
  name,
  () => runZoned(
    body,
    zoneSpecification: ZoneSpecification(
      createTimer: (self, parent, zone, duration, callback) {
        final timer = parent.createTimer(zone, duration, callback);
        if (duration == check) {
          checks.add(timer);
        }
        return timer;
      },
      createPeriodicTimer: (self, parent, zone, period, callback) {
        final timer = parent.createPeriodicTimer(zone, period, callback);
        checks.add(timer);
        return timer;
      },
    ),
  ),
);

final String? _notLinux = Platform.isLinux ? null : 'only Linux tells';

void main() {
  // A fake: nothing to close.
  // ignore: close_sinks
  late StallingSocket inner;
  late RequestFramingSocket socket;
  late int baseline;

  /// The times the socket was asked for its peer since it was accepted
  /// (which asks once).
  int asked() => inner.peerAsks - baseline;

  tearDown(() async {
    // A check armed by a write that ended lapses when it fires.
    await after(2);
    final started = checks.length;
    final running = checks.where((check) => check.isActive).length;
    // Stopped here too, so that a leak fails only its own test.
    for (final check in checks) {
      check.cancel();
    }
    checks.clear();
    expect(started, isNonZero, reason: 'a write arms a check');
    expect(running, 0, reason: 'no check outlives the writes');
  });

  setUp(() {
    inner = StallingSocket();
    socket = RequestFramingSocket(inner, stallCheck: check);
    baseline = inner.peerAsks;
  });

  tracked('a write that ends in time never asks the socket', () async {
    final flushed = socket.flush();
    inner.flushes.single.complete();
    await flushed;
    await after(4);
    expect(asked(), 0);
    expect(inner.destroyed, 0);
  });

  tracked(
    'a write under way on a live socket is asked about and goes on',
    () async {
      var ended = false;
      final flushed = socket.flush().then((_) => ended = true);
      await after(3);
      expect(asked(), isNonZero);
      expect(ended, isFalse);
      inner.flushes.single.complete();
      await flushed;
      expect(ended, isTrue);
      final before = asked();
      await after(3);
      expect(asked(), before, reason: 'no more checks once it ended');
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

  tracked('writes that end in time arm one check, not one each', () async {
    for (var i = 0; i < 50; i++) {
      final flushed = socket.flush();
      inner.flushes.last.complete();
      await flushed;
    }
    expect(checks, hasLength(1));
    await after(2);
    expect(asked(), 0);
  });

  for (final (name, write, closed) in [
    (
      'a flush',
      (Socket s) => s.flush(),
      const SocketException('closed') as Exception,
    ),
    (
      'a stream',
      (Socket s) => s.addStream(const Stream<List<int>>.empty()),
      const SocketException('closed'),
    ),
    (
      'a flush, the system telling first (OSError),',
      (Socket s) => s.flush(),
      const OSError('Transport endpoint is not connected', 107),
    ),
  ]) {
    tracked('$name under way when the socket closes under it fails', () async {
      final written = write(socket);
      final failed = expectLater(written, throwsA(isA<SocketException>()));
      await after(1);
      inner.closedUnder = closed;
      await failed.timeout(check * 4);
      expect(inner.destroyed, 1);
      final before = asked();
      await after(3);
      expect(asked(), before, reason: 'no more checks once it failed');
    });
  }

  group('a client that takes nothing', skip: _notLinux, () {
    /// Whether the connection ended while a write waited for six checks, with
    /// a limit of two.
    Future<bool> ended(
      ({int acked, int received})? told, {
      int unacked = 0,
      int unsent = 900,
    }) async {
      inner = StallingSocket()
        ..told = told == null
            ? null
            : (
                acked: told.acked,
                unacked: unacked,
                unsent: unsent,
                received: told.received,
              );
      socket = RequestFramingSocket(
        inner,
        stallCheck: check,
        sendTimeout: check * 2,
      );
      final written = socket.flush().then(
        (_) => false,
        onError: (Object _) => true,
      );
      await after(6);
      if (inner.destroyed == 0) {
        inner.flushes.single.complete();
      }
      return written;
    }

    tracked('is given up', () async {
      expect(await ended((acked: 5000, received: 80)), isTrue);
    });

    tracked('from the start is given up too', () async {
      expect(await ended((acked: 0, received: 80)), isTrue);
    });

    tracked('is given up also when all of it is on its way', () async {
      const told = (acked: 5000, received: 80);
      expect(await ended(told, unacked: 1, unsent: 0), isTrue);
    });

    tracked('for there is nothing is waited for', () async {
      expect(await ended((acked: 5000, received: 80), unsent: 0), isFalse);
    });

    for (final (what, pieces) in const [
      ('whose source is quiet after that', false),
      ('that goes on in small pieces', true),
    ]) {
      tracked(
        'of a stream is given up when the system has all of it, $what',
        () async {
          inner = StallingSocket()
            ..takesStreams = true
            ..told = (acked: 5000, unacked: 0, unsent: 900, received: 80);
          socket = RequestFramingSocket(
            inner,
            stallCheck: check,
            sendTimeout: check * 2,
          );
          final source = StreamController<List<int>>(sync: true);
          addTearDown(source.close);
          final ended = socket
              .addStream(source.stream)
              .then((_) => false, onError: (Object _) => true);
          source.add(const [1, 2, 3]);
          final more = pieces
              ? Timer.periodic(check ~/ 3, (_) => source.add(const [4]))
              : null;
          await after(6);
          more?.cancel();
          expect(source.isPaused, isFalse, reason: 'nothing waits in Dart');
          expect(inner.destroyed, 1);
          expect(await ended, isTrue);
        },
      );
    }

    tracked(
      'of the answer before leaves the next one its whole time',
      () async {
        inner = StallingSocket()
          ..told = (acked: 5000, unacked: 0, unsent: 900, received: 80);
        socket = RequestFramingSocket(
          inner,
          stallCheck: check,
          sendTimeout: check * 5,
        );
        final first = socket.flush();
        await after(4);
        // The system has the rest of it, and the client no more than before.
        inner.flushes.single.complete();
        await first;
        final second = socket.flush().then(
          (_) => false,
          onError: (Object _) => true,
        );
        await after(3);
        expect(inner.destroyed, 0, reason: 'it has waited for three checks');
        await after(5);
        expect(inner.destroyed, 1);
        expect(await second, isTrue);
      },
    );

    tracked('is waited for where the system does not know', () async {
      expect(await ended(null), isFalse);
    });

    tracked('is waited for where the system does not count', () async {
      // It says that nothing came either, on a connection with a request.
      expect(await ended((acked: 0, received: 0)), isFalse);
    });
  });

  tracked('the check asks the socket, not the peer read at accept', () async {
    final written = socket.flush();
    final failed = expectLater(written, throwsA(isA<SocketException>()));
    inner.closedUnder = const SocketException('closed');
    // The wrapper still answers what it read at accept.
    expect(socket.remoteAddress, InternetAddress.loopbackIPv4);
    await failed.timeout(check * 4);
    expect(inner.destroyed, 1);
  });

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
      expect(
        checks.where((check) => check.isActive),
        isEmpty,
        reason: 'the check stops with the socket',
      );
      await both.timeout(check ~/ 2);
      expect(inner.destroyed, 1);
      // Once, whether it had closed by itself: then what failed comes first.
      expect(asked(), 1);
      await after(3);
      expect(asked(), 1, reason: 'no checks for writes that failed');
    },
  );

  tracked('a write that ends as the socket is destroyed has failed', () async {
    inner.endsWritesAtOnce = true;
    final written = socket.flush();
    final failed = expectLater(written, throwsA(isA<SocketException>()));
    inner.closedUnder = const SocketException('closed');
    socket.destroy();
    await failed.timeout(check * 4);
  });

  tracked('a write that ends after the socket was destroyed has failed, also '
      'where another reason had time to come first', () async {
    final written = socket.flush();
    final failed = expectLater(written, throwsA(isA<SocketException>()));
    inner.closedUnder = const SocketException('closed');
    socket.destroy();
    inner.flushes.single.complete();
    await failed.timeout(check * 4);
    expect(inner.destroyed, 1);
  });

  tracked('the reason that is on its way as the socket is destroyed comes '
      'first', () async {
    final written = socket.flush();
    final failed = expectLater(written, throwsStateError);
    inner.closedUnder = const SocketException('closed');
    socket.destroy();
    inner.flushes.single.completeError(StateError('half way'));
    await failed.timeout(check * 4);
  });
}
