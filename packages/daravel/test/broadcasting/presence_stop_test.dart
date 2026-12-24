import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../database/support/test_databases.dart';
import '../server/support/free_port.dart';
import '../support/compiled_program.dart';
import '../support/temp_directory.dart';

const appId = 'app1';
const appKey = 'key1';
const appSecret = 'secret1';
const room = 'presence-room';

/// A server that stops takes its presence members with it: real processes,
/// one that stops and one that stays, sharing the channels' state. On SQLite
/// scaling_test.dart does it in one process: a compiled program finds no
/// SQLite library. Without scaling the main isolate holds the state.
void main() {
  group('one server, no scaling', () => presenceStopTests(scaling: false));
  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url != null && url.isNotEmpty) {
    group(
      'pgsql',
      () => presenceStopTests(databaseUrl: url),
      tags: 'integration',
    );
  }
}

/// Also run through Redis by daravel_redis/test/presence_stop_test.dart, with
/// a [fixture] and an [env] of its own.
void presenceStopTests({
  String fixture = 'test/broadcasting/fixtures/presence_server.dart',
  String? databaseUrl,
  bool scaling = true,
  Map<String, String> env = const {},
}) {
  late Directory programs;
  late String program;
  late Directory dir;

  setUpAll(() async {
    programs = Directory.systemTemp.createTempSync('daravel_presence_stop_');
    program = await compileProgram(fixture, programs);
  });
  tearDownAll(() => deleteTempDirectory(programs));

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('daravel_presence_stop_db_');
    final app = Application.configure(basePath: dir.path)
        .withEnv({'APP_ENV': 'testing', ..._database(databaseUrl, dir)})
        .create();
    await app.boot();
    await app.run(() async {
      final schema = await freshSchema(App.make<DatabaseManager>(), const [
        'broadcast_messages',
        'broadcast_members',
        'broadcast_servers',
        'broadcast_cache',
      ]);
      await const CreateBroadcastingTables().up(schema);
    });
    await app.shutdown();
  });
  tearDown(() => deleteTempDirectory(dir));

  Future<_Server> start(
    String id, {
    int isolates = 1,
    Map<String, String> more = const {},
  }) async {
    final server = await _Server.start(program, {
      'APP_ENV': 'testing',
      'APP_KEY': 'base64:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
      'APP_HOST': '127.0.0.1',
      'APP_PORT': '${await freePort()}',
      'APP_ISOLATES': '$isolates',
      ..._database(databaseUrl, dir),
      'REVERB_APP_ID': appId,
      'REVERB_APP_KEY': appKey,
      'REVERB_APP_SECRET': appSecret,
      'REVERB_SCALING_ENABLED': '$scaling',
      'REVERB_SERVER_ID': id,
      ...env,
      ...more,
    });
    addTearDown(server.kill);
    return server;
  }

  /// Members m1 to m10 on [going], and a watcher on [staying] that knows
  /// them all.
  Future<_Client> watcherOf(_Server going, _Server staying) async {
    for (var i = 1; i <= 10; i++) {
      await (await _Client.connect(going)).join('m$i');
    }
    final watcher = await _Client.connect(staying);
    await watcher.join('watcher');
    expect(watcher.members, hasLength(11));
    return watcher;
  }

  Future<void> expectAllGone(_Client watcher, _Server stopped) async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (watcher.members.length > 1 && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(watcher.members, {
      'watcher',
    }, reason: 'told by member_removed\n${stopped.output}');
    final late = await _Client.connect(watcher.server);
    await late.join('late');
    expect(late.members, {'watcher', 'late'}, reason: 'the shared list');
    expect(stopped.output.toString(), isNot(contains('could not leave')));
  }

  if (!scaling) {
    // The list is right either way: the coordinator forgets the members of an
    // isolate that has exited. Only the log tells whether each left, so the
    // same restart with the channel closed first shows that it does.
    for (final channelGoesFirst in [false, true]) {
      test('the members of each worker isolate of a rolling restart '
          '${channelGoesFirst ? 'cannot leave after' : 'leave before'} '
          'its channel to the coordinator closes', () async {
        final server = await start(
          'a',
          isolates: 2,
          more: {
            'TEST_STATE_GOES_FIRST': '$channelGoesFirst',
            // The connections close at random moments of it. All that did
            // before the server had stopped to accept have left in time, and
            // on Windows that took as long as the two seconds of the default.
            if (channelGoesFirst) 'REVERB_DRAIN_SPREAD': '10',
          },
        );
        for (var i = 1; i <= 10; i++) {
          await (await _Client.connect(server)).join('m$i');
        }
        server.process.stdin.writeln('restart');
        await server.said('restarted');
        final late = await _Client.connect(server);
        await late.join('late');
        expect(late.members, {'late'}, reason: 'the list');
        final lost = 'could not leave $room';
        if (channelGoesFirst) {
          await server.said(lost); // It may still be on its way to us.
        } else {
          expect('${server.output}', isNot(contains(lost)));
        }
      });
    }
    return;
  }

  test('a server that stops tells the others that its members left', () async {
    final going = await start('a');
    final staying = await start('b');
    final watcher = await watcherOf(going, staying);
    going.process.kill();
    await going.process.exitCode.timeout(const Duration(seconds: 20));
    await expectAllGone(watcher, going);
  }, testOn: '!windows');

  test('so does each worker isolate of a rolling restart', () async {
    final going = await start('a', isolates: 2);
    final staying = await start('b');
    final watcher = await watcherOf(going, staying);
    going.process.stdin.writeln('restart');
    await going.said('restarted');
    await expectAllGone(watcher, going);
  });
}

