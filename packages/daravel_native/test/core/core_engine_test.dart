// The engine on its own core, as an application gets it: chosen by
// HTTP_NATIVE_BACKEND or by what the build has, and what happens where the build has no library.
// ignore_for_file: experimental_member_use
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_native/daravel_native.dart';
import 'package:daravel_native/native_core.dart';
import 'package:daravel_native/src/preflight.dart';
import 'package:test/test.dart';

import '../support/backend.dart';

void main() {
  tearDown(() => ClientSockets.use(null));

  Future<(ServerEngine, MemoryHandler)> serve({
    String? backend = 'core',
    Duration? maxQueueDelay,
    void Function(Router router)? routes,
  }) async {
    final memory = MemoryHandler();
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withNativeEngine()
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'DARAVEL_ENGINE': 'native',
          'HTTP_NATIVE_BACKEND': backend ?? '',
        })
        .withLogLevel(LogLevel.critical)
        .withRouting(
          apiPrefix: '',
          api: (router) {
            router.get('/hello', (request) => Response.text('Hello'));
            routes?.call(router);
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    final server = ServerEngine(
      app,
      ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        engine: 'native',
        maxQueueDelay: maxQueueDelay,
        drainGrace: const Duration(milliseconds: 50),
        shutdownTimeout: const Duration(seconds: 1),
      ),
      kernel: app.kernel,
      logger: Logger(handlers: [memory]),
    );
    await server.start();
    addTearDown(() => server.stop(force: true));
    return (server, memory);
  }

  Future<String> get(int port, String path, {bool close = true}) async {
    final socket = await Socket.connect('127.0.0.1', port);
    socket.write(
      'GET $path HTTP/1.1\r\nHost: a\r\n${close ? 'Connection: close\r\n' : ''}'
      '\r\n',
    );
    final answer = await utf8.decodeStream(socket);
    socket.destroy();
    return answer;
  }

  test('HTTP_NATIVE_BACKEND names no backend: an error at the start', () {
    expect(
      serve(backend: 'cores'),
      throwsA(
        isA<ConfigException>().having(
          (error) => error.message,
          'message',
          contains('use core or relic, or leave it out'),
        ),
      ),
    );
  });

  /// What the start says of a library that nobody named.
  Iterable<String> choice(MemoryHandler memory) => [
    for (final record in memory.records)
      if (record.message.contains('HTTP_NATIVE_BACKEND is not set'))
        record.message,
  ];

  if (testCore() == null) {
    test(
      'nobody names one: relic, said at the start with the reason',
      () async {
        final (server, memory) = await serve(backend: null);
        expect(server.engineName, 'native');
        expect(
          choice(memory).single,
          allOf(contains('takes relic_native'), contains('core_lib')),
        );
        expect(ClientSockets.openerFor('127.0.0.1', client: 'test'), isNull);
        final (_, named) = await serve(backend: 'relic');
        expect(choice(named), isEmpty);
      },
      skip: nativeUnavailableReason(),
    );

    test('a build without the library: one warning, dart:io for HTTP and '
        'for the database sockets', () async {
      final (server, memory) = await serve();
      expect(server.engineName, 'io');
      final (second, again) = await serve();
      expect(second.engineName, 'io');
      expect(
        [
          for (final record in [...memory.records, ...again.records])
            if (record.message.startsWith('DARAVEL_ENGINE=native: '))
              record.message,
        ],
        [
          allOf(
            contains("Daravel's own native core (experimental)"),
            contains('`hooks: user_defines: daravel_native:`'),
            endsWith('Serving with dart:io.'),
          ),
        ],
      );
      expect(await get(server.port!, '/hello'), endsWith('Hello'));
      expect(ClientSockets.openerFor('127.0.0.1', client: 'test'), isNull);
    });
    return;
  }

  test('nobody names one: the core, said at the start with the way '
      'back', () async {
    final (server, memory) = await serve(backend: null);
    expect(server.engineName, 'native');
    expect(
      choice(memory).single,
      allOf(
        contains("takes Daravel's own core"),
        contains('HTTP_NATIVE_BACKEND=relic goes back'),
      ),
    );
    expect(await get(server.port!, '/hello'), endsWith('Hello'));
    expect(ClientSockets.openerFor('127.0.0.1', client: 'test'), isNotNull);
    final (_, named) = await serve();
    expect(choice(named), isEmpty);
  });

  test('serves on the core, and gives it the plain sockets of the drivers; '
      'those with TLS stay with dart:io', () async {
    final (server, _) = await serve();
    expect(server.engineName, 'native');
    expect(await get(server.port!, '/hello'), endsWith('Hello'));
    final open = ClientSockets.openerFor('127.0.0.1', client: 'test');
    expect(await open!('127.0.0.1', server.port!), isA<CoreSocket>());
    final logged = <String>[];
    CoreTransport.useForClients(log: logged.add);
    for (var i = 0; i < 2; i++) {
      expect(
        ClientSockets.openerFor('127.0.0.1', client: 'test', secure: true),
        isNull,
      );
    }
    expect(logged.single, contains('TLS'));
  });

  test('gives it the Unix sockets of the drivers on Linux', () async {
    await serve();
    final directory = Directory.systemTemp.createTempSync('daravel_unix_');
    addTearDown(() => directory.deleteSync(recursive: true));
    final path = InternetAddress(
      '${directory.path}/s',
      type: InternetAddressType.unix,
    );
    final database = await ServerSocket.bind(path, 0);
    addTearDown(database.close);
    final open = ClientSockets.openerFor(path, client: 'test');
    expect(open != null, Platform.isLinux);
    if (open != null) expect(await open(path, 5432), isA<CoreSocket>());
  }, testOn: '!windows');

  test('relic leaves the sockets with dart:io', () async {
    await serve(backend: 'relic');
    expect(ClientSockets.openerFor('127.0.0.1', client: 'test'), isNull);
  });

  test('a request that was read when the loop had been behind for too long '
      'gets 503 with Retry-After, and the connection is kept', () async {
    final entered = Completer<void>();
    final release = Completer<void>();
    final (server, _) = await serve(
      maxQueueDelay: const Duration(milliseconds: 100),
      routes: (router) => router.get('/slow', (request) async {
        entered.complete();
        await release.future;
        return Response.text('slow');
      }),
    );
    // In flight, so the lag is measured.
    final slow = get(server.port!, '/slow');
    await entered.future;
    final socket = await Socket.connect('127.0.0.1', server.port!);
    final answers = StreamIterator(socket.map(utf8.decode));
    socket.write('GET /hello HTTP/1.1\r\nHost: a\r\n\r\n');
    await answers.moveNext();
    socket.write('GET /hello HTTP/1.1\r\nHost: a\r\n\r\n');
    await socket.flush();
    // The request is sent, and the loop held before it can be read: for longer
    // than a burst may take, also if a timer comes before it, of which a late
    // one counts for a quarter.
    sleep(const Duration(seconds: 2));
    await answers.moveNext();
    expect(
      answers.current,
      allOf(
        startsWith('HTTP/1.1 503 '),
        contains('retry-after: '),
        isNot(contains('connection: close')),
      ),
    );
    expect(server.shedRequests, 1);
    release.complete();
    expect(await slow, endsWith('slow'));
    socket.destroy();
  });

  test('a WebSocket handshake that comes during the drain, on a connection '
      'opened before it, is upgraded and told to go away', () async {
    final (server, _) = await serve(
      routes: (router) => router.ws('/ws', (socket, request) {
        socket.add('hello');
        return socket.drain<void>();
      }),
    );
    final socket = await Socket.connect('127.0.0.1', server.port!);
    final stopping = server.stop();
    socket.write(
      'GET /ws HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\n'
      'Connection: Upgrade\r\n'
      'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n'
      'Sec-WebSocket-Version: 13\r\n\r\n',
    );
    final all = <int>[];
    await socket.forEach(all.addAll);
    await stopping;
    final answer = latin1.decode(all);
    expect(answer, startsWith('HTTP/1.1 101 '));
    // The close frame's code, 1001 (going away).
    expect(answer, allOf(contains('hello'), contains('\x03\xE9')));
    socket.destroy();
  });

  test('a stop closes idle connections, and waits for a request in flight '
      'no longer than its timeout', () async {
    final entered = Completer<void>();
    final (server, _) = await serve(
      routes: (router) => router.get('/never', (request) {
        entered.complete();
        return Completer<Response>().future;
      }),
    );
    final idle = await Socket.connect('127.0.0.1', server.port!);
    final idleAnswer = utf8.decodeStream(idle);
    idle.write('GET /hello HTTP/1.1\r\nHost: a\r\n\r\n');
    final never = get(
      server.port!,
      '/never',
    ).then<void>((_) {}, onError: (Object _) {});
    await entered.future;
    final watch = Stopwatch()..start();
    await server.stop();
    expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
    expect(await idleAnswer, endsWith('Hello'));
    await never;
    idle.destroy();
    await expectLater(
      Socket.connect('127.0.0.1', server.port!),
      throwsA(isA<SocketException>()),
    );
  });
}
