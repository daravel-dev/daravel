// What a client may rely on in a RawSocket, checked on dart:io's and on the
// native core's: the drivers do not know which one they have.
// ignore_for_file: cancel_subscriptions, close_sinks
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel_native/native_core.dart';
import 'package:daravel_native/src/core/core.dart' show CoreSocketEvents;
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
  group(
    'dart:io',
    () => contract(
      RawSocket.connect,
      isDartIoOnWindows: Platform.isWindows,
      isDartIoOnMacOS: Platform.isMacOS,
    ),
  );
  group(
    'the native core',
    () => contract(
      (host, port, {timeout}) =>
          CoreSocket.connect(core!, host, port, timeout: timeout),
    ),
    skip: core == null ? 'No library of the core in this build.' : false,
  );

  group('over a Unix socket,', () {
    group('dart:io', () => contract(RawSocket.connect, isUnix: true));
    group('the native core', () {
      Future<RawSocket> connect(Object host, int port, {Duration? timeout}) =>
          CoreSocket.connect(core!, host, port, timeout: timeout);
      contract(connect, isUnix: true);
      unixConnects(connect);
    }, skip: core == null ? 'No library of the core in this build.' : false);
  }, testOn: 'linux');

  test(
    'whatever is done in turn, both say the same',
    () async {
      const scripts = [
        ('reads', ['peer sends', 'peer ends', 'send']),
        ('reads', ['receive', 'send']),
        ('reads', ['send', 'receive']),
        ('reads', ['not reading', 'receive', 'send', 'reading']),
        ('reads', ['not reading', 'send', 'receive', 'reading']),
        ('reads', ['peer sends', 'receive', 'peer sends', 'send']),
        ('reads', ['pause', 'peer sends', 'receive', 'send', 'resume']),
        ('reads', ['pause', 'send', 'receive', 'resume']),
        ('reads', ['pause', 'peer sends', 'peer ends', 'resume', 'send']),
        ('reads', ['not reading', 'peer sends', 'peer ends', 'reading']),
        ('reads', ['peer ends', 'write', 'receive', 'send']),
        ('reads a part', ['peer sends', 'peer ends', 'send']),
        ('reads a part', ['not reading', 'peer sends', 'receive', 'reading']),
        ('reads later', ['peer sends', 'peer ends', 'send']),
        ('reads later', ['peer sends', 'peer sends', 'send', 'peer ends']),
        ('reads a part later', ['peer sends', 'peer ends', 'send']),
        ('reads a part later', ['peer sends', 'receive', 'send']),
        ('reads a part later', ['pause', 'peer sends', 'resume', 'peer ends']),
      ];
      final played = [
        for (final (how, script) in scripts)
          (
            play(RawSocket.connect, how, script),
            play(
              (host, port, {timeout}) =>
                  CoreSocket.connect(core!, host, port, timeout: timeout),
              how,
              script,
            ),
          ),
      ];
      for (final (i, both) in played.indexed) {
        final (theirs, ours) = await both.wait;
        expect(ours, theirs, reason: '${scripts[i]}');
      }
    },
    testOn: 'linux',
    skip: core == null ? 'No library of the core.' : false,
  );

  /// A listener whose queue is full: it answers no handshake.
  Future<RawServerSocket> silence() async {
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
    await settle();
    return silent;
  }

  test(
    'a port that is none goes to nobody, whoever asks the core',
    () async {
      final server = await ServerSocket.bind('127.0.0.1', 0);
      addTearDown(server.close);
      final events = CoreSocketEvents(
        opened: (_, _) {},
        data: (_) {},
        ended: (_) {},
        written: () {},
      );
      for (final port in [server.port + 65536, server.port - 65536]) {
        final refuses = throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            'Invalid port $port',
          ),
        );
        const time = Duration(seconds: 1);
        final address = server.address;
        expect(() => core!.connectSocket(address, port, time, events), refuses);
        expect(
          () => CoreSocket.connectAny(core!, [address], port, time),
          refuses,
        );
      }
    },
    testOn: 'linux',
    skip: core == null ? 'No library of the core.' : false,
  );

  group(
    'the time to connect',
    () {
      final timedOut = throwsA(
        isA<SocketException>().having((e) => e.osError?.errorCode, 'code', 110),
      );

      test('is over: no other address of the name is tried', () async {
        final silent = await silence();
        final server = await ServerSocket.bind('127.0.0.3', silent.port);
        addTearDown(server.close);
        var came = 0;
        server.listen((peer) {
          came++;
          peer.destroy();
        });
        await expectLater(
          CoreSocket.connect(
            core!,
            'both',
            silent.port,
            timeout: const Duration(milliseconds: 100),
            lookup: (_) async => [silent.address, server.address],
          ),
          timedOut,
        );
        await Future<void>.delayed(const Duration(milliseconds: 400));
        expect(came, 0);
      });

      test('is over: a full Unix socket is not asked again', () async {
        final server = await RawServerSocket.bind(unixAddress(), 0, backlog: 1);
        addTearDown(server.close);
        final sockets = [
          for (var i = 0; i < 2; i++)
            await RawSocket.connect(server.address, 0),
        ];
        final ended = expectLater(
          CoreSocket.connect(
            core!,
            server.address,
            0,
            timeout: const Duration(milliseconds: 150),
          ),
          timedOut,
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
        // There is room before the connect looks again, and it is too late then.
        server.listen((peer) => peer.close());
        sleep(const Duration(milliseconds: 300));
        await ended;
        for (final socket in sockets) {
          await socket.close();
        }
      });

      test('is over before the first attempt: nobody is called', () async {
        final server = await RawServerSocket.bind(unixAddress(), 0);
        addTearDown(server.close);
        final tcp = await ServerSocket.bind('127.0.0.1', 0);
        addTearDown(tcp.close);
        for (final (address, port) in [
          (server.address, 0),
          (tcp.address, tcp.port),
        ]) {
          await expectLater(
            CoreSocket.connect(core!, address, port, timeout: Duration.zero),
            timedOut,
          );
        }
      });

      test('runs from the call, also while the isolate is busy', () async {
        final silent = await silence();
        final watch = Stopwatch()..start();
        final ended = expectLater(
          CoreSocket.connect(
            core!,
            silent.address,
            silent.port,
            timeout: const Duration(seconds: 1),
          ),
          timedOut,
        );
        sleep(const Duration(milliseconds: 1200));
        await ended;
        expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
      });

      test(
        'ran out while the isolate was busy, and the connection is there: it '
        'is given out',
        () async {
          final server = await ServerSocket.bind('127.0.0.1', 0);
          addTearDown(server.close);
          final socket = CoreSocket.connect(
            core!,
            server.address,
            server.port,
            timeout: const Duration(milliseconds: 50),
          );
          sleep(const Duration(milliseconds: 150));
          await (await socket).close();
        },
      );
    },
    testOn: 'linux',
    skip: core == null ? 'No library of the core.' : false,
  );

  test(
    'a core that fails as it is given the first attempt: the second one that '
    'is there is the answer, and nobody calls the third',
    () async {
      final own = NativeCore.open()!..log = (_) {};
      addTearDown(own.close);
      final silent = await silence();
      final second = await ServerSocket.bind('127.0.0.3', silent.port);
      addTearDown(second.close);
      final third = await ServerSocket.bind('127.0.0.4', silent.port);
      addTearDown(third.close);
      final came = StreamIterator(third);
      own.fail();
      final socket = await CoreSocket.connectAny(
        own,
        [silent.address, second.address, third.address],
        silent.port,
        const Duration(seconds: 10),
      );
      expect(socket.remoteAddress.address, '127.0.0.3');
      // Longer than an address has for itself. Who came would be in the queue
      // before this one.
      await Future<void>.delayed(const Duration(milliseconds: 400));
      final last = await RawSocket.connect(third.address, third.port);
      expect(await came.moveNext(), isTrue);
      expect(came.current.remotePort, last.port);
      came.current.destroy();
      await last.close();
      await socket.close();
    },
    testOn: 'linux',
    skip: core == null ? 'No library of the core.' : false,
  );

  test(
    'a name whose first address is silent is there soon',
    () async {
      final silent = await silence();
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

/// What a socket says while [script] is done to it, one after the other, and
/// how many bytes its listener got, which reads as [how] says.
Future<String> play(Connect connect, String how, List<String> script) async {
  final server = await RawServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final socket = await connect(server.address, server.port);
  final peer = await server.first;
  peer.readEventsEnabled = false;
  final heard = peer.listen((_) {}, onError: (Object _) {});
  final said = <String>[];
  var bytes = 0;
  void say(String word) {
    if (said.isEmpty || said.last != word) said.add(word);
  }

  void read([int? most]) => bytes += socket.read(most)?.length ?? 0;
  final events = socket.listen(
    (event) {
      say('$event'.split('.').last);
      if (event != RawSocketEvent.read) return;
      switch (how) {
        case 'reads':
          read();
        case 'reads a part':
          read(2);
        case 'reads later':
          scheduleMicrotask(read);
        case 'reads a part later':
          scheduleMicrotask(() => read(2));
      }
    },
    onError: (Object _) => say('error'),
    onDone: () => say('done'),
  );
  await settle();
  for (final step in script) {
    switch (step) {
      case 'peer sends':
        peer.write([1, 2, 3, 4, 5]);
      case 'peer ends':
        peer.shutdown(SocketDirection.send);
      case 'write':
        socket.write([1]);
      case 'receive':
        socket.shutdown(SocketDirection.receive);
      case 'send':
        socket.shutdown(SocketDirection.send);
      case 'not reading' || 'reading':
        socket.readEventsEnabled = step == 'reading';
      case 'pause':
        events.pause();
      case 'resume':
        events.resume();
    }
    await settle();
  }
  await settle();
  final all = '${said.join(', ')}: $bytes bytes';
  await events.cancel();
  await heard.cancel();
  await server.close();
  return all;
}

/// The path of a socket in a directory of its own.
InternetAddress unixAddress() {
  final directory = Directory.systemTemp.createTempSync('daravel_unix_');
  addTearDown(() => directory.deleteSync(recursive: true));
  return InternetAddress('${directory.path}/s', type: InternetAddressType.unix);
}

/// What a client of a Unix socket meets as it connects. `dart:io` gives out a
/// socket that is not connected when the queue of the server is full.
void unixConnects(Connect connect) {
  /// A server whose queue has room for two.
  Future<(RawServerSocket, List<RawSocket>)> full() async {
    final server = await RawServerSocket.bind(unixAddress(), 0, backlog: 1);
    addTearDown(server.close);
    return (
      server,
      [for (var i = 0; i < 2; i++) await connect(server.address, 5432)],
    );
  }

  test('a full queue: the connect waits for its place', () async {
    final (server, before) = await full();
    var isThere = false;
    final next = [
      for (var i = 0; i < 5; i++)
        connect(server.address, 5432, timeout: const Duration(seconds: 10)),
    ];
    unawaited(Future.wait(next).then((_) => isThere = true));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(isThere, isFalse);
    final peers = <RawSocket>[];
    final (all, got) = (Completer<void>(), Completer<Uint8List?>());
    server.listen((peer) {
      peers.add(peer);
      if (peers.length == 7) all.complete();
      peer.listen((event) {
        if (event == RawSocketEvent.read) got.complete(peer.read());
      });
    });
    final sockets = await Future.wait(next);
    sockets.first.write([1, 2, 3]);
    expect(await got.future, [1, 2, 3]);
    // The server may take the last of them after it has read from the first.
    await all.future.timeout(const Duration(seconds: 10), onTimeout: () {});
    expect(peers, hasLength(7));
    for (final socket in [...before, ...sockets, ...peers]) {
      await socket.close();
    }
  });

  test('a queue that stays full ends at the timeout', () async {
    final (server, before) = await full();
    final watch = Stopwatch()..start();
    await expectLater(
      connect(server.address, 5432, timeout: const Duration(milliseconds: 300)),
      throwsA(
        isA<SocketException>()
            .having((e) => e.osError?.errorCode, 'errorCode', 110)
            .having((e) => e.message, 'message', contains(server.address.host)),
      ),
    );
    expect(watch.elapsedMilliseconds, inInclusiveRange(290, 3000));
    for (final socket in before) {
      await socket.close();
    }
  });

  test('a name without a file and a path that is too long are for dart:io, '
      'as is its error', () async {
    final name = InternetAddress(
      '@daravel-$pid-${DateTime.now().microsecondsSinceEpoch}',
      type: InternetAddressType.unix,
    );
    final server = await ServerSocket.bind(name, 0);
    addTearDown(server.close);
    await (await connect(name, 0)).close();
    final long = InternetAddress(
      '/tmp/${'x' * 120}',
      type: InternetAddressType.unix,
    );
    Future<Object> error(Connect connect) => connect(
      long,
      1,
    ).then<Object>((socket) => socket, onError: (Object e) => e);
    final (ours, theirs) = (
      await error(connect),
      await error(RawSocket.connect),
    );
    expect('$ours', allOf('$theirs', contains('length of path')));
  });

  test('what is no path of a file: an error that names it', () async {
    final there = unixAddress();
    final server = await ServerSocket.bind(there, 0);
    addTearDown(server.close);
    // Up to its NUL it would be the file of another server.
    final cut = '${there.address}\u0000b';
    Future<RawSocket> given(Object host, int port, {Duration? timeout}) =>
        CoreSocket.connectAny(
          testCore()!,
          [host as InternetAddress],
          port,
          const Duration(seconds: 5),
        );
    final paths = [
      for (final path in ['', cut, '\u0000name'])
        for (final connect in [connect, given]) (path, connect),
      // `connect` leaves these to dart:io.
      ('@name', given),
      for (final length in [108, 255, 256, 300])
        ('/'.padRight(length, 'x'), given),
    ];
    for (final (path, connect) in paths) {
      await expectLater(
        connect(InternetAddress(path, type: InternetAddressType.unix), 1),
        throwsA(
          isA<SocketException>()
              .having((e) => e.message, 'message', contains("'$path'"))
              .having((e) => e.osError?.errorCode, 'errorCode', 22),
        ),
      );
    }
  });
}

/// With [isDartIoOnWindows] some of it is otherwise. `dart:io` takes 64 KiB in
/// a write there, and nothing until those are out; it reads one packet ahead;
/// and it tells no error of a reset that meets a write under way. The system
/// itself throws away what is unread when a reset comes. So the clients go by
/// what `write` returns (their tests with `WritesInParts`), and are done with
/// `readClosed`.
///
/// [isDartIoOnMacOS]: once both sides have ended, the system keeps no error of
/// a reset (XNU's `tcp_input`, `TCPS_LAST_ACK`), and `dart:io` has none to tell.
/// The core ends its side only when all is sent, so there the system still has
/// one. Our clients take `readClosed` as they take an error: it is the end.
/// And what waits there unread is thrown away when the client ends its reading,
/// but `dart:io` goes on telling of it, in microtasks: nothing else runs then.
void contract(
  Connect connect, {
  bool isUnix = false,
  bool isDartIoOnWindows = false,
  bool isDartIoOnMacOS = false,
}) {
  final onlyTcp = isUnix ? 'of TCP' : null;
  late ServerSocket server;
  late StreamIterator<Socket> accepted;
  final peers = <Socket>[];

  setUp(() async {
    server = await ServerSocket.bind(
      isUnix ? unixAddress() : InternetAddress.loopbackIPv4,
      0,
    );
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

  /// A peer that is a RawSocket too: it reads and writes at once.
  Future<(RawSocket, RawSocket)> rawPair() async {
    final raw = await RawServerSocket.bind(
      isUnix ? unixAddress() : InternetAddress.loopbackIPv4,
      0,
    );
    final socket = await connect(raw.address, raw.port);
    final peer = await raw.first;
    if (!isUnix) peer.setOption(SocketOption.tcpNoDelay, true);
    addTearDown(peer.close);
    addTearDown(socket.close);
    return (socket, peer);
  }

  Future<(RawSocket, Socket)> pair() async {
    final socket = await connect(server.address, server.port);
    await accepted.moveNext();
    final peer = accepted.current;
    if (!isUnix) peer.setOption(SocketOption.tcpNoDelay, true);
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
  }, skip: onlyTcp);

  test('the path, at both ends', () async {
    final (socket, _) = await pair();
    expect(socket.remoteAddress, server.address);
    expect(socket.address, server.address);
    expect(socket.address.type, InternetAddressType.unix);
    expect([socket.port, socket.remotePort], [0, 0]);
    await socket.close();
  }, skip: isUnix ? null : 'of Unix sockets');

  test('no file, or nobody listens on it: an error with the path', () async {
    final path = server.address.address;
    Matcher fails(int code, String text) => throwsA(
      isA<SocketException>()
          .having((e) => e.osError?.errorCode, 'errorCode', code)
          .having((e) => '$e', 'text', allOf(contains(text), contains(path))),
    );
    final file = File('$path-file')..writeAsStringSync('');
    await expectLater(
      connect(InternetAddress(file.path, type: InternetAddressType.unix), 5432),
      fails(111, 'Connection refused'),
    );
    await server.close();
    await expectLater(
      connect(server.address, 5432),
      fails(2, 'No such file or directory'),
    );
  }, skip: isUnix ? null : 'of Unix sockets');

  test('the peer leaves with something unread, or before it is written: what '
      'it said, an error, the end', () async {
    for (final isUnread in [true, false]) {
      final (socket, peer) = await pair();
      final heard = Heard(socket);
      await heard.says('write');
      if (isUnread) socket.write([1]);
      await settle();
      peer.add([1, 2, 3]);
      await settle();
      peer.destroy();
      if (!isUnread) {
        await heard.says('readClosed');
        expect(socket.write([1]), anyOf(0, 1));
      }
      await heard.says('done');
      expect(heard.once, [
        'write',
        'read',
        if (!isUnread) 'readClosed',
        'error',
        'closed',
        'done',
      ]);
      expect(heard.bytes.takeBytes(), [1, 2, 3]);
    }
  }, skip: isUnix ? null : 'of Unix sockets');

  test('a name', () async {
    final socket = await connect('localhost', server.port);
    expect(socket.remoteAddress.address, '127.0.0.1');
    await socket.close();
  }, skip: onlyTcp);

  test(
    'nobody listens there',
    () async {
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
    },
    testOn: 'linux',
    skip: onlyTcp,
  );

  test('a port that is none: an error that says so, and nobody is '
      'called', () async {
    for (final port in [server.port + 65536, server.port - 65536, 65536, -1]) {
      await expectLater(
        () => connect(server.address, port),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            'Invalid port $port',
          ),
        ),
      );
    }
    final (socket, _) = await pair();
    // It would have been in the queue before this one.
    if (!isUnix) expect(accepted.current.remotePort, socket.port);
    await socket.close();
  });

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
  }, skip: onlyTcp);

  test(
    'a connect nobody answers ends at its timeout',
    () async {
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
            .having(
              (e) => e.message,
              'message',
              startsWith('Connection timed'),
            ),
      );
      expect(watch.elapsedMilliseconds, inInclusiveRange(290, 3000));
    },
    testOn: 'linux',
    skip: onlyTcp,
  );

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

  test('both sides ended by the client, its reading first, while it does not '
      'read: the end is told when it does', () async {
    final (socket, peer) = await pair();
    final heard = Heard(socket);
    await heard.says('write');
    socket.readEventsEnabled = false;
    peer.add([1, 2, 3]);
    await settle();
    socket
      ..shutdown(SocketDirection.receive)
      ..shutdown(SocketDirection.send);
    await settle();
    expect(heard.said, ['write']);
    socket.readEventsEnabled = true;
    await heard.says('done');
    expect(heard.once, ['write', 'read', 'readClosed', 'closed', 'done']);
    expect(heard.bytes.takeBytes(), [1, 2, 3]);
  }, skip: isDartIoOnMacOS ? 'it asks for ever for what is gone' : null);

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
    final written = socket.write(Uint8List(100000));
    expect(written, isDartIoOnWindows ? 65536 : 100000);
    await socket.close();
    expect(await peer.fold<int>(0, (n, b) => n + b.length), written);
  });

  test('cancelling the subscription closes the socket', () async {
    final (socket, peer) = await pair();
    final heard = Heard(socket);
    await heard.says('write');
    await heard.subscription.cancel();
    expect(await peer.isEmpty, isTrue);
    expect(socket.write([1]), 0);
  });

  test(
    'the peer resets: an error, then the end',
    () async {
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
    },
    testOn: 'linux',
    skip: onlyTcp,
  );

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

  group('the peer reads what it finds, says its last and leaves, while '
      'something waits for it:', () {
    /// How much it said: a server on this machine more than the client takes
    /// without reading, where its system has the room.
    Future<(RawSocket, Heard, int)> left({required bool isPaused}) async {
      final (socket, peer) = await rawPair();
      final heard = Heard(socket);
      await heard.says('write');
      while (socket.write(Uint8List(1 << 20)) > 0) {
        await settle();
      }
      isPaused ? heard.subscription.pause() : socket.readEventsEnabled = false;
      peer.writeEventsEnabled = false;
      const most = 400000;
      var said = 0;
      for (var i = 0; i < 6; i++) {
        said += peer.write(Uint8List(most - said));
        await settle();
      }
      expect(said, greaterThan(100000));
      final hasRead = Completer<void>();
      peer.listen((event) {
        if (event != RawSocketEvent.read) return;
        while (peer.available() > 0) {
          peer.read();
        }
        if (!hasRead.isCompleted) hasRead.complete();
      }, onError: (_) {});
      await hasRead.future;
      await peer.close();
      await settle();
      return (socket, heard, said);
    }

    for (final isPaused in [true, false]) {
      test('all of it comes, ${isPaused ? 'paused' : 'not reading'}', () async {
        final (socket, heard, said) = await left(isPaused: isPaused);
        expect(heard.bytes.length, 0);
        isPaused
            ? heard.subscription.resume()
            : socket.readEventsEnabled = true;
        await heard.until(
          () => heard.said.any(const {'readClosed', 'error'}.contains),
        );
        // dart:io on macOS may say that the peer is gone before what is
        // unread, which is lost then.
        expect(
          heard.bytes.length,
          isDartIoOnMacOS ? lessThanOrEqualTo(said) : said,
        );
        // One that wrote nothing more hears of a plain end from dart:io.
        socket.write([1]);
        socket.write([1]);
        await heard.says('done');
        expect(heard.once.skip(heard.once.indexOf('error')), [
          'error',
          'closed',
          'done',
        ]);
      }, skip: isDartIoOnWindows ? 'a reset throws away what is unread' : null);
    }

    test('the writer hears of it without reading, at once or when it writes '
        'again', () async {
      final (socket, heard, _) = await left(isPaused: false);
      socket.writeEventsEnabled = true;
      // dart:io on macOS may say at once that the peer is gone.
      await heard.until(
        () =>
            heard.said.where((w) => w == 'write').length > 1 ||
            isDartIoOnMacOS && heard.said.contains('error'),
      );
      // The first may still find room in the system, and on Windows the
      // second one of dart:io does when the peer had read all before it left.
      for (var i = 0; i < (isDartIoOnWindows ? 20 : 2); i++) {
        if (heard.said.contains('error')) break;
        socket.write([1]);
        await settle();
      }
      await heard.says('done');
      expect(heard.once.skip(1), ['error', 'closed', 'done']);
    });

    test('nobody reads, and nobody wants to', () async {
      final (socket, heard, _) = await left(isPaused: false);
      socket.shutdown(SocketDirection.receive);
      socket.write([1]);
      await settle();
      socket.write([1]);
      await heard.says('done');
    });
  });

  test('a write that fails ends the socket, and what is unread goes', () async {
    final (socket, peer) = await rawPair();
    final heard = Heard(socket);
    await heard.says('write');
    socket.readEventsEnabled = false;
    peer.write(Uint8List(1000));
    await peer.close();
    await settle();
    // The system may take the first, and refuse it later.
    socket.write([1]);
    expect(socket.read(100), hasLength(100));
    await settle();
    expect(socket.write([1]), 0);
    await heard.says('done');
    expect(heard.once, ['write', 'error', 'closed', 'done']);
    expect(socket.read(), isNull);
  });

  test('both sides ended, and the peer leaves without what waited for it: '
      'that is told, whoever read first', () async {
    final (socket, peer) = await rawPair();
    final heard = Heard(socket);
    await heard.says('write');
    while (socket.write(Uint8List(1 << 20)) > 0) {
      await settle();
    }
    socket.readEventsEnabled = false;
    peer
      ..write(Uint8List(1000))
      ..shutdown(SocketDirection.send);
    await settle();
    socket.shutdown(SocketDirection.send);
    await settle();
    await peer.close();
    await settle();
    socket.readEventsEnabled = true;
    await heard.says('done');
    // dart:io says so before what is unread, which is lost then. On Windows it
    // may say either.
    expect(heard.once.skip(heard.once.length - 3), [
      if (isDartIoOnWindows)
        anyOf('readClosed', 'error')
      else
        isDartIoOnMacOS ? 'readClosed' : 'error',
      'closed',
      'done',
    ]);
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
      if (socket.available() == 0 || isDartIoOnWindows) {
        // dart:io looks at the kernel only when it tells, and on Windows it
        // has the first packet.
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

    test('a listener that reads a part later is told of the rest', () async {
      final (socket, peer) = await rawPair();
      socket.writeEventsEnabled = false;
      final got = <int>[];
      final (hasAll, ended) = (Completer<void>(), Completer<void>());
      socket.listen((event) {
        if (event == RawSocketEvent.readClosed) ended.complete();
        if (event != RawSocketEvent.read) return;
        scheduleMicrotask(() {
          got.addAll(socket.read(2) ?? const []);
          if (got.length == 5 && !hasAll.isCompleted) hasAll.complete();
        });
      });
      peer.write([1, 2, 3, 4, 5]);
      // Nothing else comes that would tell of the rest.
      await hasAll.future.timeout(const Duration(seconds: 10));
      expect(got, [1, 2, 3, 4, 5]);
      peer.shutdown(SocketDirection.send);
      await ended.future.timeout(const Duration(seconds: 10));
    });

    test('a listener that reads later hears of the end', () async {
      final (socket, peer) = await rawPair();
      final (witness, itsPeer) = await rawPair();
      socket
        ..writeEventsEnabled = false
        ..readEventsEnabled = false;
      final said = <String>[];
      final got = <int>[];
      final ended = Completer<void>();
      socket.listen((event) {
        said.add('$event'.split('.').last);
        if (event == RawSocketEvent.readClosed) ended.complete();
        if (event != RawSocketEvent.read) return;
        scheduleMicrotask(() => got.addAll(socket.read() ?? const []));
      });
      peer
        ..write([1, 2, 3])
        ..shutdown(SocketDirection.send);
      // What comes after both, on another connection, says that they are there.
      itsPeer.write([4]);
      await Heard(witness).says('read');
      expect(said, isEmpty);
      socket.readEventsEnabled = true;
      await ended.future.timeout(const Duration(seconds: 10));
      expect(got, [1, 2, 3]);
      await settle();
      expect(said.last, 'readClosed');
      expect(said.where((word) => word == 'readClosed'), hasLength(1));
    });

    test('a listener that stops reading makes the peer wait', () async {
      final (socket, peer) = await pair();
      socket.writeEventsEnabled = false;
      final heard = Heard(socket);
      heard.subscription.pause();
      const size = 64 << 20;
      var isSent = false;
      peer.add(Uint8List(size));
      final sent = peer.flush().then((_) => isSent = true);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      // Whoever kept what nobody reads would have taken all of it.
      expect(isSent, isFalse);
      heard.subscription.resume();
      await heard.until(() => heard.bytes.length == size);
      // The system may tell the peer a moment after the listener has it.
      await sent.timeout(const Duration(seconds: 10));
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

    test('a peer that reads, and a write before that is known', () async {
      final (socket, peer) = await rawPair();
      socket.writeEventsEnabled = false;
      const size = 4 << 20;
      final data = Uint8List.fromList(List.generate(size, (i) => i % 251));
      var at = 0;
      void write(int most) {
        while (at < size && most > 0) {
          final n = socket.write(data, at, min(most, size - at));
          at += n;
          most -= n;
          if (n == 0) {
            socket.writeEventsEnabled = true;
            return;
          }
        }
      }

      socket.listen((event) {
        if (event == RawSocketEvent.write) write(240 << 10);
      });
      final got = BytesBuilder(copy: false);
      peer.listen((event) {
        if (event != RawSocketEvent.read) return;
        while (peer.available() > 0) {
          got.add(peer.read()!);
        }
        // Nobody could tell the writer yet that there is room again.
        write(8 << 10);
      });
      // One write, more than the system has room for on a Unix socket, and
      // less than makes the writer wait.
      write(240 << 10);
      final end = Stopwatch()..start();
      while (got.length < size && end.elapsed < const Duration(seconds: 10)) {
        await settle();
      }
      expect((got.length, at), (size, size));
      expect(got.takeBytes(), data);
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
