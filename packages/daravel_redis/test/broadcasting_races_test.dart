@Tags(['integration'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

/// The orders of steps in which a TLA+ model of the servers
/// (daravel/test_models/broadcasting) lost presence members in Redis. Each
/// server has a connection of its own, through a [_Proxy] that holds a
/// command where the model stopped it. A cluster (`DARAVEL_TEST_REDIS_CLUSTER`)
/// is reached without one, for the orders that need no holding: once with keys
/// on several of its servers, and once with a hash tag in the prefix.
void main() {
  for (final (name, variable) in [
    ('server', 'DARAVEL_TEST_REDIS'),
    ('cluster', 'DARAVEL_TEST_REDIS_CLUSTER'),
    ('cluster with a hash tag', 'DARAVEL_TEST_REDIS_CLUSTER'),
  ]) {
    final url = Platform.environment[variable];
    if (url == null || url.isEmpty) {
      test('Redis servers at once on a $name (skipped: $variable not set)', () {
        markTestSkipped('$variable not set');
      });
      continue;
    }
    group(
      'on a $name',
      () => _suite(url, cluster: name != 'server', together: name != 'cluster'),
    );
  }
}

const _room = 'presence-room';

/// With [together] one script may have all the keys.
void _suite(String url, {required bool cluster, required bool together}) {
  late String prefix;
  late RedisClient direct;
  late List<String> told;
  final closing = <Future<void> Function()>[];

  setUp(() async {
    final random = 'brace_${Random().nextInt(1 << 32)}';
    prefix = cluster && together ? '{$random}_' : '${random}_';
    direct = RedisClient(RedisConnectionConfig.fromUrl(url));
    told = [];
    final listening = direct.subscribe(['${prefix}daravel:broadcast']);
    listening.messages.listen((message) {
      final frame = '${(jsonDecode(message.payload) as Map)['f']}';
      final event = jsonDecode(frame.substring(frame.indexOf('\n'))) as Map;
      if (event['channel'] == _room) {
        final joined = '${event['event']}'.endsWith('added');
        final user = (jsonDecode('${event['data']}') as Map)['user_id'];
        told.add('${joined ? '+' : '-'}$user');
      }
    });
    await listening.ready;
    closing.add(listening.cancel);
  });

  tearDown(() async {
    for (final close in closing.reversed) {
      await close();
    }
    closing.clear();
    final keys = await direct.scan(match: '$prefix*').toList();
    if (keys.isNotEmpty) {
      await direct.del(keys);
    }
    await direct.close();
  });

  /// A server [name], which has sent [beats] heartbeats.
  Future<(RedisChannelState, _Proxy?)> server(
    String name, {
    int beats = 1,
  }) async {
    final proxy = cluster ? null : await _Proxy.start(Uri.parse(url));
    final client = RedisClient(
      RedisConnectionConfig.fromUrl(proxy?.url ?? url),
    );
    closing.add(() async {
      await client.close();
      await proxy?.close();
    });
    final state = RedisChannelState(client, server: name, prefix: prefix);
    for (var i = 0; i < beats; i++) {
      await state.beat();
    }
    return (state, proxy);
  }

  /// One that may take others for dead.
  Future<(RedisChannelState, _Proxy?)> steady(String name) =>
      server(name, beats: 4);

  Future<Map<Object?, Object?>> join(
    RedisChannelState state,
    String socket,
    String user, {
    String channel = _room,
    int? max,
  }) async =>
      (await state.call('join', {
            'channel': channel,
            'socket': socket,
            'user_id': user,
            'user_info': {'name': 'user $user'},
            'max_members': max,
          }))!
          as Map;

  Future<Object?> leave(RedisChannelState state, String socket) =>
      state.call('leave', {'channel': _room, 'socket': socket});

  Future<Object?> users(RedisChannelState state) =>
      state.call('users', {'channel': _room});

  Future<List<String>> keys(String of) =>
      direct.scan(match: '${prefix}daravel:broadcast:$of*').toList();

  /// The heartbeat of [name] expired.
  Future<void> silence(String name) async {
    final found = await keys('server:$name');
    expect(found, isNotEmpty);
    await direct.del(found);
  }

  /// A minute of heartbeats of [state], and the look for the dead in it.
  Future<void> minute(RedisChannelState state) async {
    for (var i = 0; i < 6; i++) {
      await state.beat();
    }
  }

  /// What was published before now has arrived.
  Future<List<String>> heard() async {
    await Future<void>.delayed(const Duration(milliseconds: 100));
    return told;
  }

  group('a server that lives', () {
    if (!cluster) {
      test('keeps its members when it sends a heartbeat after another one '
          'took it for dead', () async {
        final (a, _) = await server('a');
        await join(a, '7.1', '7');
        final (b, proxy) = await steady('b');
        await silence('a');
        final chosen = proxy!.hold(RegExp('^MGET'), after: true);
        final read = users(b);
        await chosen.reached;
        await a.beat();
        chosen.open();
        await read;
        expect(await users(b), ['7']);
        expect((await heard()).lastOrNull, isNot('-7'));
      });
    }

    test('puts its members back when it was taken for dead, and tells of '
        'them', () async {
      final (a, _) = await server('a');
      await join(a, '7.1', '7');
      await join(a, '7.2', '7');
      await join(a, '8.1', '8');
      await leave(a, '8.1');
      await a.call('join', {'channel': 'news', 'socket': '7.1'});
      final (b, _) = await steady('b');
      await silence('a');
      expect(await users(b), isEmpty);
      expect(await b.call('channels', {}), isEmpty);
      expect(await heard(), ['+7', '+8', '-8', '-7']);
      told.clear();
      await a.beat();
      expect(await users(b), ['7']);
      expect(await b.call('channels', {}), {_room: 2, 'news': 1});
      expect(await heard(), ['+7']);
      await a.beat();
      await a.beat();
      // Told once more, of which a client that knows them does not hear.
      expect(await heard(), ['+7', '+7']);
      expect(await leave(a, '7.1'), {'removed': null});
      expect(await leave(a, '7.2'), {'removed': '7'});
      expect(await heard(), ['+7', '+7', '-7']);
    });

    test('puts its members back when Redis lost them all', () async {
      final (a, _) = await server('a');
      await join(a, '7.1', '7');
      await direct.del(await keys(''));
      await a.beat();
      final (b, _) = await server('b');
      expect(await users(b), ['7']);
      expect(await b.call('channels', {}), {_room: 1});
    });

    test('cannot tell who left while the members Redis lost are written '
        'again', () async {
      final (a, _) = await server('a');
      final (b, _) = await server('b');
      await join(a, '7.1', '7');
      await join(b, '8.1', '8');
      Future<Object?> members() async => (await a.call('members', {
        'channels': [_room],
      })) as Map?;
      const both = {
        _room: {
          'members': {
            '7': {'name': 'user 7'},
            '8': {'name': 'user 8'},
          },
          'silent': <String>[],
        },
      };
      expect(await members(), both);
      // Redis started again with nothing.
      await direct.del(await keys(''));
      expect(await members(), isNull);
      await a.beat();
      expect(await users(a), ['7']);
      expect(await members(), isNull);
      await b.beat();
      for (var i = 0; i < 3; i++) {
        expect(await members(), isNull);
        await a.beat();
      }
      expect(await members(), both);
    });

    test('writes a member again that Redis lost alone', () async {
      // As a replica that was behind has it: its heartbeat is there.
      final (a, _) = await server('a');
      await join(a, '7.1', '7');
      await join(a, '8.1', '8');
      final entries = (await keys('members:$_room')).single;
      await direct.command(['HDEL', entries, '7.1']);
      expect(await users(a), ['8']);
      expect(
        await a.call('members', {
          'channels': [_room],
        }),
        isNull,
      );
      await a.beat();
      expect(await users(a), unorderedEquals(['7', '8']));
      expect(await heard(), ['+7', '+8', '+7']);
    });

    test('puts a member back whose connection was refused as another '
        'user', () async {
      final (a, _) = await server('a');
      await join(a, '7.1', '7', max: 1);
      expect((await join(a, '7.1', '8', max: 1))['full'], isTrue);
      final (b, _) = await steady('b');
      await silence('a');
      expect(await users(b), isEmpty);
      await a.beat();
      expect(await users(b), ['7']);
    });

    // Otherwise the script that writes a member cannot see the heartbeat.
    for (final max in [
      if (together) ...[null, 10],
    ]) {
      test(
        'is found when it dies after a join, also when it did not know '
        'that its heartbeat had ended${max == null ? '' : ' (a limit)'}',
        () async {
          // As after a restart of Redis, or with a clock that was set back.
          final (a, _) = await server('a');
          final (b, _) = await steady('b');
          await silence('a');
          await minute(b); // takes it off the list of servers
          await join(a, '7.1', '7', max: max); // the last thing it does
          for (final beat in await keys('server:a')) {
            await direct.del([beat]);
          }
          await minute(b);
          await minute(b);
          expect(await keys('members:'), isEmpty);
        },
      );
    }

    if (!cluster) {
      test('and when it dies in the heartbeat before the join', () async {
        final (a, proxy) = await server('a');
        // So that Redis knows the script.
        await join(a, '9.1', '9', channel: 'presence-other');
        final (b, _) = await steady('b');
        await silence('a');
        await minute(b); // takes it off the list of servers
        proxy!.cut = RegExp('^SADD.*broadcast:servers');
        final joined = join(a, '7.1', '7');
        final beaten = a.beat();
        await joined.then((_) {}, onError: (Object _) {});
        await beaten.then((_) {}, onError: (Object _) {});
        await silence('a');
        await minute(b);
        await minute(b);
        expect(await keys('members:'), isEmpty);
      });
    }

    test('tells once more of a member who subscribes again after it was '
        'silent', () async {
      final (a, _) = await server('a');
      await join(a, '7.1', '7');
      expect((await join(a, '7.1', '7'))['added'], isFalse);
      final (b, _) = await server('b');
      await join(b, '7.2', '7');
      await silence('a');
      expect(await leave(b, '7.2'), {'removed': '7'}); // that was told
      await a.beat();
      expect((await join(a, '7.1', '7'))['added'], isTrue);
      await a.beat();
      expect((await join(a, '7.1', '7'))['added'], isFalse);
    });

    test('keeps the members who joined before its first heartbeat', () async {
      final (a, _) = await server('a', beats: 0);
      await join(a, '7.1', '7');
      await a.beat();
      final (b, _) = await server('b');
      expect(await users(b), ['7']);
      expect((await heard()).lastOrNull, isNot('-7'));
    });

    test('puts its members back after a server of 1.32, which drops them by '
        'their sockets, was slower than it', () async {
      final (a, _) = await server('a');
      await join(a, '7.1', '7');
      await silence('a');
      await a.beat();
      await direct.command(['HDEL', (await keys('members:')).single, '7.1']);
      await a.beat();
      final (b, _) = await server('b');
      expect(await users(b), ['7']);
    });

    if (!cluster) {
      test('says that a member left who was dropped before the join was '
          'answered', () async {
        final (a, proxy) = await server('a');
        // So that Redis knows the script.
        await join(a, '9.1', '9', channel: 'presence-other');
        final (b, _) = await steady('b');
        final written = proxy!.hold(RegExp('^EVAL.*members:'), after: true);
        final joined = join(a, '7.1', '7');
        await written.reached;
        await silence('a');
        expect(await users(b), isEmpty);
        expect(await heard(), ['+7', '-7']);
        written.open();
        expect((await joined)['added'], isTrue, reason: 'they are told');
        expect(await leave(a, '7.1'), {'removed': '7'});
        expect(await leave(a, '7.1'), {'removed': null});
      });

      test('says that a member left when the answer was lost and it tries '
          'again', () async {
        final (a, proxy) = await server('a');
        await join(a, '7.1', '7');
        // So that Redis knows the script.
        await join(a, '7.2', '7');
        await leave(a, '7.2');
        final deleted = proxy!.hold(RegExp('^EVAL.*members:'), after: true);
        final lost = expectLater(leave(a, '7.1'), throwsA(anything));
        await deleted.reached;
        proxy.drop();
        await lost;
        expect(await keys('members:'), isEmpty);
        expect(await leave(a, '7.1'), {'removed': '7'});
      });

      test('drops a member with the next heartbeat whose leave '
          'failed', () async {
        final (a, proxy) = await server('a');
        final (b, _) = await server('b');
        await join(a, '7.1', '7');
        // So that Redis knows the script.
        await join(a, '7.2', '7');
        await leave(a, '7.2');
        proxy!.cut = RegExp('^EVAL.*members:');
        for (var i = 0; i < 2; i++) {
          await expectLater(leave(a, '7.1'), throwsA(anything));
        }
        proxy.cut = null;
        expect(await users(b), ['7']);
        await a.beat();
        expect(await users(b), isEmpty);
        await a.beat();
        expect(await heard(), ['+7', '-7']);
      });

      test('does not put back who leaves meanwhile', () async {
        final (a, proxy) = await server('a');
        await join(a, '7.1', '7');
        await join(a, '8.1', '8');
        final (b, _) = await steady('b');
        await silence('a');
        await users(b);
        final writes = proxy!.hold(RegExp('^EVAL.*members:'));
        final beaten = a.beat();
        await writes.reached;
        final left = leave(a, '7.1');
        writes.open();
        await beaten;
        await left;
        expect(await users(b), ['8']);
        expect(
          await direct.command(['HLEN', (await keys('members:')).single]),
          1,
        );
      });
    }

    test('tells of a member who was said to have left while it was silent, '
        'though nobody dropped it', () async {
      final (a, _) = await server('a');
      await join(a, '7.1', '7');
      // Too young to drop anybody: they only do not count.
      final (b, _) = await server('b');
      await join(b, '7.2', '7');
      await silence('a');
      expect(await leave(b, '7.2'), {'removed': '7'});
      await a.beat();
      await a.beat();
      expect(await users(b), ['7']);
      expect((await heard()).lastOrNull, '+7');
    });

    if (!cluster) {
      test('a heartbeat that fails is told to whoever waits for it, also in '
          'the zone of another connection', () async {
        final (a, proxy) = await server('a');
        final sent = proxy!.hold(RegExp('^EVAL.*server:'));
        final first = expectLater(a.beat(), throwsA(anything));
        await sent.reached;
        final second = Completer<String>();
        unawaited(
          runZonedGuarded(() async {
            try {
              await a.beat();
              second.complete('arrived');
            } on Object {
              second.complete('failed');
            }
          }, (_, _) {}),
        );
        proxy.drop();
        await first;
        expect(
          await second.future.timeout(
            const Duration(seconds: 3),
            onTimeout: () => 'waits for ever',
          ),
          'failed',
        );
      });

      test('keeps a member who subscribes again as it is put back', () async {
        // So that Redis knows the scripts.
        final (c, _) = await server('c');
        await join(c, '9.1', '9', channel: 'presence-other');
        await silence('c');
        await c.beat();

        final (a, proxy) = await server('a');
        await join(a, '7.1', '7');
        final (b, _) = await steady('b');
        await silence('a');
        expect(await users(b), isEmpty);
        final written = proxy!.hold(RegExp('^EVAL.*members:'), after: true);
        final beaten = a.beat();
        await written.reached;
        final joined = join(a, '7.1', '7');
        await Future<void>.delayed(const Duration(milliseconds: 100));
        written.open();
        await beaten;
        await joined;
        expect(await users(b), ['7']);
        expect((await heard()).lastOrNull, '+7');
        await a.beat();
        expect(await leave(a, '7.1'), {'removed': '7'});
      });

      test('keeps the channel on the list when Redis did not know the script '
          'of the join', () async {
        final (b, _) = await server('b');
        await join(b, '8.1', '8');
        final (a, proxy) = await server('a');
        // Every client sends a script that is not known again.
        await direct.command(['SCRIPT', 'FLUSH']);
        final again = proxy!.hold(RegExp('^EVAL .*members:', dotAll: true));
        final joined = join(a, '7.1', '7', max: 10);
        await again.reached;
        await leave(b, '8.1');
        again.open();
        await joined;
        expect(await b.call('channels', {}), {_room: 1});
      });
    }
  });

  test('a server that started again keeps its new members, and its earlier '
      'life is gone', () async {
    final (first, _) = await server('a');
    await join(first, '7.1', '7');
    final (second, _) = await server('a');
    await join(second, '8.1', '8');
    final (b, _) = await steady('b');
    expect(await users(b), ['8']);
    expect(await heard(), ['+7', '-7', '+8']);
  });

  test('a server deletes what its earlier life in 1.32 left', () async {
    final (b, _) = await steady('b');
    await join(b, '8.1', '8');
    final members = (await keys('members:')).single;
    await direct.command([
      'HSET',
      members,
      '7.1',
      jsonEncode({'s': 'a', 'u': '7', 'i': null, 'n': 1}),
    ]);
    await direct.set('${prefix}daravel:broadcast:server:a', '1');
    await server('a');
    expect(await users(b), ['8']);
    expect(await heard(), ['+8', '-7']);
  });

  if (!cluster) {
    test(
      'the clients of a server hear who came while its relay was away',
      () async {
        final (here, proxy) = await server('here');
        final url = await _serve(here, prefix, closing);
        final client = await _Client.connect(url);
        await client.join('watcher');
        final (there, _) = await server('there');
        final again = proxy!.hold(RegExp('^SUBSCRIBE'));
        proxy.drop();
        await again.reached;
        await join(there, '7.1', '7');
        again.open();
        await client.hears(['+7']);
      },
    );

    test('a client that subscribes while the relay is away is told of who is '
        'there once it is back', () async {
      final (here, proxy) = await server('here');
      final client = await _Client.connect(await _serve(here, prefix, closing));
      final (there, _) = await server('there');
      final again = proxy!.hold(RegExp('^SUBSCRIBE'));
      proxy.drop();
      await again.reached;
      final members = client.join('watcher');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await join(there, '7.1', '7'); // which the relay does not hear
      again.open();
      expect(await members, {'7', 'watcher'});
    });

    group('the clients of every server are told of a change,', () {
      // Two servers and a client on each that watches. The message of a change
      // is held where it has a command of its own.
      late String first;
      late String second;
      late _Proxy proxy;
      late List<_Client> watchers;
      late RedisChannelState state;

      setUp(() async {
        final (a, held) = await server('a');
        final (b, _) = await server('b');
        proxy = held!;
        state = b;
        first = await _serve(a, prefix, closing);
        second = await _serve(b, prefix, closing);
        watchers = [
          for (final url in [first, second]) await _Client.connect(url),
        ];
        await watchers.first.join('watcher');
        await watchers.last.join('watcher');
      });

      Future<_Client> joins(String url) async {
        final client = await _Client.connect(url);
        await client.join('7');
        return client;
      }

      Future<void> left(Object? users) async {
        while ('${await direct.command(['HLEN', '${prefix}daravel:broadcast:members:$_room'])}' !=
            '$users') {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
      }

      test('in the order of the changes', () async {
        final tab = await joins(first);
        for (final watcher in watchers) {
          await watcher.hears(['+7']);
        }
        final message = proxy.hold(RegExp('^PUBLISH'));
        await tab.close();
        await left(2);
        await joins(second);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        message.open();
        for (final watcher in watchers) {
          await watcher.hears(['+7', '-7', '+7']);
        }
        expect(await users(state), unorderedEquals(['watcher', '7']));
      });

      test(
        'also when the server that wrote it loses Redis right after',
        () async {
          proxy.cut = RegExp('^PUBLISH');
          final tab = await joins(first);
          await watchers.last.hears(['+7']);
          await tab.close();
          await watchers.last.hears(['+7', '-7']);
        },
      );
    });

    // Redis' own JSON refuses both, so its scripts may not have to read them.
    Object nested = 'x';
    for (var i = 0; i < 1100; i++) {
      nested = [nested];
    }
    for (final (what, user, info) in [
      ('id has half a surrogate pair', 'a\uD800', null),
      ('name has half a surrogate pair', '7', 'a\uD800'),
      ('info is nested deeply', '7', nested),
    ]) {
      test('a user whose $what is told of once, and stays while one of their '
          'connections does', () async {
        final (a, _) = await server('a');
        final (b, _) = await server('b');
        Future<Object?> joins(RedisChannelState state, String socket) async =>
            ((await state.call('join', {
                  'channel': _room,
                  'socket': socket,
                  'user_id': user,
                  'user_info': info,
                }))!
                as Map)['added'];
        expect(await joins(a, 'a.1'), isTrue);
        expect(await joins(b, 'b.1'), isFalse);
        expect(await leave(a, 'a.1'), {'removed': null});
        expect(await heard(), ['+$user']);
        expect(await leave(b, 'b.1'), {'removed': user});
        expect(await heard(), ['+$user', '-$user']);
      });
    }

    test('a server is to tell of a change itself when its relay may not hear '
        'the script', () async {
      Future<bool> relayed(String name, {RedisClient? on, String? of}) async {
        final (state, _) = await server(name);
        RedisBroadcastRelay(
          on ?? state.client,
          state: state,
          prefix: of ?? prefix,
        );
        return (await join(state, '$name.1', name)).containsKey('relayed');
      }

      expect(await relayed('7'), isTrue);
      expect(await relayed('8', of: 'other_'), isFalse);
      expect(await relayed('9', on: direct), isFalse); // maybe another Redis
    });

    test('who died with a server is told, also when the one that deletes them '
        'dies before it can', () async {
      final (a, _) = await server('a');
      await join(a, '7.1', '7');
      final (b, proxy) = await steady('b');
      await silence('a');
      proxy!.cut = RegExp('^PUBLISH');
      await users(b).then((_) {}, onError: (Object _) {});
      expect(await keys('members:'), isEmpty);
      expect(await heard(), ['+7', '-7']);
    });

    test('a server that came back during a search for the dead, and died, is '
        'found by the next one', () async {
      final (a, _) = await server('a');
      await join(a, '7.1', '7');
      final (b, proxy) = await server('b', beats: 5);
      await silence('a');
      final chosen = proxy!.hold(RegExp('^MGET'), after: true);
      final search = b.beat();
      await chosen.reached;
      await a.beat(); // the last thing it does
      chosen.open();
      await search;
      await silence('a');
      await minute(b);
      await minute(b);
      expect(await keys('members:'), isEmpty);
      expect(await heard(), ['+7', '-7']);
    });

    test(
      'a channel somebody joins as the last one leaves stays on the list',
      () async {
        final (b, proxy) = await server('b');
        await join(b, '8.1', '8');
        final unlists = proxy!.hold(RegExp('^(SREM|EVAL).*broadcast:channels'));
        final left = leave(b, '8.1');
        await unlists.reached;
        final (a, _) = await server('a');
        await join(a, '7.1', '7');
        unlists.open();
        await left;
        expect(await b.call('channels', {}), {_room: 1});
        // Through the list the next life finds what this one leaves.
        await server('a');
        expect(await users(b), isEmpty);
        expect(await keys('members:'), isEmpty);
      },
    );
  }
}

/// Serves WebSockets on [state] and a relay of its own; the URL. It compares
/// what its clients were told too seldom for a test.
Future<String> _serve(
  RedisChannelState state,
  String prefix,
  List<Future<void> Function()> closing,
) async {
  final channel = LocalCoordinatorChannel(createStandardCoordinator());
  final broadcaster = Broadcaster(channel);
  final server = PusherServer(
    const BroadcastConfig(
      appId: '1',
      appKey: 'key',
      appSecret: 'secret',
      scalingReconcile: Duration(minutes: 10),
    ),
    broadcaster,
    channel,
    state: state,
    relay: RedisBroadcastRelay(state.client, state: state, prefix: prefix),
  );
  final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  http.listen((request) async {
    final socket = await WebSocketTransformer.upgrade(request);
    await server.connect(socket, Request.fake(path: '/app/key'), 'key');
  });
  closing.add(() async {
    await http.close(force: true);
    await server.close();
    await server.relay!.close();
    await broadcaster.close();
  });
  return 'ws://127.0.0.1:${http.port}/app/key';
}

/// A client of [_serve], which shows the members of a channel as pusher-js
/// does.
final class _Client {
  _Client._(this._socket) {
    _socket.listen((message) {
      final frame = jsonDecode('$message') as Map<String, Object?>;
      final data = jsonDecode('${frame['data']}') as Map<String, Object?>;
      switch ('${frame['event']}'.split(':').last) {
        case 'connection_established':
          _established.complete('${data['socket_id']}');
        case 'subscription_succeeded':
          final presence = data['presence']! as Map;
          _joined.complete((presence['ids'] as List).cast<String>().toSet());
        case 'member_added':
          told.add('+${data['user_id']}');
        case 'member_removed':
          told.add('-${data['user_id']}');
      }
    });
  }

  static Future<_Client> connect(String url) async =>
      _Client._(await WebSocket.connect(url));

  final WebSocket _socket;
  final Completer<String> _established = Completer();
  final Completer<Set<String>> _joined = Completer();

  /// Who came (`+7`) and left (`-7`) since it subscribed.
  final List<String> told = [];

  /// Subscribes to the presence channel as [user]; the users on it.
  Future<Set<String>> join(String user) async {
    final channelData = jsonEncode({'user_id': user});
    _socket.add(
      jsonEncode({
        'event': 'pusher:subscribe',
        'data': {
          'channel': _room,
          'channel_data': channelData,
          ...PusherSignature.authorizeChannel(
            key: 'key',
            secret: 'secret',
            socketId: await _established.future,
            channel: _room,
            channelData: channelData,
          ),
        },
      }),
    );
    return _joined.future.timeout(const Duration(seconds: 5));
  }

  /// Completes once it was told [all].
  Future<void> hears(List<String> all) async {
    final watch = Stopwatch()..start();
    while ('$told' != '$all' && watch.elapsed < const Duration(seconds: 5)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(told, all);
  }

  Future<void> close() => _socket.close();
}

/// Passes the commands of one client on to Redis, one after the other, and
/// holds those a test names.
final class _Proxy {
  _Proxy._(this._listener, this._redis);

  static Future<_Proxy> start(Uri redis) async {
    final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final proxy = _Proxy._(listener, redis);
    listener.listen((client) => unawaited(proxy._serve(client)));
    return proxy;
  }

  final ServerSocket _listener;
  final Uri _redis;
  final List<Socket> _sockets = [];
  final List<_Hold> _holds = [];

  /// With the user and the database of the server's own.
  String get url =>
      _redis.replace(host: '127.0.0.1', port: _listener.port).toString();

  /// The connection ends at a command that matches it.
  Pattern? cut;

  /// Ends the connections there are.
  void drop() {
    for (final socket in _sockets) {
      socket.destroy();
    }
  }

  /// Holds the next command that matches [pattern] and those after it, or
  /// with [after] its reply.
  _Hold hold(Pattern pattern, {bool after = false}) {
    final hold = _Hold(pattern, after);
    _holds.add(hold);
    return hold;
  }

  Future<void> _serve(Socket client) async {
    final redis = await Socket.connect(_redis.host, _redis.port);
    _sockets.addAll([client, redis]);
    client.done.ignore();
    redis.done.ignore();
    // They end with their sockets.
    // ignore_for_file: cancel_subscriptions
    _Hold? answering;
    final replies = redis.listen(null, onError: (Object _) {});
    replies
      ..onData((data) async {
        if (answering case final hold?) {
          answering = null;
          replies.pause(hold._open.future);
          hold._reached.complete();
          await hold._open.future;
        }
        client.add(data);
      })
      ..onDone(client.destroy);
    var unread = Uint8List(0);
    Future<void> pass(Uint8List data) async {
      unread = Uint8List.fromList([...unread, ...data]);
      while (true) {
        final next = _command(unread);
        if (next == null) {
          return;
        }
        final (text, length) = next;
        final bytes = Uint8List.sublistView(unread, 0, length);
        unread = Uint8List.sublistView(unread, length);
        if (cut case final cut? when text.startsWith(cut)) {
          client.destroy();
          redis.destroy();
          return;
        }
        final at = _holds.indexWhere((hold) => text.startsWith(hold.pattern));
        if (at >= 0) {
          final hold = _holds.removeAt(at);
          if (hold.after) {
            answering = hold;
          } else {
            hold._reached.complete();
            await hold._open.future;
          }
        }
        redis.add(bytes);
      }
    }

    final commands = client.listen(null, onError: (Object _) {});
    commands
      ..onData((data) => commands.pause(pass(data)))
      ..onDone(redis.destroy);
  }

  /// The first command in [data], its words with a space between them, and
  /// how many bytes it takes; null when it is not all there.
  static (String, int)? _command(Uint8List data) {
    var at = 0;
    int? number() {
      final end = data.indexOf(10, at);
      if (end < 0) {
        return null;
      }
      final value = int.parse(latin1.decode(data.sublist(at + 1, end - 1)));
      at = end + 1;
      return value;
    }

    if (data.isEmpty) {
      return null;
    }
    final count = number();
    if (count == null) {
      return null;
    }
    final words = <String>[];
    for (var i = 0; i < count; i++) {
      final length = number();
      if (length == null || at + length + 2 > data.length) {
        return null;
      }
      words.add(latin1.decode(data.sublist(at, at + length)));
      at += length + 2;
    }
    return (words.join(' '), at);
  }

  Future<void> close() async {
    await _listener.close();
    drop();
  }
}

/// A command held by a [_Proxy].
final class _Hold {
  _Hold(this.pattern, this.after);

  final Pattern pattern;
  final bool after;
  final Completer<void> _reached = Completer<void>();
  final Completer<void> _open = Completer<void>();

  /// Completes once the command, or its reply, waits.
  Future<void> get reached => _reached.future.timeout(
    const Duration(seconds: 5),
    onTimeout: () => fail('nothing matched $pattern'),
  );

  /// Lets it go on.
  void open() => _open.complete();
}
