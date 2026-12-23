// What a client may rely on in a RawSocket, checked on dart:io's and on the
// native core's: the drivers do not know which one they have.
// ignore_for_file: cancel_subscriptions, close_sinks
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel_native/native_core.dart';
import 'package:test/test.dart';

import '../support/backend.dart';

typedef Connect = Future<RawSocket> Function(
  Object host,
  int port, {
  Duration? timeout,
});

/// Everything a socket says, as text, in order.
class Heard {
  Heard(this.socket, {bool reads = true}) {
    subscription = socket.listen(
      (event) {
        said.add('$event'.split('.').last);
        if (event != RawSocketEvent.read) return;
        if (reads) {
          bytes.add(socket.read() ?? const []);
        } else {
          // dart:io says it again and again, and nothing else runs.
          socket.readEventsEnabled = false;
        }
      },
      onError: (Object error) => said.add('error'),
      onDone: () => said.add('done'),
    );
  }

  final RawSocket socket;
  late final StreamSubscription<RawSocketEvent> subscription;
  final List<String> said = [];
  final BytesBuilder bytes = BytesBuilder();

  /// [said] without repeats of one event in a row, which depend on how the
  /// bytes came.
  List<String> get once => [
    for (final (i, word) in said.indexed)
      if (i == 0 || said[i - 1] != word) word,
  ];

  Future<void> until(bool Function() condition) async {
    final end = DateTime.now().add(const Duration(seconds: 10));
    while (!condition()) {
      if (DateTime.now().isAfter(end)) fail('waited for nothing: $said');
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
  }

  Future<void> says(String word) => until(() => said.contains(word));
}

void main() {
  final core = testCore();
  group('dart:io', () => contract(RawSocket.connect));
  group(
    'the native core',
    () => contract(
      (host, port, {timeout}) =>
          CoreSocket.connect(core!, host, port, timeout: timeout),
    ),
    skip: core == null ? 'No library of the core in this build.' : false,
  );

  test(
    'a name whose first address is silent is there soon',
    () async {
      // A listener whose queue is full answers no handshake.
      final silent = await RawServerSocket.bind('127.0.0.2', 0, backlog: 1);
      final waiting = <ConnectionTask<RawSocket>>[];
      addTearDown(() async {
        for (final task in waiting) {
          task.cancel();
        }
        await silent.close();
      });
      for (var i = 0; i < 8; i++) {
        final task = await RawSocket.startConnect('127.0.0.2', silent.port);
        task.socket.then((socket) => socket.close()).ignore();
        waiting.add(task);
      }
      final server = await ServerSocket.bind('127.0.0.3', silent.port);
      addTearDown(server.close);
      final watch = Stopwatch()..start();
      final socket = await CoreSocket.connectAny(
        core!,
        [InternetAddress('127.0.0.2'), InternetAddress('127.0.0.3')],
        silent.port,
        const Duration(seconds: 10),
      );
      expect(socket.remoteAddress.address, '127.0.0.3');
      expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
      await socket.close();
    },
    testOn: 'linux',
    skip: core == null ? 'No library of the core.' : false,
  );
}

Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 50));

