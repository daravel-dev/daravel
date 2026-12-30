// ClientSockets, as the native engine, is experimental (#762).
// ignore_for_file: experimental_member_use

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:daravel/daravel.dart' show ClientSockets;
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

import '../../daravel/test/support/keep_alive_timers.dart';
import '../../daravel/test/support/options_refused.dart';
import 'support/fake_redis.dart';
import 'support/no_delay.dart';
import 'support/tls.dart';

/// A server that keeps what each connection sent, chunk by chunk, and says
/// what a test tells it to.
final class _Listening {
  _Listening._(this._server) {
    _server.listen((socket) {
      noDelay(socket);
      socket.done.ignore();
      final heard = <String>[];
      connections.add((socket, heard));
      socket.listen(
        (data) => heard.add(latin1.decode(data)),
        onError: (Object _) {},
        onDone: () {
          ended++;
          socket.destroy();
        },
      );
    });
  }

  static Future<_Listening> start() async =>
      _Listening._(await ServerSocket.bind(InternetAddress.loopbackIPv4, 0));

  final ServerSocket _server;
  final List<(Socket, List<String>)> connections = [];
  int ended = 0;

  int get port => _server.port;

  void say(int connection, String reply) =>
      connections[connection].$1.add(latin1.encode(reply));

  Future<void> heard(int connection, String text) => _until(
    () =>
        connections.length > connection &&
        connections[connection].$2.join().contains(text),
  );

  Future<void> close() async {
    for (final (socket, _) in connections) {
      socket.destroy();
    }
    await _server.close();
  }
}

