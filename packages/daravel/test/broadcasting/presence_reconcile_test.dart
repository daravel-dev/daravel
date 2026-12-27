import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Servers that share their presence channels through a store and a relay,
/// where a change and its message are two steps: a message can be lost, or
/// overtake another one. What the clients were told is compared with the
/// store now and then, and they get the difference. The orders of steps are
/// those of test_models/broadcasting/Reconcile.tla.
void main() {
  late _Cluster cluster;

  setUp(() => cluster = _Cluster());
  tearDown(() => cluster.stop());

  group('is made good', () {
    test('a message that was lost of a user who joined', () async {
      final here = await cluster.server();
      final there = await cluster.server();
      final watcher = await _Client.connect(here);
      await watcher.join('presence-room', 'watcher');
      cluster.losing = true;
      final ana = await _Client.connect(there);
      await ana.join('presence-room', 'ana', info: {'name': 'Ana'});
      cluster.losing = false;
      await watcher.shows('presence-room', {'watcher', 'ana'});
      expect(watcher.heard['presence-room'], ['+ana {"name":"Ana"}']);
      // And once: what follows is told as ever.
      await ana.close();
      await watcher.shows('presence-room', {'watcher'});
      expect(watcher.heard['presence-room'], ['+ana {"name":"Ana"}', '-ana']);
    });

    test('a message that was lost of a user who left', () async {
      final here = await cluster.server();
      final there = await cluster.server();
      final watcher = await _Client.connect(here);
      await watcher.join('presence-room', 'watcher');
      final ana = await _Client.connect(there);
      await ana.join('presence-room', 'ana');
      await watcher.shows('presence-room', {'watcher', 'ana'});
      cluster.losing = true;
      await ana.close();
      await there.served();
      cluster.losing = false;
      await watcher.shows('presence-room', {'watcher'});
      expect(watcher.heard['presence-room'], ['+ana', '-ana']);
    });

    test(
      'a leave on one server that comes after the join on another',
      () async {
        final here = await cluster.server();
        final first = await cluster.server();
        final second = await cluster.server();
        final watcher = await _Client.connect(here);
        await watcher.join('presence-room', 'watcher');
        final tab = await _Client.connect(first);
        await tab.join('presence-room', 'ana');
        await watcher.shows('presence-room', {'watcher', 'ana'});
        // What came during a comparison is left to the next one.
        final read = here.store.hold();
        await read.reached;
        final held = cluster.hold();
        await tab.close();
        await held.waits(1);
        final again = await _Client.connect(second);
        await again.join('presence-room', 'ana');
        await held.waits(2);
        held.release([1, 0]);
        await watcher.hears('presence-room', ['+ana', '-ana']);
        read.open();
        await watcher.hears('presence-room', ['+ana', '-ana', '+ana']);
        expect(watcher.members['presence-room'], {'watcher', 'ana'});
      },
    );

    test('every order and every loss of up to four messages', () async {
      final here = await cluster.server();
      final watcher = await _Client.connect(here);
      // The user is there before in one half, and is not in the other.
      final cases = <String, List<String>>{};
      for (final before in [false, true]) {
        for (var changes = 1; changes <= 4; changes++) {
          for (final order in _orders(changes)) {
            final channel =
                'presence-${before ? 'in' : 'out'}-$changes'
                '${order.map((i) => '-$i').join()}';
            var on = before;
            if (on) {
              await cluster.change(channel, 'ana', joins: true);
            }
            await watcher.join(channel, 'watcher');
            final messages = [
              for (var i = 0; i < changes; i++)
                await cluster.change(channel, 'ana', joins: on = !on),
            ];
            for (final i in order) {
              here.relay.deliver(channel, messages[i]);
            }
            cases[channel] = [
              for (final i in order)
                (jsonDecode(messages[i].substring(1)) as Map)['event']!
                    as String,
            ];
          }
        }
      }
      expect(cases, hasLength(2 * (2 + 5 + 16 + 65)));
      Future<List<String>> wrong() async => [
        for (final MapEntry(key: channel, value: messages) in cases.entries)
          if (!_Client._same(
            watcher.members[channel],
            await cluster.users(channel),
          ))
            '$channel got $messages and heard ${watcher.heard[channel]}',
      ];
      await _eventually(() async => (await wrong()).isEmpty, () async {
        final all = await wrong();
        return '${all.length} are wrong, ${all.first}';
      });
      await here.reads(2, of: cases.length);
      expect(await wrong(), isEmpty);
    });
  });

  group('a list of members is not older than what the relay brings:', () {
    test('while that is away, a new client waits', () async {
      final here = await cluster.server(every: Duration.zero);
      await (await _Client.connect(here)).subscribe('news'); // starts it
      here.relay.away = true;
      final watcher = await _Client.connect(here);
      final joined = watcher.join('presence-room', 'watcher');
      // Other channels do not wait: no list goes with them.
      await (await _Client.connect(here)).subscribe('news');
      expect(await cluster.users('presence-room'), isEmpty);
      await cluster.change('presence-room', 'ana', joins: true); // lost
      here.relay.back();
      await joined;
      expect(watcher.members['presence-room'], {'watcher', 'ana'});
    });

    test('but not for ever', () async {
      final here = await cluster.server(every: Duration.zero);
      here.pusher.relayWait = const Duration(milliseconds: 100);
      await (await _Client.connect(here)).subscribe('news');
      here.relay.away = true;
      final watcher = await _Client.connect(here);
      await watcher.join('presence-room', 'watcher');
      expect(watcher.members['presence-room'], {'watcher'});
      // Nor again, while it is the same one.
      here.pusher.relayWait = const Duration(seconds: 20);
      await watcher
          .join('presence-other', 'watcher')
          .timeout(const Duration(seconds: 5));
      here.relay.back();
      here.relay.away = true;
      final waits = watcher.join('presence-third', 'watcher');
      await (await _Client.connect(here)).subscribe('news');
      expect(await cluster.users('presence-third'), isEmpty);
      here.relay.back();
      await waits;
    });

    test('and one that goes away meanwhile joins nothing', () async {
      final here = await cluster.server(every: Duration.zero);
      await (await _Client.connect(here)).subscribe('news');
      here.relay.away = true;
      final watcher = await _Client.connect(here);
      watcher.join('presence-room', 'watcher').ignore();
      await (await _Client.connect(here)).subscribe('news');
      await watcher.close();
      await here.served();
      here.relay.back();
      await pumpEventQueue();
      expect(await cluster.users('presence-room'), isEmpty);
      expect(here.errors, isEmpty);
    });

    test(
      'a client that subscribes again gets what came after its new list',
      () async {
        final here = await cluster.server(every: Duration.zero);
        final watcher = await _Client.connect(here);
        await watcher.join('presence-room', 'watcher');
        final answer = here.store.answer('join');
        final again = watcher.join('presence-room', 'watcher');
        await answer.reached;
        here.relay.deliver(
          'presence-room',
          await cluster.change('presence-room', 'ana', joins: true),
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
        answer.open();
        await again;
        await watcher.shows('presence-room', {'watcher', 'ana'});
        expect(watcher.heard['presence-room'], ['+ana']);
      },
    );

    test('and one that does so twice at once waits for the first', () async {
      final here = await cluster.server(every: Duration.zero);
      final watcher = await _Client.connect(here);
      final first = here.store.answer('join');
      watcher.join('presence-room', 'watcher').ignore();
      watcher.join('presence-room', 'watcher').ignore();
      await first.reached;
      here.relay.deliver(
        'presence-room',
        await cluster.change('presence-room', 'ana', joins: true),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(here.store.joins, 1);
      first.open();
      await watcher.shows('presence-room', {'watcher', 'ana'});
      await _eventually(() => here.store.joins == 2);
      await watcher.subscribe('news');
      expect(watcher.members['presence-room'], {'watcher', 'ana'});
    });

    test('also when it is refused then', () async {
      final here = await cluster.server(every: Duration.zero, most: 1);
      final watcher = await _Client.connect(here);
      await watcher.join('presence-room', 'watcher');
      final answer = here.store.answer('join');
      // As another user, of whom there is no room.
      watcher.join('presence-room', 'other').ignore();
      await answer.reached;
      here.relay.deliver(
        'presence-room',
        await cluster.change('presence-room', 'ana', joins: true),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      answer.open();
      await watcher.shows('presence-room', {'watcher', 'ana'});
    });
  });

  group('a store that tells the servers itself, with the change:', () {
    late _Server here;
    late _Client watcher;
    late _Server there;

    setUp(() async {
      cluster.tells = true;
      here = await cluster.server(every: Duration.zero);
      watcher = await _Client.connect(here);
      await watcher.join('presence-room', 'watcher');
      there = await cluster.server(every: Duration.zero);
    });

    test('who joins here is told here at once, and once', () async {
      final far = await _Client.connect(there);
      await far.join('presence-room', 'far');
      await watcher.hears('presence-room', ['+far']);
      final held = cluster.hold();
      await (await _Client.connect(here)).join('presence-room', 'ana');
      await watcher.hears('presence-room', ['+far', '+ana']);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(held.messages, hasLength(1), reason: 'the server sends none');
      expect(far.heard['presence-room'], isEmpty);
      held.release([0]);
      await far.hears('presence-room', ['+ana']);
      await cluster.tell('presence-room', 'end', joins: true);
      await watcher.hears('presence-room', ['+far', '+ana', '+end']);
    });

    test('who leaves here is told in the order of the changes', () async {
      final ana = await _Client.connect(here);
      await ana.join('presence-room', 'ana');
      await watcher.hears('presence-room', ['+ana']);
      final answer = here.store.answer('leave');
      await ana.close();
      await answer.reached;
      await (await _Client.connect(there)).join('presence-room', 'ana');
      await watcher.hears('presence-room', ['+ana', '-ana', '+ana']);
      answer.open();
      await here.served();
      await cluster.tell('presence-room', 'end', joins: true);
      await watcher.hears('presence-room', ['+ana', '-ana', '+ana', '+end']);
    });

    test('also while the relay is away', () async {
      final ana = await _Client.connect(here);
      await ana.join('presence-room', 'ana');
      await watcher.hears('presence-room', ['+ana']);
      here.relay.away = true;
      cluster.losing = true;
      await ana.close();
      await watcher.hears('presence-room', ['+ana', '-ana']);
    });
  });

  test('a client that shows what is so hears nothing', () async {
    final here = await cluster.server();
    final there = await cluster.server();
    final watcher = await _Client.connect(here);
    await watcher.join('presence-room', 'watcher');
    final ana = await _Client.connect(there);
    await ana.join('presence-room', 'ana');
    final bob = await _Client.connect(here);
    await bob.join('presence-room', 'bob');
    await watcher.shows('presence-room', {'watcher', 'ana', 'bob'});
    await here.reads(4);
    await there.reads(4);
    expect(watcher.heard['presence-room'], ['+ana', '+bob']);
    expect(ana.heard['presence-room'], ['+bob']);
    expect(bob.heard['presence-room'], isEmpty);
    expect(watcher.members['presence-room'], bob.members['presence-room']);
  });

  test('one read is for every client and several channels', () async {
    final here = await cluster.server(every: const Duration(milliseconds: 600));
    final clients = [for (var i = 0; i < 5; i++) await _Client.connect(here)];
    for (var channel = 0; channel < 60; channel++) {
      for (final (i, client) in clients.indexed) {
        await client.join('presence-$channel', 'user$i');
      }
    }
    await clients.first.subscribe('news');
    here.store.asked.clear();
    await here.reads(1, of: 60);
    final asked = [...here.store.asked];
    expect(asked.expand((channels) => channels), isNot(contains('news')));
    // 60 channels in the 30 steps of a round, not one read for each.
    expect(asked.length, lessThanOrEqualTo(40));
    expect(asked.first.length, lessThanOrEqualTo(4));
  });

  group('the read is a moment ago as it is compared:', () {
    test('a message that came meanwhile counts, not the read', () async {
      final here = await cluster.server();
      final watcher = await _Client.connect(here);
      await cluster.change('presence-room', 'ana', joins: true);
      await watcher.join('presence-room', 'watcher');
      final read = here.store.hold();
      await read.reached;
      final left = await cluster.change('presence-room', 'ana', joins: false);
      final joined = await cluster.change('presence-room', 'bob', joins: true);
      here.relay
        ..deliver('presence-room', left)
        ..deliver('presence-room', joined);
      await watcher.shows('presence-room', {'watcher', 'bob'});
      read.open();
      await here.reads(2);
      expect(watcher.heard['presence-room'], ['-ana', '+bob']);
    });

    test('but who no message was about is told', () async {
      final here = await cluster.server();
      final watcher = await _Client.connect(here);
      await watcher.join('presence-room', 'watcher');
      final read = here.store.hold(before: true);
      await read.reached;
      await cluster.change('presence-room', 'ana', joins: true); // lost
      final joined = await cluster.change('presence-room', 'bob', joins: true);
      here.relay.deliver('presence-room', joined);
      await watcher.shows('presence-room', {'watcher', 'bob'});
      final next = here.store.hold(before: true);
      read.open();
      await watcher.hears('presence-room', ['+bob', '+ana']);
      next.open();
    });

    test('a client that subscribed meanwhile keeps its newer list', () async {
      final here = await cluster.server();
      final watcher = await _Client.connect(here);
      await watcher.join('presence-room', 'watcher');
      final read = here.store.hold();
      await read.reached;
      await cluster.change('presence-room', 'ana', joins: true);
      final late = await _Client.connect(here);
      await late.join('presence-room', 'late');
      expect(late.members['presence-room'], {'watcher', 'ana', 'late'});
      read.open();
      await here.reads(2);
      expect(late.heard['presence-room'], isEmpty);
      expect(late.members['presence-room'], {'watcher', 'ana', 'late'});
    });

    test('and so does one that left and subscribed again', () async {
      final here = await cluster.server();
      final other = await _Client.connect(here);
      await other.join('presence-room', 'other');
      await cluster.change('presence-room', 'bob', joins: true);
      final watcher = await _Client.connect(here);
      await watcher.join('presence-room', 'watcher');
      final read = here.store.hold();
      await cluster.change('presence-room', 'bob', joins: false); // lost
      await read.reached;
      await cluster.change('presence-room', 'ana', joins: true);
      await watcher.leave('presence-room');
      await watcher.join('presence-room', 'watcher');
      expect(watcher.members['presence-room'], {'other', 'ana', 'watcher'});
      read.open();
      await here.reads(2);
      expect(watcher.heard['presence-room'], isEmpty);
      expect(watcher.members['presence-room'], {'other', 'ana', 'watcher'});
    });

    test('there is one at a time', () async {
      final here = await cluster.server();
      final watcher = await _Client.connect(here);
      await watcher.join('presence-room', 'watcher');
      final read = here.store.hold();
      await read.reached;
      final asked = here.store.asked.length;
      here.relay.back();
      final other = await _Client.connect(here);
      await other.join('presence-other', 'other');
      await cluster.rounds();
      expect(here.store.asked, hasLength(asked));
      read.open();
      await here.reads(2, of: 2);
    });
  });

  test(
    'the users of a server that is only silent are left as they are',
    () async {
      final here = await cluster.server();
      final watcher = await _Client.connect(here);
      await cluster.change('presence-room', 'ana', joins: true);
      await watcher.join('presence-room', 'watcher');
      cluster.silent.add('ana');
      // The members a new client gets do not have the user.
      final late = await _Client.connect(here);
      await late.join('presence-room', 'late');
      await here.reads(3);
      expect(watcher.members['presence-room'], {'watcher', 'ana', 'late'});
      expect(late.members['presence-room'], {'watcher', 'late'});
      // Its server is heard again, and the message that says so is lost.
      cluster.silent.clear();
      await late.shows('presence-room', {'watcher', 'late', 'ana'});
      expect(watcher.heard['presence-room'], ['+late']);
    },
  );

  test(
    'a client stays a member of its own list while it is subscribed',
    () async {
      final here = await cluster.server();
      final watcher = await _Client.connect(here);
      await watcher.join('presence-room', 'watcher');
      // As others see a server they took for dead, until its next heartbeat.
      await cluster.change(
        'presence-room',
        'watcher',
        joins: false,
        socket: watcher.socketId,
      );
      await here.reads(3);
      expect(watcher.members['presence-room'], {'watcher'});
      expect(watcher.heard['presence-room'], isEmpty);
    },
  );

  test('the frames of another application name the channel alone', () async {
    final here = await cluster.server(
      apps: ListAppProvider([
        const BroadcastApp(id: '2', key: 'key', secret: 'secret'),
      ]),
    );
    final watcher = await _Client.connect(here);
    await watcher.join('presence-room', 'watcher');
    await cluster.change('2:presence-room', 'ana', joins: true);
    await watcher.shows('presence-room', {'watcher', 'ana'});
    await cluster.change('2:presence-room', 'ana', joins: false);
    await watcher.shows('presence-room', {'watcher'});
    expect(watcher.heard['presence-room'], ['+ana', '-ana']);
  });

  test('every channel at once when the relay was away', () async {
    final here = await cluster.server(every: const Duration(seconds: 90));
    final watcher = await _Client.connect(here);
    for (var i = 0; i < 250; i++) {
      await watcher.join('presence-$i', 'watcher');
      await cluster.change('presence-$i', 'ana', joins: true); // lost
    }
    here.store.asked.clear();
    here.relay.back();
    await _eventually(
      () => watcher.members.values.every((users) => users.contains('ana')),
    );
    final sizes = here.store.asked.map((channels) => channels.length);
    expect(sizes.take(3), [100, 100, greaterThanOrEqualTo(50)]);
  });

  test(
    'a state that cannot tell is asked again, and nobody hears of it',
    () async {
      final here = await cluster.server();
      final watcher = await _Client.connect(here);
      await watcher.join('presence-room', 'watcher');
      here.store.unsure = true;
      await cluster.change('presence-room', 'ana', joins: true);
      await _eventually(() => here.store.asked.length > 4);
      expect(watcher.heard['presence-room'], isEmpty);
      expect(here.errors, isEmpty);
      here.store.unsure = false;
      await watcher.shows('presence-room', {'watcher', 'ana'});
    },
  );

  test('a server whose state is its own compares nothing', () async {
    // Its relay may bring the members of the others, whom only it knows of.
    final here = await cluster.server(shared: false);
    final watcher = await _Client.connect(here);
    await watcher.join('presence-room', 'watcher');
    here.relay.deliver(
      'presence-room',
      await cluster.change('presence-room', 'ana', joins: true),
    );
    await watcher.shows('presence-room', {'watcher', 'ana'});
    await cluster.rounds();
    expect(watcher.heard['presence-room'], ['+ana']);
  });

  test('0 turns it off, and nobody asks where nothing is watched', () async {
    final off = await cluster.server(every: Duration.zero);
    final watcher = await _Client.connect(off);
    await watcher.join('presence-room', 'watcher');
    final here = await cluster.server();
    final client = await _Client.connect(here);
    await client.subscribe('news');
    await client.join('presence-other', 'client');
    await here.reads(1);
    await client.leave('presence-other');
    await pumpEventQueue();
    here.store.asked.clear();
    await cluster.rounds();
    expect(here.store.asked, isEmpty);
    expect(off.store.asked, isEmpty);
    // And again once somebody watches.
    await client.join('presence-other', 'client');
    await here.reads(1);
  });

  test('a read has at most a hundred channels', () async {
    final here = await cluster.server(every: const Duration(milliseconds: 200));
    final clients = [for (var i = 0; i < 3; i++) await _Client.connect(here)];
    final read = here.store.hold();
    await clients.first.join('presence-first', 'user');
    await read.reached;
    await Future.wait([
      for (var i = 0; i < 4000; i++) clients[i % 3].join('presence-$i', 'user'),
    ]);
    here.store.asked.clear();
    read.open();
    await here.reads(1, of: 4001);
    final sizes = [for (final channels in here.store.asked) channels.length];
    expect(sizes, everyElement(lessThanOrEqualTo(100)));
    expect(sizes, contains(100));
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('a read has at most ten thousand members, or one channel', () async {
    const large = {'presence-0', 'presence-1', 'presence-2'};
    final here = await cluster.server(every: const Duration(milliseconds: 200));
    final watcher = await _Client.connect(here);
    for (final channel in large) {
      cluster.crowds[channel] = channel == 'presence-0' ? 12000 : 6000;
      await watcher.join(channel, 'watcher');
    }
    for (var i = 0; i < 20; i++) {
      await watcher.join('presence-small-$i', 'watcher');
    }
    for (var i = 0; i < 3; i++) {
      here.store.asked.clear();
      here.relay.back(); // every channel at once
      await here.reads(1, of: 23);
      for (final channels in here.store.asked) {
        expect(channels.where(large.contains).length, lessThan(2));
      }
    }
    expect(here.store.asked.any((channels) => channels.length > 5), isTrue);
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('who is to be disconnected is, also while they subscribe', () async {
    final here = await cluster.server();
    final watcher = await _Client.connect(here);
    await watcher.join('presence-room', 'watcher');
    final ana = await _Client.connect(here);
    final joined = here.store.answer('join');
    ana.join('presence-room', 'ana').ignore();
    await joined.reached;
    // As another server's terminate_connections sends it.
    cluster._pass(null, ':terminate', jsonEncode(['1', 'ana']));
    await pumpEventQueue();
    joined.open();
    await _eventually(
      () => ana._socket.closeCode != null,
      () => 'ana is connected still',
    );
    await _eventually(
      () async => !(await cluster.users('presence-room')).contains('ana'),
    );
    expect(watcher._socket.closeCode, isNull);
  });

  test('the counts an event asks for are read one channel after the other, '
      'and each once', () async {
    final here = await cluster.server();
    final channels = [for (var i = 0; i < 5; i++) 'presence-$i'];
    for (final channel in channels) {
      await cluster.change(channel, 'ana', joins: true);
    }
    Future<Object?> post(
      Future<Response> Function(Request request, String appId) endpoint,
      String path,
      Map<String, Object?> body,
    ) async {
      final text = jsonEncode(body);
      final response = await endpoint(
        Request.fake(
          method: 'POST',
          path: path,
          body: text,
          headers: {'content-type': 'application/json'},
          query: PusherSignature.signRequest(
            key: 'key',
            secret: 'secret',
            method: 'POST',
            path: path,
            body: text,
          ),
        ),
        '1',
      );
      return jsonDecode(utf8.decode((response.body as BytesBody).bytes));
    }

    const event = {'name': 'news', 'data': '{}', 'info': 'user_count'};
    expect(
      await post(here.pusher.events, '/apps/1/events', {
        ...event,
        'channels': [...channels, ...channels],
      }),
      {
        'channels': {
          for (final channel in channels) channel: {'user_count': 1},
        },
      },
    );
    expect(here.store.described, channels);
    here.store.described.clear();
    expect(
      await post(here.pusher.batchEvents, '/apps/1/batch_events', {
        'batch': [
          for (final channel in [...channels, ...channels])
            {...event, 'channel': channel},
          {'name': 'news', 'data': '{}', 'channel': 'presence-0'},
        ],
      }),
      {
        'batch': [
          for (var i = 0; i < 10; i++) {'user_count': 1},
          <String, Object?>{},
        ],
      },
    );
    expect(here.store.described, channels);
    expect(here.store.mostAtOnce, 1);
  });

  test('a store that fails is told of once, and asked again', () async {
    final here = await cluster.server();
    final watcher = await _Client.connect(here);
    await watcher.join('presence-room', 'watcher');
    here.store.failing = true;
    await _eventually(() => here.store.failed > 4);
    expect(here.errors, ['Presence members could not be compared']);
    await cluster.change('presence-room', 'ana', joins: true);
    here.store.failing = false;
    await watcher.shows('presence-room', {'watcher', 'ana'});
    here.store.failing = true;
    await _eventually(() => here.errors.length == 2);
  });

  test('ends with the server, which says nothing of a store that is closed '
      'by then', () async {
    final here = await cluster.server();
    final watcher = await _Client.connect(here);
    await watcher.join('presence-room', 'watcher');
    final read = here.store.hold();
    await read.reached;
    await here.pusher.close();
    read.open(fails: true);
    await pumpEventQueue();
    here.store.asked.clear();
    await cluster.rounds();
    expect(here.store.asked, isEmpty);
    expect(here.errors, isEmpty);
  });
}

/// How often the servers of these tests compare.
const _every = Duration(milliseconds: 60);

Future<void> _eventually(
  FutureOr<bool> Function() condition, [
  FutureOr<String> Function()? what,
]) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (!await condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail(await what?.call() ?? 'It did not come in ten seconds.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

/// The orders in which some of [count] messages arrive, and the others never.
Iterable<List<int>> _orders(int count, [List<int> begun = const []]) sync* {
  yield begun;
  for (var i = 0; i < count; i++) {
    if (!begun.contains(i)) {
      yield* _orders(count, [...begun, i]);
    }
  }
}

/// What the servers share, and the messages between them.
final class _Cluster {
  /// The members, as one server's coordinator keeps them.
  final CoordinatorChannel _store = LocalCoordinatorChannel(
    createStandardCoordinator(),
  );
  final List<_Server> _servers = [];

  /// Users whose server is silent: they do not count.
  final Set<String> silent = {};

  /// How many more users are on a channel, whom nobody was told of one by one.
  final Map<String, int> crowds = {};

  Map<String, Object?> _crowd(Object? channel) => {
    for (var i = 0; i < (crowds[channel] ?? 0); i++) 'user-$i': null,
  };

  /// Messages are lost.
  bool losing = false;

  /// The store sends the messages itself, as the scripts for Redis do.
  bool tells = false;
  _Held? _held;
  int _sockets = 0;
  final Map<(String channel, String user), String> _others = {};

  Future<_Server> server({
    Duration every = _every,
    BroadcastAppProvider? apps,
    bool shared = true,
    int most = 0,
  }) async {
    final server = await _Server.start(
      this,
      every,
      apps,
      shared: shared,
      most: most,
    );
    _servers.add(server);
    return server;
  }

  /// As long as a server takes to compare a channel three times: more than its
  /// period, which it spreads with timers that are not that exact.
  Future<void> rounds() async {
    final other = await server();
    await (await _Client.connect(other)).join('presence-rounds', 'other');
    await other.reads(3);
  }

  /// Keeps the messages from here on, to be handed on by the test.
  _Held hold() => _held = _Held(this);

  /// To the others, or with no [from] to all of them.
  void _send(_Relay? from, String channel, String envelope) {
    if (losing) {
      return;
    }
    if (_held case final held?) {
      held.messages.add((from, channel, envelope));
      return;
    }
    _pass(from, channel, envelope);
  }

  void _pass(_Relay? from, String channel, String envelope) {
    for (final server in _servers) {
      if (!identical(server.relay, from)) {
        server.relay.deliver(channel, envelope);
      }
    }
  }

  Future<Object?> call(String op, Map<String, Object?> args) =>
      _store.call('channels', op, args);

  /// [user] joins or leaves [channel] on a server that is not of this test;
  /// what that one would say of it.
  Future<String> change(
    String channel,
    String user, {
    required bool joins,
    String? socket,
  }) async {
    if (joins) {
      await call('join', {
        'channel': channel,
        'socket': _others[(channel, user)] = '9.${++_sockets}',
        'user_id': user,
      });
    } else {
      await call('leave', {
        'channel': channel,
        'socket': socket ?? _others.remove((channel, user)),
      });
    }
    final frame = jsonEncode({
      'event': 'pusher_internal:member_${joins ? 'added' : 'removed'}',
      'data': jsonEncode({'user_id': user}),
      'channel': channel.substring(channel.indexOf(':') + 1),
    });
    return '\n$frame';
  }

  /// [change], told to every server.
  Future<void> tell(String channel, String user, {required bool joins}) async =>
      _send(null, channel, await change(channel, user, joins: joins));

  Future<Set<String>> users(String channel) async =>
      ((await call('users', {'channel': channel}))! as List)
          .cast<String>()
          .toSet();

  Future<void> stop() async {
    for (final server in _servers) {
      await server.stop();
    }
  }
}

/// The messages a [_Cluster] keeps.
final class _Held {
  _Held(this._cluster);

  final _Cluster _cluster;
  final List<(_Relay?, String, String)> messages = [];

  Future<void> waits(int count) => _eventually(() => messages.length >= count);

  /// Hands them on, those named and in this order, and from here on every one.
  void release(List<int> order) {
    _cluster._held = null;
    for (final i in order) {
      final (from, channel, envelope) = messages[i];
      _cluster._pass(from, channel, envelope);
    }
  }
}

/// The relay of one server.
final class _Relay implements ReconnectingRelay {
  _Relay(this._cluster);

  final _Cluster _cluster;
  void Function(String channel, String envelope)? _deliver;

  /// Nobody hears it before the first client of the server has come.
  void deliver(String channel, String envelope) =>
      _deliver?.call(channel, envelope);

  @override
  Future<void> send(String channel, String envelope) async =>
      _cluster._send(this, channel, envelope);

  @override
  Future<void> start(
    void Function(String channel, String envelope) deliver,
  ) async => _deliver = deliver;

  final StreamController<void> _resumed = StreamController.broadcast();

  @override
  Stream<void> get resumed => _resumed.stream;

  @override
  bool away = false;

  /// Its connection was away.
  void back() {
    away = false;
    _resumed.add(null);
  }

  @override
  Future<void> close() => _resumed.close();
}

/// The store as one server has it.
final class _Store implements ChannelState {
  _Store(this._cluster);

  final _Cluster _cluster;

  /// How often somebody joined.
  int joins = 0;

  /// The channels whose counts were asked for, and how many at once at most.
  final List<String> described = [];
  int _describing = 0;
  int mostAtOnce = 0;

  /// The channels of each read, and how many were answered.
  final List<List<String>> asked = [];
  int answers = 0;

  /// It cannot tell who left.
  bool unsure = false;

  /// Reads fail, and how many did.
  bool failing = false;
  int failed = 0;
  _Hold? _hold;
  final Map<String, _Hold> _answers = {};

  /// Holds the answer of the next read, or with [before] the read itself.
  _Hold hold({bool before = false}) => _hold = _Hold(before);

  /// Holds the answer of the next [op].
  _Hold answer(String op) => _answers[op] = _Hold(false);

  @override
  Future<Object?> call(String op, Map<String, Object?> args) async {
    if (op == 'channel') {
      described.add('${args['channel']}');
      mostAtOnce = max(mostAtOnce, ++_describing);
      await Future<void>.delayed(Duration.zero);
      _describing--;
    }
    if (op != 'members') {
      joins += op == 'join' ? 1 : 0;
      final held = _answers.remove(op);
      final answer = _told(args, await _cluster.call(op, args));
      if (held != null) {
        held._reached.complete();
        await held._open.future;
      }
      if (answer case {'members': final Map<Object?, Object?> members}) {
        return {
          ...answer.cast<String, Object?>(),
          'members': {
            for (final MapEntry(:key, :value) in members.entries)
              if (!_cluster.silent.contains(key)) '$key': value,
            ..._cluster._crowd(args['channel']),
          },
        };
      }
      return answer;
    }
    asked.add([...(args['channels']! as List).cast<String>()]);
    if (failing) {
      failed++;
      throw StateError('The store is away.');
    }
    if (unsure) {
      return null;
    }
    final hold = _hold;
    _hold = null;
    if (hold != null && hold.before) {
      hold._reached.complete();
      await hold._open.future;
    }
    final channels = asked.last;
    final all = (await _cluster.call(op, args))! as Map;
    final answer = {
      for (final channel in channels)
        channel: _counted({
          ...(all[channel] as Map)['members']! as Map,
          ..._cluster._crowd(channel),
        }),
    };
    if (hold != null && !hold.before) {
      hold._reached.complete();
      if (await hold._open.future) {
        throw StateError('The store is closed.');
      }
    }
    answers++;
    return answer;
  }

  /// [answer], after the servers were told of the user it is about.
  Object? _told(Map<String, Object?> args, Object? answer) {
    final message = switch (answer) {
      {'added': true} => (
        'added',
        {'user_id': args['user_id'], 'user_info': ?args['user_info']},
      ),
      {'removed': final String user} => ('removed', {'user_id': user}),
      _ => null,
    };
    if (!_cluster.tells || message == null) {
      return answer;
    }
    final (what, data) = message;
    final channel = '${args['channel']}';
    final frame = {
      'event': 'pusher_internal:member_$what',
      'data': jsonEncode(data),
      'channel': channel,
    };
    _cluster._send(null, channel, '${args['socket']}\n${jsonEncode(frame)}');
    return {...answer! as Map, 'relayed': true};
  }

  Map<String, Object?> _counted(Map<Object?, Object?> members) => {
    'members': {
      for (final MapEntry(:key, :value) in members.entries)
        if (!_cluster.silent.contains(key)) '$key': value,
    },
    'silent': [
      for (final user in members.keys)
        if (_cluster.silent.contains(user)) '$user',
    ],
  };
}

/// A read held by a [_Store].
final class _Hold {
  _Hold(this.before);

  final bool before;
  final Completer<void> _reached = Completer<void>();
  final Completer<bool> _open = Completer<bool>();

  /// Completes once it waits.
  Future<void> get reached => _reached.future.timeout(
    const Duration(seconds: 5),
    onTimeout: () => fail('nobody read the members'),
  );

  void open({bool fails = false}) => _open.complete(fails);
}

/// A server: a coordinator, a broadcaster and a Pusher server of its own.
final class _Server {
  _Server._(this.store, this.relay, this.pusher, this._http, this.errors);

  static Future<_Server> start(
    _Cluster cluster,
    Duration every,
    BroadcastAppProvider? apps, {
    required bool shared,
    required int most,
  }) async {
    final channel = LocalCoordinatorChannel(createStandardCoordinator());
    final broadcaster = Broadcaster(channel);
    final store = _Store(cluster);
    final relay = _Relay(cluster);
    final errors = <String>[];
    final server = _Server._(
      store,
      relay,
      PusherServer(
        BroadcastConfig(
          appId: '1',
          appKey: 'key',
          appSecret: 'secret',
          maxChannelsPerConnection: 0,
          maxPresenceMembers: most,
          scalingReconcile: every,
        ),
        broadcaster,
        channel,
        state: shared ? store : null,
        relay: relay,
        apps: apps,
        onError: (message, _) => errors.add(message),
      ),
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
      errors,
    );
    server._broadcaster = broadcaster;
    server._http.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      server._sessions.add(
        server.pusher.connect(socket, Request.fake(path: '/app/key'), 'key'),
      );
    });
    return server;
  }

  final _Store store;
  final _Relay relay;
  final PusherServer pusher;
  final HttpServer _http;
  final List<String> errors;
  late final Broadcaster _broadcaster;
  final List<Future<void>> _sessions = [];

  /// Completes when a connection has ended.
  Future<void> served() => Future.any(_sessions);

  /// Completes once every channel, [of] them, was read [times] more and the
  /// clients have what came of it.
  Future<void> reads(int times, {int of = 1}) async {
    // One that is on its way was asked for before.
    final from = store.asked.length;
    final counts = <String, int>{};
    var seen = from;
    await _eventually(() {
      final all = store.asked;
      if (all.length < seen) {
        fail('the list was cleared meanwhile');
      }
      for (; seen < all.length; seen++) {
        for (final channel in all[seen]) {
          counts[channel] = (counts[channel] ?? 0) + 1;
        }
      }
      return counts.length >= of && counts.values.every((n) => n >= times);
    });
    final answers = store.answers;
    await _eventually(() => store.answers > answers);
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }

  Future<void> stop() async {
    await _http.close(force: true);
    await pusher.close();
    await _broadcaster.close();
  }
}

/// A client that keeps the members of its channels as pusher-js does.
final class _Client {
  _Client._(this._socket) {
    _socket.listen((message) => _read('$message'));
  }

  static Future<_Client> connect(_Server server) async {
    final client = _Client._(
      await WebSocket.connect('ws://127.0.0.1:${server._http.port}/app/key'),
    );
    await client._established.future;
    return client;
  }

  final WebSocket _socket;
  final Completer<void> _established = Completer<void>();
  final Map<String, Completer<void>> _succeeded = {};
  late final String socketId;

  /// The members it shows, by channel.
  final Map<String, Set<String>> members = {};

  /// What came after the subscription: `+ana`, with the user info behind it
  /// when there is one, and `-ana`.
  final Map<String, List<String>> heard = {};

  Future<void> join(String channel, String user, {Object? info}) {
    final channelData = jsonEncode({'user_id': user, 'user_info': ?info});
    return _subscribe(channel, {
      'channel_data': channelData,
      ...PusherSignature.authorizeChannel(
        key: 'key',
        secret: 'secret',
        socketId: socketId,
        channel: channel,
        channelData: channelData,
      ),
    });
  }

  Future<void> subscribe(String channel) => _subscribe(channel, const {});

  Future<void> _subscribe(String channel, Map<String, Object?> data) {
    final succeeded = _succeeded[channel] = Completer<void>();
    _send('pusher:subscribe', {'channel': channel, ...data});
    return succeeded.future.timeout(const Duration(seconds: 30));
  }

  /// Leaves [channel], and waits until that is done.
  Future<void> leave(String channel) async {
    _send('pusher:unsubscribe', {'channel': channel});
    members.remove(channel);
    heard.remove(channel);
    await subscribe('news');
  }

  void _send(String event, Map<String, Object?> data) =>
      _socket.add(jsonEncode({'event': event, 'data': data}));

  /// Completes once it shows [users].
  Future<void> shows(String channel, Set<String> users) async {
    await _within(() => _same(members[channel], users));
    expect(members[channel], users, reason: 'heard ${heard[channel]}');
  }

  /// Completes once it has heard [all] that.
  Future<void> hears(String channel, List<String> all) async {
    await _within(() => '${heard[channel]}' == '$all');
    expect(heard[channel], all);
  }

  static Future<void> _within(bool Function() condition) async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (!condition() && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
  }

  static bool _same(Set<String>? a, Set<String> b) =>
      a != null && a.length == b.length && a.containsAll(b);

  void _read(String message) {
    final frame = jsonDecode(message) as Map<String, Object?>;
    final channel = '${frame['channel']}';
    final data = switch (frame['data']) {
      final String text => jsonDecode(text) as Map<String, Object?>,
      _ => const <String, Object?>{},
    };
    switch (frame['event']) {
      case 'pusher:connection_established':
        socketId = '${data['socket_id']}';
        _established.complete();
      case 'pusher_internal:subscription_succeeded':
        if (data['presence'] case {'ids': final List<Object?> ids}) {
          members[channel] = ids.cast<String>().toSet();
          heard[channel] = [];
        }
        _succeeded.remove(channel)?.complete();
      case 'pusher_internal:member_added':
        final user = '${data['user_id']}';
        if (!members[channel]!.add(user)) {
          fail('$user is there already');
        }
        final info = data['user_info'];
        heard[channel]!.add(
          '+$user${info == null ? '' : ' ${jsonEncode(info)}'}',
        );
      case 'pusher_internal:member_removed':
        final user = '${data['user_id']}';
        if (!members[channel]!.remove(user)) {
          fail('$user is not there');
        }
        heard[channel]!.add('-$user');
    }
  }

  Future<void> close() => _socket.close();
}