Map<String, String> _database(String? url, Directory dir) => url == null
    ? {'DB_CONNECTION': 'sqlite', 'DB_DATABASE': '${dir.path}/shared.sqlite'}
    : {'DB_URL': url};

final class _Server {
  _Server(this.process, this.port) {
    for (final stream in [process.stdout, process.stderr]) {
      stream.transform(utf8.decoder).listen((text) {
        output.write(text);
        _more.add(null);
      });
    }
  }

  static Future<_Server> start(String program, Map<String, String> env) async {
    final server = _Server(
      await Process.start(Platform.resolvedExecutable, [
        program,
      ], environment: env),
      int.parse(env['APP_PORT']!),
    );
    await server.said('listening on');
    return server;
  }

  final Process process;
  final int port;
  final StringBuffer output = StringBuffer();
  final StreamController<void> _more = StreamController.broadcast();

  Future<void> said(String text) async {
    while (!'$output'.contains(text)) {
      await _more.stream.first.timeout(
        const Duration(seconds: 60),
        onTimeout: () => throw StateError('no "$text" in:\n$output'),
      );
    }
  }

  Future<void> kill() async {
    process.kill(ProcessSignal.sigkill);
    await process.exitCode;
  }
}

/// A Pusher client that keeps the member list as Echo does: the snapshot of
/// its subscription, then `member_added` and `member_removed`.
final class _Client {
  _Client(this.server, this.socket);

  static Future<_Client> connect(_Server server) async {
    final client = _Client(
      server,
      await WebSocket.connect(
        'ws://127.0.0.1:${server.port}/app/$appKey?protocol=7',
      ),
    );
    addTearDown(client.socket.close);
    client.socket.listen(client._read);
    await client._established.future.timeout(const Duration(seconds: 10));
    return client;
  }

  final _Server server;
  final WebSocket socket;
  final Set<String> members = {};
  final Completer<String> _established = Completer();
  final Completer<void> _joined = Completer();

  Object? _last;

  void _read(Object? message) {
    _last = message;
    final frame = jsonDecode(message! as String) as Map<String, Object?>;
    final data = jsonDecode(frame['data'] as String? ?? '{}');
    switch (frame['event']) {
      case 'pusher:connection_established':
        _established.complete((data as Map)['socket_id'] as String);
      case 'pusher_internal:subscription_succeeded':
        members.addAll(
          (((data as Map)['presence'] as Map)['ids'] as List).cast(),
        );
        _joined.complete();
      case 'pusher_internal:member_added':
        members.add((data as Map)['user_id'] as String);
      case 'pusher_internal:member_removed':
        members.remove((data as Map)['user_id']);
    }
  }

  Future<void> join(String user) async {
    final data = jsonEncode({'user_id': user});
    socket.add(
      jsonEncode({
        'event': 'pusher:subscribe',
        'data': {
          'channel': room,
          ...PusherSignature.authorizeChannel(
            key: appKey,
            secret: appSecret,
            socketId: await _established.future,
            channel: room,
            channelData: data,
          ),
          'channel_data': data,
        },
      }),
    );
    await _joined.future.timeout(
      const Duration(seconds: 10),
      onTimeout: () => throw StateError(
        '$user did not join; last frame: $_last\n${server.output}',
      ),
    );
  }
}