void contract(Connect connect) {
  late ServerSocket server;
  late StreamIterator<Socket> accepted;
  final peers = <Socket>[];

  setUp(() async {
    server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    accepted = StreamIterator(server);
  });
  tearDown(() async {
    for (final peer in peers) {
      peer.destroy();
    }
    peers.clear();
    await accepted.cancel();
    await server.close();
  });

  Future<(RawSocket, Socket)> pair() async {
    final socket = await connect(server.address, server.port);
    await accepted.moveNext();
    final peer = accepted.current..setOption(SocketOption.tcpNoDelay, true);
    peer.done.ignore();
    peers.add(peer);
    return (socket, peer);
  }

  test('address and port, of both ends', () async {
    final (socket, peer) = await pair();
    expect(socket.remoteAddress.address, '127.0.0.1');
    expect(socket.remotePort, server.port);
    expect(socket.address.address, '127.0.0.1');
    expect(socket.port, peer.remotePort);
    expect(socket.setOption(SocketOption.tcpNoDelay, true), isTrue);
    await socket.close();
  });

  test('a name', () async {
    final socket = await connect('localhost', server.port);
    expect(socket.remoteAddress.address, '127.0.0.1');
    await socket.close();
  });

  test('nobody listens there', () async {
    final port = server.port;
    await server.close();
    await expectLater(
      connect(InternetAddress.loopbackIPv4, port),
      throwsA(
        isA<SocketException>()
            .having((e) => e.osError?.errorCode, 'errorCode', 111)
            .having((e) => e.message, 'message', 'Connection refused')
            .having((e) => e.osError?.message, 'os', 'Connection refused')
            .having((e) => e.address?.address, 'address', '127.0.0.1'),
      ),
    );
  }, testOn: 'linux');

  test('a name that does not exist', () async {
    await expectLater(
      connect('nobody.invalid', 1),
      throwsA(
        isA<SocketException>().having(
          (e) => e.message,
          'message',
          contains("'nobody.invalid'"),
        ),
      ),
    );
  });

  test('a connect nobody answers ends at its timeout', () async {
    // A listener whose queue is full answers no more.
    final full = await RawServerSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
      backlog: 1,
    );
    addTearDown(full.close);
    Object? failure;
    final watch = Stopwatch()..start();
    final waiting = <RawSocket>[];
    for (var i = 0; i < 6 && failure == null; i++) {
      try {
        waiting.add(
          await connect(
            full.address,
            full.port,
            timeout: const Duration(milliseconds: 300),
          ),
        );
      } on SocketException catch (error) {
        failure = error;
      }
    }
    for (final socket in waiting) {
      await socket.close();
    }
    expect(
      failure,
      isA<SocketException>()
          .having((e) => e.osError?.errorCode, 'errorCode', 110)
          .having((e) => e.message, 'message', startsWith('Connection timed')),
    );
    expect(watch.elapsedMilliseconds, inInclusiveRange(290, 3000));
  }, testOn: 'linux');

  test('events of a whole life, the peer first to end', () async {
    final (socket, peer) = await pair();
    final heard = Heard(socket);
    await heard.says('write');
    peer.add([1, 2, 3]);
    await heard.says('read');
    await peer.close();
    await heard.says('readClosed');
    await settle();
    // The other way is still open.
    expect(heard.once, ['write', 'read', 'readClosed']);
    expect(socket.write([4, 5]), 2);
    expect(await peer.first, [4, 5]);
    expect(await socket.close(), same(socket));
    await heard.says('done');
    expect(heard.once, ['write', 'read', 'readClosed', 'closed', 'done']);
    expect(heard.bytes.takeBytes(), [1, 2, 3]);
  });

  test('this side ends its writing first', () async {
    final (socket, peer) = await pair();
    final heard = Heard(socket);
    final got = peer.fold<int>(0, (n, bytes) => n + bytes.length);
    socket
      ..write([1, 2])
      ..shutdown(SocketDirection.send);
    expect(await got, 2);
    peer.add([3]);
    await heard.says('read');
    await peer.close();
    // Both ways ended: the socket closes itself.
    await heard.says('done');
    expect(heard.said.where((word) => word != 'write'), [
      'read',
      'readClosed',
      'closed',
      'done',
    ]);
  });

  test('this side ends its writing after the peer', () async {
    final (socket, peer) = await pair();
    final heard = Heard(socket);
    await peer.close();
    await heard.says('readClosed');
    socket.shutdown(SocketDirection.send);
    await heard.says('done');
    expect(heard.said, ['write', 'readClosed', 'closed', 'done']);
  });

  test('closed by the client: nothing more is heard', () async {
    final (socket, peer) = await pair();
    final heard = Heard(socket);
    await heard.says('write');
    peer.add([1]);
    await heard.says('read');
    final closing = socket.close();
    peer.add([2]);
    expect(socket.read(), isNull);
    expect(socket.write([1]), 0);
    await closing;
    await heard.says('done');
    await settle();
    expect(heard.said, ['write', 'read', 'closed', 'done']);
    expect(await socket.close(), same(socket), reason: 'twice is once');
    expect(
      () => socket.setOption(SocketOption.tcpNoDelay, true),
      throwsA(isA<SocketException>()),
    );
  });

  test('what was written before a close arrives', () async {
    final (socket, peer) = await pair();
    expect(socket.write(Uint8List(100000)), 100000);
    await socket.close();
    expect(await peer.fold<int>(0, (n, b) => n + b.length), 100000);
  });

  test('cancelling the subscription closes the socket', () async {
    final (socket, peer) = await pair();
    final heard = Heard(socket);
    await heard.says('write');
    await heard.subscription.cancel();
    expect(await peer.isEmpty, isTrue);
    expect(socket.write([1]), 0);
  });

  test('the peer resets: an error, then the end', () async {
    final (socket, peer) = await pair();
    final heard = Heard(socket);
    await heard.says('write');
    peer.setRawOption(
      // SO_LINGER of 0: a close is a reset.
      RawSocketOption(1, 13, Uint8List(8)..[0] = 1),
    );
    peer.destroy();
    await heard.says('done');
    expect(heard.said, ['write', 'error', 'closed', 'done']);
  }, testOn: 'linux');

  test('writing after this side ended its writing', () async {
    final (socket, _) = await pair();
    final heard = Heard(socket);
    await heard.says('write');
    socket.shutdown(SocketDirection.send);
    await settle();
    expect(socket.write([1]), 0);
    await heard.says('done');
    expect(heard.said, ['write', 'error', 'closed', 'done']);
  });

  group('read', () {
    test('with a length: an event for as long as there is more', () async {
      final (socket, peer) = await pair();
      socket.writeEventsEnabled = false;
      final got = <int>[];
      final sizes = <int>[];
      socket.listen((event) {
        if (event != RawSocketEvent.read) return;
        final part = socket.read(3)!;
        sizes.add(part.length);
        got.addAll(part);
      });
      peer.add(List.generate(10, (i) => i));
      final end = Stopwatch()..start();
      while (got.length < 10 && end.elapsedMilliseconds < 5000) {
        await settle();
      }
      expect(got, List.generate(10, (i) => i));
      expect(sizes, [3, 3, 3, 1]);
      expect(socket.available(), 0);
      expect(() => socket.read(0), throwsArgumentError);
      expect(socket.read(5), isNull);
      await socket.close();
    });

    test('a length over several packets, and everything', () async {
      final (socket, peer) = await pair();
      socket
        ..writeEventsEnabled = false
        ..readEventsEnabled = false;
      socket.listen((_) {});
      for (var i = 0; i < 4; i++) {
        peer.add([i, i, i]);
        await settle();
      }
      socket.readEventsEnabled = true;
      socket.readEventsEnabled = false;
      await settle();
      if (socket.available() == 0) {
        // dart:io looks at the kernel only when it tells.
        return;
      }
      expect(socket.available(), 12);
      expect(socket.read(5), [0, 0, 0, 1, 1]);
      expect(socket.available(), 7);
      expect(socket.read(), [1, 2, 2, 2, 3, 3, 3]);
      await socket.close();
    });

    test('nothing is told while disabled or paused, all of it after', () async {
      final (socket, peer) = await pair();
      final heard = Heard(socket);
      await heard.says('write');
      socket.readEventsEnabled = false;
      peer.add([1]);
      await settle();
      expect(heard.said, ['write']);
      socket.readEventsEnabled = true;
      await heard.says('read');
      heard.subscription.pause();
      peer.add([2]);
      await peer.close();
      await settle();
      expect(heard.once, ['write', 'read']);
      heard.subscription.resume();
      await heard.says('readClosed');
      expect(heard.bytes.takeBytes(), [1, 2]);
      expect(heard.once, ['write', 'read', 'readClosed']);
      await socket.close();
    });

    test('the end is told only after everything was read', () async {
      final (socket, peer) = await pair();
      final heard = Heard(socket, reads: false);
      await heard.says('write');
      peer.add(Uint8List(1000));
      await heard.says('read');
      await peer.close();
      await settle();
      expect(heard.said, isNot(contains('readClosed')));
      expect(socket.read()!.length, 1000);
      socket.readEventsEnabled = true;
      await heard.says('readClosed');
      await socket.close();
    });

    test('a listener that stops reading makes the peer wait', () async {
      final (socket, peer) = await pair();
      socket.writeEventsEnabled = false;
      final heard = Heard(socket);
      heard.subscription.pause();
      const size = 64 << 20;
      var isSent = false;
      peer.add(Uint8List(size));
      unawaited(peer.flush().then((_) => isSent = true));
      final before = ProcessInfo.currentRss;
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(isSent, isFalse);
      expect(ProcessInfo.currentRss - before, lessThan(48 << 20));
      heard.subscription.resume();
      await heard.until(() => heard.bytes.length == size);
      expect(isSent, isTrue);
      await socket.close();
    });
  });

  group('write', () {
    test('events come once for each time they are asked for', () async {
      final (socket, _) = await pair();
      final heard = Heard(socket);
      await settle();
      expect(heard.said, ['write']);
      expect(socket.writeEventsEnabled, isFalse);
      socket.writeEventsEnabled = true;
      await settle();
      expect(heard.said, ['write', 'write']);
      await socket.close();
    });

    test('a peer that does not read: parts, and an event for more', () async {
      final (socket, peer) = await pair();
      socket.writeEventsEnabled = false;
      final data = Uint8List(32 << 20);
      final random = Random(1);
      for (var i = 0; i < data.length; i += 61) {
        data[i] = random.nextInt(256);
      }
      var at = 0;
      var parts = 0;
      void more() {
        while (at < data.length) {
          final n = socket.write(data, at);
          at += n;
          parts++;
          if (n == 0 || at < data.length) {
            socket.writeEventsEnabled = true;
            return;
          }
        }
        socket.shutdown(SocketDirection.send);
      }

      socket.listen((event) {
        if (event == RawSocketEvent.write) more();
      });
      more();
      await settle();
      expect(at, lessThan(data.length), reason: 'nobody reads');
      final got = BytesBuilder(copy: false);
      await peer.forEach(got.add);
      expect(parts, greaterThan(1));
      final all = got.takeBytes();
      expect(all.length, data.length);
      for (var i = 0; i < data.length; i += 61) {
        if (all[i] != data[i]) fail('different at $i');
      }
    });

    test('ranges', () async {
      final (socket, peer) = await pair();
      expect(() => socket.write([1], 2), throwsRangeError);
      expect(() => socket.write([1], 0, 2), throwsRangeError);
      expect(() => socket.write([1], -1, 1), throwsRangeError);
      expect(socket.write([1, 2, 3, 4], 1, 2), 2);
      expect(socket.write(const []), 0);
      await socket.close();
      expect(await peer.expand((b) => b).toList(), [2, 3]);
    });

    test('data and its answer, a thousand times', () async {
      final (socket, peer) = await pair();
      socket.writeEventsEnabled = false;
      peer.listen(peer.add);
      final replies = StreamController<List<int>>();
      socket.listen((event) {
        if (event == RawSocketEvent.read) replies.add(socket.read()!);
      });
      final answers = StreamIterator(replies.stream);
      for (var i = 0; i < 1000; i++) {
        socket.write([i & 255, 1, 2]);
        var n = 0;
        while (n < 3) {
          await answers.moveNext();
          n += answers.current.length;
        }
        expect(answers.current.last, 2);
      }
      await socket.close();
    });
  });
}