Future<void> _until(bool Function() met) async {
  final watch = Stopwatch()..start();
  while (!met()) {
    if (watch.elapsed > const Duration(seconds: 5)) {
      fail('It did not happen within five seconds.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
}

void main() {
  final certificates = selfSignedCertificates();
  tearDownAll(() async {
    if (certificates != null) {
      await Directory(certificates).delete(recursive: true);
    }
  });
  late _Listening server;
  late RedisClient client;

  Matcher failsWith(String text) => throwsA(
    isA<RedisConnectionException>().having(
      (error) => error.message,
      'message',
      contains(text),
    ),
  );

  setUp(() async {
    server = await _Listening.start();
    client = RedisClient(RedisConnectionConfig(port: server.port));
  });
  tearDown(() async {
    await client.close();
    await server.close();
  });

  test('the system watches a connection for a server that vanishes', () async {
    client.command(['A']).ignore();
    await server.heard(0, 'A');
    expect(keepAliveTimers(server.port), [
      isA<Duration>().having((it) => it.inSeconds, 'in', lessThanOrEqualTo(30)),
    ]);
  }, testOn: 'linux');

  test('commands leave in the order they were asked for, also those asked for '
      'while the connection opens', () async {
    final sent = [
      client.command(['A']),
      client.pipeline([
        ['B'],
        ['C'],
      ]),
      client.eval(RedisScript('return 1')),
      client.get('D'),
    ];
    // More of them in each of the turns in which the connection opens.
    var more = 0;
    while (server.connections.isEmpty || server.connections[0].$2.isEmpty) {
      sent.add(client.command(['M${more++}.']));
      await Future<void>.delayed(Duration.zero);
    }
    sent.add(client.command(['LAST']));
    await server.heard(0, 'LAST');
    final wire = server.connections[0].$2.join();
    var at = 0;
    for (final name in [
      r'$1'
          '\r\nA',
      r'$1'
          '\r\nB',
      r'$1'
          '\r\nC',
      'EVALSHA',
      r'$1'
          '\r\nD',
      for (var i = 0; i < more; i++) 'M$i.',
      'LAST',
    ]) {
      final next = wire.indexOf(name, at);
      expect(next, greaterThanOrEqualTo(at), reason: '$name in $wire');
      at = next + 1;
    }
    server.say(0, [for (var i = 0; i < 6 + more; i++) ':$i\r\n'].join());
    // GET expects text: a number is an error of its own, no one else's.
    final failed = expectLater(sent[3], throwsA(isA<TypeError>()));
    expect(await sent[0], 0);
    expect(await sent[1], [1, 2]);
    expect(await sent[2], 3);
    await failed;
    expect(await sent.last, 5 + more);
  });

  test('commands of one turn of the event loop leave in one write while '
      'replies are on their way', () async {
    final first = client.command(['FIRST']);
    await server.heard(0, 'FIRST');
    final chunks = server.connections[0].$2..clear();
    final rest = Completer<List<Object?>>();
    final sent = <Future<Object?>>[];
    for (var i = 0; i < 20; i++) {
      // Each in an event of its own, as requests are.
      Timer.run(() {
        sent.add(client.command(['N$i.']));
        if (sent.length == 20) {
          rest.complete(Future.wait(sent));
        }
      });
    }
    await server.heard(0, 'N19.');
    expect(chunks, hasLength(1));
    server.say(
      0,
      '+first\r\n${[for (var i = 0; i < 20; i++) ':$i\r\n'].join()}',
    );
    expect(await first, 'first');
    expect(await rest.future, [for (var i = 0; i < 20; i++) i]);
  });

  group('A command whose time is up', () {
    test('ends its connection, and its late reply is nobody else\'s', () async {
      final slow = client.command([
        'SLOW',
      ], timeout: const Duration(milliseconds: 60));
      final beside = client.command(['BESIDE']);
      final others = Future.wait([
        expectLater(slow, failsWith('SLOW timed out after 60ms.')),
        expectLater(beside, failsWith('Connection closed.')),
      ]);
      await server.heard(0, 'BESIDE');
      await others;
      final next = client.command(['NEXT']);
      server.say(0, '+slow\r\n+beside\r\n');
      await server.heard(1, 'NEXT');
      server.say(1, '+next\r\n');
      expect(await next, 'next');
    });

    test('is told by the first of several limits, whatever their '
        'order', () async {
      final watch = Stopwatch()..start();
      final sent = [
        for (final limit in [9000, 0, 4000, 80, 6000])
          client.command(['L$limit'], timeout: Duration(milliseconds: limit)),
      ];
      await Future.wait([
        for (final (i, command) in sent.indexed)
          expectLater(command, failsWith(i == 3 ? 'L80 timed out' : 'closed')),
      ]);
      expect(watch.elapsedMilliseconds, inInclusiveRange(79, 3900));
    });

    test('is found again after others were answered in time', () async {
      Future<Object?> ask(String name, int limit) =>
          client.command([name], timeout: Duration(milliseconds: limit));
      for (var i = 0; i < 4; i++) {
        final answered = ask('Q$i.', 650);
        await server.heard(0, 'Q$i.');
        server.say(0, '+ok\r\n');
        expect(await answered, 'ok');
      }
      final watch = Stopwatch()..start();
      final late = ask('LATE', 700);
      await expectLater(late, failsWith('LATE timed out after 700ms.'));
      // The timer of the first rings after 650ms: this one has the rest of its
      // time then, not all of it once more.
      expect(watch.elapsedMilliseconds, inInclusiveRange(699, 1340));
    });

    test('has its reply when that came while this isolate was busy, also '
        'after the limit', () async {
      final port = await _serveAfter(const Duration(milliseconds: 100));
      final client = RedisClient(RedisConnectionConfig(port: port));
      addTearDown(client.close);
      expect(await client.command(['WARM']), 'PONG');
      final sent = client.command([
        'BUSY',
      ], timeout: const Duration(milliseconds: 50));
      // Written, and then nothing is read for a while.
      await Future<void>.delayed(Duration.zero);
      sleep(const Duration(milliseconds: 250));
      expect(await sent, 'PONG');
    });

    test('has that over TLS too', () async {
      SecurityContext.defaultContext.setTrustedCertificates(
        '$certificates/cert.pem',
      );
      final port = await _serveAfter(
        const Duration(milliseconds: 100),
        certificates: certificates,
      );
      final client = RedisClient(RedisConnectionConfig(port: port, tls: true));
      addTearDown(client.close);
      expect(await client.command(['WARM']), 'PONG');
      final sent = client.command([
        'BUSY',
      ], timeout: const Duration(milliseconds: 50));
      await Future<void>.delayed(const Duration(milliseconds: 5));
      sleep(const Duration(milliseconds: 250));
      expect(await sent, 'PONG');
    }, skip: certificates == null ? 'openssl is not installed' : false);

    test('has all of its time from when it is written', () async {
      final port = await _serveAfter(const Duration(milliseconds: 20));
      final client = RedisClient(RedisConnectionConfig(port: port));
      addTearDown(client.close);
      expect(await client.command(['WARM']), 'PONG');
      final first = client.command(['FIRST']);
      await Future<void>.delayed(Duration.zero);
      // Waits for the turn of the event loop, as a reply is on its way.
      final second = client.command([
        'SECOND',
      ], timeout: const Duration(milliseconds: 100));
      await Future<void>.value();
      sleep(const Duration(milliseconds: 250));
      expect(await Future.wait([first, second]), ['PONG', 'PONG']);
    });
  });

  test('a command that cannot be written is an error of its own, and leaves '
      'nothing behind on the connection', () async {
    final first = client.command(['FIRST']);
    final broken = client.command(['BROKEN', _Broken()]);
    final last = client.command(['LAST']);
    final failed = expectLater(broken, throwsA(isA<StateError>()));
    await server.heard(0, 'LAST');
    expect(server.connections[0].$2.join(), isNot(contains('BROKEN')));
    server.say(0, '+1\r\n+2\r\n');
    expect(await Future.wait([first, last]), ['1', '2']);
    await failed;
  });

  test('a value larger than the socket takes at once goes out whole, and '
      'commands sent meanwhile follow it', () async {
    final value = Uint8List(24 << 20)..fillRange(0, 24 << 20, 0x61);
    var heard = 0;
    final held = Completer<void>();
    final slow = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(slow.close);
    var tail = '';
    late StreamSubscription<Uint8List> reading;
    addTearDown(() => reading.cancel());
    slow.listen((socket) async {
      addTearDown(socket.destroy);
      reading = socket.listen((data) {
        heard += data.length;
        tail = (tail + latin1.decode(data));
        tail = tail.substring(tail.length > 100 ? tail.length - 100 : 0);
        if (tail.contains('AFTER')) {
          socket.add(latin1.encode('+OK\r\n+after\r\n'));
        }
      })..pause();
      await held.future;
      reading.resume();
    });
    final writer = RedisClient(
      RedisConnectionConfig(
        port: slow.port,
        commandTimeout: const Duration(seconds: 30),
      ),
    );
    addTearDown(writer.close);
    final large = writer.set('k', value);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    final after = writer.command(['AFTER']);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    held.complete();
    expect(await large, isTrue);
    expect(await after, 'after');
    expect(
      heard,
      encodeCommand(['SET', 'k', value]).length +
          encodeCommand(['AFTER']).length,
    );
  });

  test('a script unknown to the server and to the master after it is sent '
      'as it is', () async {
    final redis = await FakeRedis.listen();
    addTearDown(redis.stop);
    final client = RedisClient(RedisConnectionConfig(port: redis.port));
    addTearDown(client.close);
    await client.command(['PING']);
    final before = redis.connections;
    redis.answer = (args, connection) => switch (args.first) {
      _ when connection <= before =>
        "-READONLY You can't write against a read only replica.",
      'EVALSHA' => '-NOSCRIPT No matching script.',
      'EVAL' => ':7',
      _ => null,
    };
    expect(await client.eval(RedisScript('return 7')), 7);
    expect(redis.commands, ['PING', 'EVALSHA', 'EVALSHA', 'EVAL']);
  });

  group('ClientSockets', () {
    tearDown(() => ClientSockets.use(null));

    test('opens a connection without TLS, and lets go of one that comes too '
        'late', () async {
      final asked = <String>[];
      final gate = Completer<void>();
      ClientSockets.use((host, port, {timeout}) async {
        asked.add('$host:$port');
        if (asked.length == 1) {
          await gate.future;
        }
        return RawSocket.connect(host, port, timeout: timeout);
      });
      final hasty = RedisClient(
        RedisConnectionConfig(
          port: server.port,
          connectTimeout: const Duration(milliseconds: 100),
        ),
      );
      addTearDown(hasty.close);
      await expectLater(
        hasty.command(['EARLY']),
        failsWith('the TCP connect did not finish within 100ms'),
      );
      gate.complete();
      await _until(() => server.ended == 1);
      final sent = hasty.command(['ASKED']);
      await server.heard(1, 'ASKED');
      server.say(1, '+ok\r\n');
      expect(await sent, 'ok');
      expect(asked, List.filled(2, '127.0.0.1:${server.port}'));
    });

    test('a socket that takes no option is one all the same, and the end of '
        'its server is a RedisConnectionException', () async {
      final sockets = <OptionsRefused>[];
      ClientSockets.use((host, port, {timeout}) async {
        final socket = await RawSocket.connect(host, port, timeout: timeout);
        sockets.add(OptionsRefused(socket));
        return sockets.last;
      });
      final client = RedisClient(RedisConnectionConfig(port: server.port));
      addTearDown(client.close);
      final sent = client.command(['FIRST']);
      await server.heard(0, 'FIRST');
      server.say(0, '+ok\r\n');
      expect(await sent, 'ok');
      expect(sockets.single.refused, greaterThan(0));
      final lost = expectLater(
        client.command(['SECOND']),
        throwsA(isA<RedisConnectionException>()),
      );
      await server.heard(0, 'SECOND');
      server.connections.single.$1.destroy();
      await lost;
    });

    test('does not open one with TLS', () async {
      final told = <String>[];
      ClientSockets.use(
        (host, port, {timeout}) => fail('asked for a TLS connection'),
        log: told.add,
      );
      final secure = RedisClient(
        RedisConnectionConfig(
          port: server.port,
          tls: true,
          connectTimeout: const Duration(milliseconds: 200),
        ),
      );
      addTearDown(secure.close);
      await expectLater(
        secure.command(['PING']),
        failsWith('the TLS handshake did not finish'),
      );
      expect(told.single, contains('Redis'));
    }, skip: certificates == null ? 'openssl is not installed' : false);
  });
}

final class _Broken {
  @override
  String toString() => throw StateError('no text');
}

/// A server in an isolate of its own, which this one cannot hold up: it says
/// `PONG` to each command [wait] after it came. Gives its port.
Future<int> _serveAfter(Duration wait, {String? certificates}) async {
  final ports = ReceivePort();
  final isolate = await Isolate.spawn(_answer, (
    ports.sendPort,
    wait,
    certificates,
  ));
  addTearDown(isolate.kill);
  return await ports.first as int;
}

Future<void> _answer((SendPort, Duration, String?) of) async {
  final (ready, wait, certificates) = of;
  final Stream<Socket> server;
  final int port;
  if (certificates == null) {
    final plain = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    (server, port) = (plain, plain.port);
  } else {
    final secure = await SecureServerSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
      SecurityContext()
        ..useCertificateChain('$certificates/cert.pem')
        ..usePrivateKey('$certificates/key.pem'),
    );
    (server, port) = (secure, secure.port);
  }
  server.listen((socket) {
    noDelay(socket);
    socket.done.ignore();
    final decoder = RespDecoder(
      (_) => Timer(wait, () => socket.add(latin1.encode('+PONG\r\n'))),
    );
    socket.listen(decoder.add, onError: (Object _) {});
  });
  ready.send(port);
}
