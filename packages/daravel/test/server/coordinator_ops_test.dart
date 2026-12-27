import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/server/coordinator_ops.dart';
import 'package:test/test.dart';

/// The sealed operations of the built-in coordinator services (#446): what
/// crosses to the coordinator stays the name and the map it was, and every
/// operation reads back from them as itself.
void main() {
  final port = ReceivePort();
  tearDownAll(port.close);
  final sendPort = port.sendPort;

  // Every operation with the name and the arguments the clients sent
  // before the operations were sealed.
  final cache = <(CacheOp, String, Map<String, Object?>)>[
    (const CacheGet('k'), 'get', {'key': 'k'}),
    (const CacheGetWithTtl('k'), 'getWithTtl', {'key': 'k'}),
    (
      const CacheMany(['a', 'b']),
      'many',
      {
        'keys': ['a', 'b'],
      },
    ),
    (
      const CacheManyWithTtl(['a']),
      'manyWithTtl',
      {
        'keys': ['a'],
      },
    ),
    (
      const CachePut('k', 'v', ttlMs: 5),
      'put',
      {'key': 'k', 'value': 'v', 'ttl': 5},
    ),
    (
      const CachePutMany({'a': 1}, ttlMs: null),
      'putMany',
      {
        'values': {'a': 1},
        'ttl': null,
      },
    ),
    (
      const CacheAdd('k', 1, ttlMs: 7),
      'add',
      {'key': 'k', 'value': 1, 'ttl': 7},
    ),
    (
      const CacheReplace('k', 1, ttlMs: 7),
      'replace',
      {'key': 'k', 'value': 1, 'ttl': 7},
    ),
    (const CacheIncrement('k', -2), 'increment', {'key': 'k', 'by': -2}),
    (const CacheForget('k'), 'forget', {'key': 'k'}),
    (const CacheTouch('k', ttlMs: 60), 'touch', {'key': 'k', 'ttl': 60}),
    (const CacheFlush(), 'flush', <String, Object?>{}),
    (const CacheFlushLocks(), 'flushLocks', <String, Object?>{}),
    (const CachePruneExpired(), 'pruneExpired', <String, Object?>{}),
    (
      const AcquireLock('l', 'o', ttlMs: 900),
      'acquireLock',
      {'key': 'l', 'owner': 'o', 'ttl': 900},
    ),
    (
      const RefreshLock('l', 'o', ttlMs: 800),
      'refreshLock',
      {'key': 'l', 'owner': 'o', 'ttl': 800},
    ),
    (const ReleaseLock('l', 'o'), 'releaseLock', {'key': 'l', 'owner': 'o'}),
    (const ForceReleaseLock('l'), 'forceReleaseLock', {'key': 'l'}),
    (const LockOwner('l'), 'lockOwner', {'key': 'l'}),
  ];
  final channels = <(ChannelsOp, String, Map<String, Object?>)>[
    (
      const JoinChannel(
        channel: 'presence-a',
        socket: '1.2',
        userId: '7',
        userInfo: {'name': 'n'},
        worker: 'w',
      ),
      'join',
      {
        'channel': 'presence-a',
        'socket': '1.2',
        'user_id': '7',
        'user_info': {'name': 'n'},
        'worker': 'w',
      },
    ),
    for (final max in [0, 100])
      (
        JoinChannel(
          channel: 'presence-a',
          socket: '1.2',
          userId: '7',
          maxMembers: max,
        ),
        'join',
        {
          'channel': 'presence-a',
          'socket': '1.2',
          'user_id': '7',
          'user_info': null,
          'worker': null,
          'max_members': max,
        },
      ),
    (
      const LeaveChannel(channel: 'a', socket: '1.2'),
      'leave',
      {'channel': 'a', 'socket': '1.2'},
    ),
    (const DescribeChannel('a'), 'channel', {'channel': 'a'}),
    (const ListChannels('app:'), 'channels', {'prefix': 'app:'}),
    (const ListUsers('presence-a'), 'users', {'channel': 'presence-a'}),
    (
      const ListMembers(['presence-a', 'presence-b']),
      'members',
      {
        'channels': ['presence-a', 'presence-b'],
      },
    ),
    (const CountConnections(), 'connections', <String, Object?>{}),
    (const CountConnections(app: '7'), 'connections', {'app': '7'}),
    (
      const OpenConnection(socket: '1.2', max: 3, app: 'app', worker: 'w'),
      'open',
      {'socket': '1.2', 'max': 3, 'app': 'app', 'worker': 'w'},
    ),
    (const CloseConnection('1.2'), 'close', {'socket': '1.2'}),
    (
      const CacheFrame(channel: 'cache-a', frame: '{}'),
      'cache_set',
      {'channel': 'cache-a', 'frame': '{}'},
    ),
    (const CachedFrame('cache-a'), 'cache_get', {'channel': 'cache-a'}),
  ];
  final broadcast = <(BroadcastOp, String, Map<String, Object?>)>[
    (
      Subscribe('c', sendPort, worker: 'w'),
      'subscribe',
      {'channel': 'c', 'port': sendPort, 'worker': 'w'},
    ),
    (
      Unsubscribe('c', sendPort),
      'unsubscribe',
      {'channel': 'c', 'port': sendPort},
    ),
    (const Publish('c', 'm'), 'publish', {'channel': 'c', 'message': 'm'}),
  ];
  final reports = <(WorkerReportOp, String, Map<String, Object?>)>[
    (
      const PublishReport('t', 'w', 3),
      'publish',
      {'topic': 't', 'worker': 'w', 'report': 3},
    ),
    (const CollectReports('t'), 'collect', {'topic': 't'}),
    (const ForgetReport('t', 'w'), 'forget', {'topic': 't', 'worker': 'w'}),
  ];

  group('every operation crosses as the name and map of before, and reads '
      'back as itself', () {
    void check<T extends Object>(
      List<(T, String, Map<String, Object?>)> table,
      String Function(T) name,
      Map<String, Object?> Function(T) toArgs,
      T? Function(String, Map<String, Object?>) decode,
    ) {
      for (final (op, wire, args) in table) {
        expect(name(op), wire);
        expect(toArgs(op), args, reason: wire);
        final read = decode(wire, args);
        expect(read.runtimeType, op.runtimeType, reason: wire);
        expect(toArgs(read!), args, reason: wire);
      }
    }

    test('the cache, locks included', () {
      check(cache, (o) => o.name, (o) => o.toArgs(), CacheOp.decode);
    });

    test('the channels', () {
      check(channels, (o) => o.name, (o) => o.toArgs(), ChannelsOp.decode);
    });

    test('broadcast', () {
      check(broadcast, (o) => o.name, (o) => o.toArgs(), BroadcastOp.decode);
    });

    test('worker reports', () {
      check(reports, (o) => o.name, (o) => o.toArgs(), WorkerReportOp.decode);
    });

    test('the tables hold every operation: a new one fails to compile here '
        'until it is added', () {
      int cacheArm(CacheOp op) => switch (op) {
        CacheGet() => 0,
        CacheGetWithTtl() => 1,
        CacheMany() => 2,
        CacheManyWithTtl() => 3,
        CachePut() => 4,
        CachePutMany() => 5,
        CacheAdd() => 6,
        CacheIncrement() => 7,
        CacheForget() => 8,
        CacheFlush() => 9,
        CacheFlushLocks() => 10,
        CachePruneExpired() => 11,
        AcquireLock() => 12,
        ReleaseLock() => 13,
        ForceReleaseLock() => 14,
        LockOwner() => 15,
        RefreshLock() => 16,
        CacheTouch() => 17,
        CacheReplace() => 18,
      };
      int channelsArm(ChannelsOp op) => switch (op) {
        JoinChannel() => 0,
        LeaveChannel() => 1,
        DescribeChannel() => 2,
        ListChannels() => 3,
        ListUsers() => 4,
        CountConnections() => 5,
        OpenConnection() => 6,
        CloseConnection() => 7,
        CacheFrame() => 8,
        CachedFrame() => 9,
        ListMembers() => 10,
      };
      int broadcastArm(BroadcastOp op) => switch (op) {
        Subscribe() => 0,
        Unsubscribe() => 1,
        Publish() => 2,
      };
      int reportsArm(WorkerReportOp op) => switch (op) {
        PublishReport() => 0,
        CollectReports() => 1,
        ForgetReport() => 2,
      };
      Set<int> upTo(int n) => {for (var i = 0; i < n; i++) i};
      expect({for (final (op, _, _) in cache) cacheArm(op)}, upTo(19));
      expect({for (final (op, _, _) in channels) channelsArm(op)}, upTo(11));
      expect({for (final (op, _, _) in broadcast) broadcastArm(op)}, upTo(3));
      expect({for (final (op, _, _) in reports) reportsArm(op)}, upTo(3));
    });

    test('a lock message reads as the lock call of its name', () {
      for (final (message, args) in [
        (
          const LockMessage('acquireLock', 'l', owner: 'o', ttlMs: 900),
          {'key': 'l', 'owner': 'o', 'ttl': 900},
        ),
        (
          const LockMessage('refreshLock', 'l', owner: 'o', ttlMs: 800),
          {'key': 'l', 'owner': 'o', 'ttl': 800},
        ),
        (
          const LockMessage('releaseLock', 'l', owner: 'o'),
          {'key': 'l', 'owner': 'o'},
        ),
        (const LockMessage('forceReleaseLock', 'l'), {'key': 'l'}),
        (const LockMessage('lockOwner', 'l'), {'key': 'l'}),
      ]) {
        final call = LockOp.of(message)!;
        expect(call.name, message.op);
        expect(call.toArgs(), args);
        expect(message.toArgs(), args);
      }
      // Dropped when the caller gave up: a take, a refresh, an owner
      // lookup; a release never is.
      expect(
        {
          for (final op in LockOp.names)
            op: LockMessage(op, 'l', owner: 'o').expiresWithCall,
        },
        {
          'acquireLock': true,
          'refreshLock': true,
          'lockOwner': true,
          'releaseLock': false,
          'forceReleaseLock': false,
        },
      );
      expect(LockOp.of(const LockMessage('get', 'l')), isNull);
      expect(LockOp.names, {
        'acquireLock',
        'refreshLock',
        'releaseLock',
        'forceReleaseLock',
        'lockOwner',
      });
    });
  });

  group('what was not given reads as before', () {
    test('the cache: no key is the empty one, increment by 1, a lock for '
        'ten seconds', () {
      expect((CacheOp.decode('get', {})! as CacheGet).key, '');
      expect(
        (CacheOp.decode('increment', {'key': 'k'})! as CacheIncrement).by,
        1,
      );
      final acquire =
          CacheOp.decode('acquireLock', {'key': 'l', 'owner': 'o'})!
              as AcquireLock;
      expect(acquire.ttlMs, 10000);
      final refresh =
          CacheOp.decode('refreshLock', {'key': 'l', 'owner': 'o'})!
              as RefreshLock;
      expect(refresh.ttlMs, 10000);
      expect((CacheOp.decode('put', {'key': 'k'})! as CachePut).ttlMs, isNull);
    });

    test(
      'the channels: every prefix, no quota, a quota written as a double',
      () {
        expect((ChannelsOp.decode('channels', {})! as ListChannels).prefix, '');
        final open =
            ChannelsOp.decode('open', {'socket': '1.2'})! as OpenConnection;
        expect(open.max, 0);
        expect(open.app, isNull);
        expect(
          (ChannelsOp.decode('open', {'socket': '1.2', 'max': 2.0})!
                  as OpenConnection)
              .max,
          2,
        );
      },
    );

    test('broadcast: a worker that is not a name is none', () {
      final subscribe =
          BroadcastOp.decode('subscribe', {
                'channel': 'c',
                'port': sendPort,
                'worker': 7,
              })!
              as Subscribe;
      expect(subscribe.worker, isNull);
    });

    test('a name no operation has reads as none', () {
      expect(CacheOp.decode('nope', {}), isNull);
      expect(ChannelsOp.decode('nope', {}), isNull);
      expect(BroadcastOp.decode('nope', {'channel': 'c'}), isNull);
      expect(WorkerReportOp.decode('nope', {'topic': 't'}), isNull);
    });
  });

  group('the services refuse an unknown operation as before', () {
    Matcher refused(String message) => throwsA(
      isA<CoordinatorException>().having((e) => e.message, 'message', message),
    );

    test('each with its own words', () async {
      await expectLater(
        ProcessCacheService().handle('nope', {}),
        refused('Unknown processCache op [nope].'),
      );
      expect(
        () => ProcessCacheService().handleTyped(const LockMessage('get', 'k')),
        refused('Unknown processCache lock op [get].'),
      );
      expect(
        () => ChannelMembershipService().handle('nope', {}),
        refused('Unknown channels operation [nope].'),
      );
      expect(
        () => BroadcastService().handle('nope', {'channel': 'c'}),
        refused('Unknown broadcast operation [nope].'),
      );
      expect(
        () => WorkerReportService().handle('nope', {'topic': 't'}),
        refused('Unknown worker_reports op [nope].'),
      );
    });
  });

  group('the service answers a refresh, as a map or as a message', () {
    test('the holder extends its lock, another owner does not', () async {
      final service = ProcessCacheService();
      expect(
        await service.handle('acquireLock', {
          'key': 'l',
          'owner': 'o',
          'ttl': 50,
        }),
        isTrue,
      );
      expect(
        await service.handle('refreshLock', {
          'key': 'l',
          'owner': 'o',
          'ttl': 60000,
        }),
        isTrue,
      );
      expect(
        service.handleTyped(
          const LockMessage('refreshLock', 'l', owner: 'x', ttlMs: 60000),
        ),
        isFalse,
      );
      expect(
        service.handleTyped(
          const LockMessage('refreshLock', 'l', owner: 'o', ttlMs: 60000),
        ),
        isTrue,
      );
      await Future<void>.delayed(const Duration(milliseconds: 80));
      // Extended past its first 50 ms: still held.
      expect(service.store.lockOwnerSync('l'), 'o');
    });
  });

  group('priorities', () {
    test('lock calls are critical, by name or as a message; the rest are '
        'not', () {
      final service = ProcessCacheService();
      for (final name in LockOp.names) {
        expect(
          service.priorityFor(name, const {}),
          CoordinatorPriority.critical,
        );
      }
      expect(
        service.priorityFor('x', const LockMessage('lockOwner', 'l')),
        CoordinatorPriority.critical,
      );
      for (final (op, name, args) in cache) {
        if (op is! LockOp) {
          expect(
            service.priorityFor(name, args),
            // It releases locks: an acquisition after it must not pass it.
            op is CacheFlushLocks
                ? CoordinatorPriority.critical
                : CoordinatorPriority.normal,
          );
        }
      }
      expect(WorkerReportService().bulkOperations, {'publish'});
    });
  });

  group('the clients send the names and maps of before', () {
    test('ProcessStore', () async {
      final channel = _Recording(
        (op) => switch (op) {
          'add' || 'forget' => true,
          'increment' || 'pruneExpired' => 1,
          'many' || 'manyWithTtl' => <String, Object?>{},
          _ => null,
        },
      );
      final store = ProcessStore(channel);
      await store.get('k');
      await store.many(['a']);
      await store.put('k', 1, ttl: const Duration(seconds: 2));
      await store.putMany({'a': 2});
      await store.add('k', 3);
      await store.increment('k', 4);
      await store.forget('k');
      await store.flush();
      await store.flushLocks();
      await store.pruneExpired();
      final near = ProcessStore(channel, l1Ttl: const Duration(minutes: 1));
      await near.get('n');
      await near.many(['m']);
      expect(channel.calls, [
        [
          'processCache',
          'get',
          {'key': 'k'},
        ],
        [
          'processCache',
          'many',
          {
            'keys': ['a'],
          },
        ],
        [
          'processCache',
          'put',
          {'key': 'k', 'value': 1, 'ttl': 2000},
        ],
        [
          'processCache',
          'putMany',
          {
            'values': {'a': 2},
            'ttl': null,
          },
        ],
        [
          'processCache',
          'add',
          {'key': 'k', 'value': 3, 'ttl': null},
        ],
        [
          'processCache',
          'increment',
          {'key': 'k', 'by': 4},
        ],
        [
          'processCache',
          'forget',
          {'key': 'k'},
        ],
        ['processCache', 'flush', <String, Object?>{}],
        ['processCache', 'flushLocks', <String, Object?>{}],
        ['processCache', 'pruneExpired', <String, Object?>{}],
        [
          'processCache',
          'getWithTtl',
          {'key': 'n'},
        ],
        [
          'processCache',
          'manyWithTtl',
          {
            'keys': ['m'],
          },
        ],
      ]);
    });

    test('ProcessStore locks, to a channel that takes maps only', () async {
      final channel = _Recording(
        (op) => switch (op) {
          'acquireLock' || 'refreshLock' || 'releaseLock' => true,
          _ => null,
        },
      );
      final store = ProcessStore(channel);
      await store.acquireLock('l', 'o', const Duration(seconds: 3));
      await store.refreshLock('l', 'o', const Duration(seconds: 4));
      await store.releaseLock('l', 'o');
      await store.forceReleaseLock('l');
      await store.lockOwner('l');
      expect(channel.calls, [
        [
          'processCache',
          'acquireLock',
          {'key': 'l', 'owner': 'o', 'ttl': 3000},
        ],
        [
          'processCache',
          'refreshLock',
          {'key': 'l', 'owner': 'o', 'ttl': 4000},
        ],
        [
          'processCache',
          'releaseLock',
          {'key': 'l', 'owner': 'o'},
        ],
        [
          'processCache',
          'forceReleaseLock',
          {'key': 'l'},
        ],
        [
          'processCache',
          'lockOwner',
          {'key': 'l'},
        ],
      ]);
    });

    test('WorkerReports', () async {
      final channel = _Recording(
        (op) => op == 'collect' ? <String, Object?>{'w': '"x"'} : null,
      );
      final reports = WorkerReports(channel, worker: 'w');
      await reports.publish('t', 'x');
      expect(await reports.collect('t'), {'w': 'x'});
      await reports.forget('t');
      expect(channel.calls, [
        [
          'worker_reports',
          'publish',
          {'topic': 't', 'worker': 'w', 'report': '"x"'},
        ],
        [
          'worker_reports',
          'collect',
          {'topic': 't'},
        ],
        [
          'worker_reports',
          'forget',
          {'topic': 't', 'worker': 'w'},
        ],
      ]);
    });
  });
}

/// A channel that only takes maps, and keeps what it was sent.
final class _Recording implements CoordinatorChannel {
  _Recording(this._answer);

  final Object? Function(String op) _answer;

  final List<List<Object?>> calls = [];

  @override
  StateScope get scope => StateScope.process;

  @override
  bool get isRemote => false;

  @override
  Future<Object?> call(
    String service,
    String op,
    Map<String, Object?> args, {
    Duration timeout = const Duration(seconds: 1),
  }) async {
    calls.add([service, op, Map.of(args)]);
    return _answer(op);
  }
}
