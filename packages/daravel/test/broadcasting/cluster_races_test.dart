import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../database/support/test_databases.dart';

/// Holds or fails the statements of one server that match a pattern, to put
/// another server's between two of them.
final class SqlGate {
  final List<_Hold> _holds = [];

  /// Holds the next statement outside a transaction that matches [pattern]:
  /// before it runs, or its result once it has run ([after]).
  SqlHold hold(Pattern pattern, {bool after = false}) {
    final hold = _Hold(pattern, after);
    _holds.add(hold);
    return hold;
  }

  /// Statements that match it fail, as with a database that is away.
  Pattern? failing;

  /// The answer of the next statement that matches it is lost: it ran.
  Pattern? losing;

  /// The statements that ran.
  final List<String> statements = [];

  Future<T> _pass<T>(String sql, Future<T> Function() run) async {
    if (failing case final pattern? when sql.contains(pattern)) {
      throw StateError('The database is away.');
    }
    if (losing case final pattern? when sql.contains(pattern)) {
      losing = null;
      await run();
      throw StateError('The connection is gone.');
    }
    final at = _holds.indexWhere((hold) => sql.contains(hold.pattern));
    if (at < 0) {
      return _run(sql, run);
    }
    final hold = _holds.removeAt(at);
    if (!hold.after) {
      hold._reached.complete();
      await hold._open.future;
      return _run(sql, run);
    }
    final result = await _run(sql, run);
    hold._reached.complete();
    await hold._open.future;
    return result;
  }

  Future<T> _run<T>(String sql, Future<T> Function() run) {
    statements.add(sql);
    return run();
  }
}

/// A statement held by a [SqlGate].
abstract interface class SqlHold {
  /// Completes once the statement waits.
  Future<void> get reached;

  /// Lets it go on.
  void open();
}

final class _Hold implements SqlHold {
  _Hold(this.pattern, this.after);

  final Pattern pattern;
  final bool after;
  final Completer<void> _reached = Completer<void>();
  final Completer<void> _open = Completer<void>();

  @override
  Future<void> get reached => _reached.future.timeout(
    const Duration(seconds: 10),
    onTimeout: () => fail('nothing matched $pattern'),
  );
  @override
  void open() => _open.complete();
}

/// A driver whose statements pass a [SqlGate].
final class RacingDriver implements DatabaseDriver {
  /// [_inner], behind [gate].
  RacingDriver(this._inner, this.gate);

  final DatabaseDriver _inner;

  /// What the statements pass.
  final SqlGate gate;

  @override
  SqlDialect get dialect => _inner.dialect;
  @override
  String get name => _inner.name;
  @override
  bool get isConnected => _inner.isConnected;
  @override
  Future<void> connect() => _inner.connect();
  @override
  Future<void> close() => _inner.close();
  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => gate._pass(sql, () => _inner.select(sql, bindings));
  @override
  Future<int> execute(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => gate._pass(sql, () => _inner.execute(sql, bindings));
  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => gate._pass(sql, () => _inner.insertGetId(sql, bindings));
  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) =>
      gate._pass('begin', () => _inner.transaction(body));
}

/// Opens a [DatabaseManager] of one server on the database the others use,
/// through a [RacingDriver] on [gate].
typedef RacingOpener = DatabaseManager Function(SqlGate gate);

const _tables = [
  'broadcast_messages',
  'broadcast_members',
  'broadcast_servers',
  'broadcast_cache',
];

const _room = 'presence-room';

/// The orders of steps in which a TLA+ model of the servers
/// (test_models/broadcasting) lost members and events, each step held where
/// the model stopped it. On MySQL and MariaDB too, by
/// daravel_mysql/test/orm_matrix_test.dart.
void clusterRaceTests(RacingOpener open) {
  final managers = <DatabaseManager>[];
  late DatabaseManager db;
  late Future<void> Function() release;

  /// The database as one server has it.
  (DatabaseManager, SqlGate) own() {
    final gate = SqlGate();
    final db = open(gate);
    managers.add(db);
    return (db, gate);
  }

  setUp(() async {
    (db, _) = own();
    release = await holdTables(db, _tables);
    final schema = SchemaBuilder(await db.executor());
    await const CreateBroadcastingTables().down(schema);
    await const CreateBroadcastingTables().up(schema);
  });

  tearDown(() async {
    await const CreateBroadcastingTables().down(
      SchemaBuilder(await db.executor()),
    );
    await release();
    for (final manager in managers) {
      await manager.closeAll();
    }
    managers.clear();
  });

  /// A server [name], which has sent its first heartbeat.
  Future<(DatabaseChannelState, SqlGate)> server(
    String name, {
    int beats = 1,
  }) async {
    final (db, gate) = own();
    final state = DatabaseChannelState(db, server: name);
    for (var i = 0; i < beats; i++) {
      await state.beat();
    }
    return (state, gate);
  }

  /// One that may take others for dead.
  Future<(DatabaseChannelState, SqlGate)> steady(String name) =>
      server(name, beats: 4);

  Future<Map<Object?, Object?>> join(
    DatabaseChannelState state,
    String socket,
    String user, {
    int? max,
  }) async =>
      (await state.call('join', {
            'channel': _room,
            'socket': socket,
            'user_id': user,
            'user_info': {'name': 'user $user'},
            'max_members': max,
          }))!
          as Map;

  Future<Object?> leave(DatabaseChannelState state, String socket) =>
      state.call('leave', {'channel': _room, 'socket': socket});

  Future<Object?> users(DatabaseChannelState state) =>
      state.call('users', {'channel': _room});

  /// The heartbeats of [name] stopped [seconds] ago.
  Future<void> silence(String name, {int seconds = 100}) =>
      db.table('broadcast_servers').where('server', 'like', '$name%').update({
        'seen_at': DateTime.now().millisecondsSinceEpoch ~/ 1000 - seconds,
      });

  /// What the clients of every server were told: `+7` for a user who joined,
  /// `-7` for one who left.
  Future<List<String>> told() async => [
    for (final row in await db.table('broadcast_messages').orderBy('id').get())
      if (jsonDecode('${row['frame']}'.substring(1)) case {
        'event': final String event,
        'data': final String data,
      })
        '${event.endsWith('added') ? '+' : '-'}'
            '${(jsonDecode(data) as Map)['user_id']}',
  ];

  Future<int> rows() => db.table('broadcast_members').count();

  final servers = RegExp(
    '^select.*from .broadcast_servers',
    caseSensitive: false,
  );

  test('a member who subscribes again is on the channel all the '
      'while', () async {
    final (a, gate) = await server('a');
    final (b, _) = await server('b');
    await join(a, '7.1', '7');
    await join(a, '8.1', '8');
    final writing = gate.hold(
      RegExp('^(insert|update).*broadcast_members', caseSensitive: false),
    );
    final again = join(a, '7.1', '7');
    await writing.reached;
    final seen = await users(b);
    writing.open();
    expect(seen, ['7', '8']);
    expect((await again)['added'], isFalse);
    expect((await again)['members']! as Map, hasLength(2));
    expect(await rows(), 2);
  });

  test('a connection with two rows of an older version has one once it '
      'subscribes again', () async {
    final (a, _) = await server('a');
    await join(a, '7.1', '7');
    final row = (await db.table('broadcast_members').first())!..remove('id');
    await db.table('broadcast_members').insert([
      {...row, 'user_id': '8'},
      row,
    ]);
    final again = await join(a, '7.1', '7');
    expect(again['added'], isFalse);
    expect((again['members']! as Map).keys, ['7']);
    expect(await rows(), 1);
  });

  test(
    'and also when another server deletes both of them as it does',
    () async {
      final (a, gate) = await server('a');
      await join(a, '7.1', '7');
      final row = (await db.table('broadcast_members').first())!..remove('id');
      await db.table('broadcast_members').insert(row);
      final writing = gate.hold(
        RegExp('^update.*broadcast_members', caseSensitive: false),
      );
      final again = join(a, '7.1', '7');
      await writing.reached;
      await db.table('broadcast_members').delete();
      writing.open();
      await again;
      expect(await rows(), 1);
    },
  );

  test('the members of a silent server take no place under a limit', () async {
    final (a, _) = await server('a');
    await join(a, '7.1', '7', max: 1);
    // Too young to drop anybody: they only do not count.
    final (b, _) = await server('b');
    expect((await join(b, '8.1', '8', max: 1))['full'], isTrue);
    await silence('a');
    expect((await join(b, '8.1', '8', max: 1))['added'], isTrue);
    expect(await rows(), 2);
  });

  test('a member whose leave failed twice is gone with the next '
      'heartbeat', () async {
    final (a, gate) = await server('a');
    final (b, _) = await server('b');
    await join(a, '7.1', '7');
    await join(a, '7.2', '7');
    await join(a, '8.1', '8');
    await a.call('join', {'channel': 'news', 'socket': '8.1'});
    gate.failing = 'broadcast_members';
    for (final (channel, socket) in [
      (_room, '7.1'),
      (_room, '8.1'),
      ('news', '8.1'),
    ]) {
      for (var i = 0; i < 2; i++) {
        await expectLater(
          a.call('leave', {'channel': channel, 'socket': socket}),
          throwsStateError,
        );
      }
    }
    // It is away still, for transactions as well.
    gate.failing = RegExp('broadcast_members|begin');
    await expectLater(a.beat(), throwsStateError);
    gate.failing = null;
    expect(await rows(), 4);
    await a.beat();
    expect(await rows(), 1);
    // The other connection of that user is on the channel still.
    expect(await users(b), ['7']);
    expect(await told(), ['-8']);
    await a.beat();
    expect(await told(), ['-8'], reason: 'told once');
  });

  for (final how in ['refused', 'failed']) {
    test('also when its connection subscribed since, which was $how', () async {
      final (a, gate) = await server('a');
      await join(a, '7.1', '7', max: 1);
      gate.failing = 'broadcast_members';
      await expectLater(leave(a, '7.1'), throwsStateError);
      if (how == 'refused') {
        gate.failing = null;
        expect((await join(a, '7.1', '8', max: 1))['full'], isTrue);
      } else {
        await expectLater(join(a, '7.1', '7'), throwsStateError);
        gate.failing = null;
      }
      await a.beat();
      expect(await rows(), 0);
      expect(await told(), ['-7']);
    });
  }

  test('a leave that failed as the heartbeat makes up for others is the one '
      'that is told', () async {
    final (a, gate) = await server('a');
    // More than one part of them.
    gate.failing = 'broadcast_members';
    for (var i = 0; i < 500; i++) {
      await expectLater(
        a.call('leave', {'channel': 'news', 'socket': '1.$i'}),
        throwsStateError,
      );
    }
    gate.failing = null;
    await join(a, '7.1', '7');
    gate.failing = 'broadcast_members';
    await expectLater(leave(a, '7.1'), throwsStateError);
    gate.failing = null;
    final first = gate.hold('begin');
    final beaten = a.beat();
    await first.reached;
    await join(a, '7.1', '8');
    gate.losing = RegExp('^delete.*broadcast_members', caseSensitive: false);
    await expectLater(leave(a, '7.1'), throwsStateError);
    first.open();
    await beaten;
    await a.beat();
    expect(await told(), ['-8']);
  });

  test('who joined elsewhere as their leave was made up for is told of with '
      'the next heartbeat, when the database went away', () async {
    final (a, gate) = await steady('a');
    final (b, _) = await server('b');
    await join(a, '7.1', '7');
    gate.failing = 'broadcast_members';
    await expectLater(leave(a, '7.1'), throwsStateError);
    gate.failing = null;
    final deleted = gate.hold('begin', after: true);
    final done = expectLater(a.beat(), throwsStateError);
    await deleted.reached;
    await join(b, '7.2', '7');
    gate.failing = 'broadcast_members';
    deleted.open();
    await done;
    gate.failing = null;
    await a.beat();
    expect(await told(), ['-7', '+7']);
    await a.beat();
    expect(await told(), ['-7', '+7'], reason: 'told once');
  });

  // On PostgreSQL and MySQL the other server may join while the delete is not
  // committed: it sees the row that goes, and says nobody new came.
  for (final how in ['leave is made up for', 'server is buried']) {
    test('a member who joins elsewhere as their $how is told of '
        'again', () async {
      final (a, gate) = await steady('a');
      final (b, _) = await server('b');
      final (c, _) = await server('c');
      if (how == 'server is buried') {
        await join(c, '7.1', '7');
        await silence('c');
      } else {
        await join(a, '7.1', '7');
        gate.failing = 'broadcast_members';
        await expectLater(leave(a, '7.1'), throwsStateError);
        gate.failing = null;
      }
      // Done, and the answer is on its way.
      final deleted = gate.hold('begin', after: true);
      final done = how == 'server is buried' ? a.prune() : a.beat();
      await deleted.reached;
      await join(b, '7.2', '7');
      deleted.open();
      await done;
      expect(await users(a), ['7']);
      expect(await told(), ['-7', '+7'], reason: 'they show who is there');
    });
  }

  test('a member whose row went with a try whose answer was lost is told of '
      'with the next heartbeat', () async {
    final (a, gate) = await server('a');
    await join(a, '7.1', '7');
    gate.losing = RegExp('^delete.*broadcast_members', caseSensitive: false);
    await expectLater(leave(a, '7.1'), throwsStateError);
    expect(await rows(), 0);
    gate.failing = 'broadcast_members';
    await expectLater(leave(a, '7.1'), throwsStateError);
    gate.failing = null;
    await a.beat();
    expect(await told(), ['-7']);
    await a.beat();
    expect(await told(), ['-7'], reason: 'told once');
  });

  test('a leave that came through at its second try is not made '
      'again', () async {
    final (a, gate) = await server('a');
    await join(a, '7.1', '7');
    gate.failing = 'broadcast_members';
    await expectLater(leave(a, '7.1'), throwsStateError);
    gate.failing = null;
    expect((await leave(a, '7.1'))! as Map, {'removed': '7'});
    await a.beat();
    expect(await told(), isEmpty);
  });

  test('a member who subscribes again as the heartbeat makes up for the leave '
      'before stays', () async {
    final (a, gate) = await server('a');
    final (b, _) = await server('b');
    await join(a, '7.1', '7');
    gate.failing = 'broadcast_members';
    await expectLater(leave(a, '7.1'), throwsStateError);
    gate.failing = null;
    // It is about to delete the row.
    final deleting = gate.hold('begin');
    final beaten = a.beat();
    await deleting.reached;
    final joined = join(a, '7.1', '7');
    // It may as well wait until the leave is made up for.
    await Future.any([
      joined,
      Future<void>.delayed(const Duration(milliseconds: 300)),
    ]);
    deleting.open();
    await beaten;
    expect((await joined)['added'], isTrue, reason: 'they heard of a leave');
    expect(await rows(), 1);
    expect(await users(b), ['7']);
  });

  group('a server that lives', () {
    test('puts a member back whose connection was refused as another '
        'user', () async {
      final (a, _) = await server('a');
      await join(a, '7.1', '7', max: 1);
      expect((await join(a, '7.1', '8', max: 1))['full'], isTrue);
      final (b, _) = await steady('b');
      await silence('a');
      await b.prune();
      expect(await users(b), isEmpty);
      await a.beat();
      expect(await users(b), ['7']);
    });

    test('keeps its members when it sends a heartbeat after another one '
        'chose it as dead', () async {
      final (a, _) = await server('a');
      await join(a, '7.1', '7');
      final (b, gate) = await steady('b');
      await silence('a');
      final chosen = gate.hold(servers, after: true);
      final pruned = b.prune();
      await chosen.reached;
      await a.beat();
      chosen.open();
      await pruned;
      expect(await users(b), ['7']);
      expect(await told(), isEmpty);
    });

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
      await b.prune();
      expect(await users(b), isEmpty);
      expect(await told(), ['-7']);
      await a.beat();
      expect(await users(b), ['7']);
      expect(await b.call('channels', {'prefix': ''}), {_room: 2, 'news': 1});
      expect(await told(), ['-7', '+7']);
      expect((await leave(a, '7.1'))! as Map, {'removed': null});
      expect((await leave(a, '7.2'))! as Map, {'removed': '7'});
      // Nothing is put back twice.
      await a.beat();
      await a.beat();
      expect(await told(), ['-7', '+7']);
      expect(await rows(), 1);
    });

    test('whose first heartbeat failed keeps the members who joined '
        'meanwhile', () async {
      final (own1, gate) = own();
      final a = DatabaseChannelState(own1, server: 'a');
      gate.failing = 'broadcast_';
      await expectLater(a.beat(), throwsStateError);
      gate.failing = null;
      await join(a, '7.1', '7');
      await a.beat();
      final (b, _) = await server('b');
      expect(await users(b), ['7']);
      expect(await told(), isEmpty);
    });

    test('puts back who joined while it was buried, once', () async {
      final (a, gate) = await server('a');
      final (b, _) = await steady('b');
      await silence('a');
      // Written, and the answer is on its way.
      final written = gate.hold(
        RegExp('^insert.*broadcast_members', caseSensitive: false),
        after: true,
      );
      final joined = join(a, '7.1', '7');
      await written.reached;
      await b.prune();
      await a.beat();
      written.open();
      expect((await joined)['added'], isTrue);
      expect(await users(b), ['7']);
      expect(await rows(), 1);
      expect((await leave(a, '7.1'))! as Map, {'removed': '7'});
      expect(await rows(), 0);
    });

    test('says that a member left who was deleted before the join was '
        'answered', () async {
      final (a, gate) = await server('a');
      final (b, _) = await steady('b');
      await silence('a');
      // It has read the members, itself among them.
      final read = gate.hold(
        RegExp('^select.*broadcast_members.*order by', caseSensitive: false),
        after: true,
      );
      final joined = join(a, '7.1', '7');
      await read.reached;
      await b.prune();
      read.open();
      expect((await joined)['added'], isTrue, reason: 'the clients are told');
      expect(await leave(a, '7.1'), {'removed': '7'});
      expect(await leave(a, '7.1'), {'removed': null});
    });

    test('says that a member left when the answer was lost and it tries '
        'again', () async {
      final (a, gate) = await server('a');
      await join(a, '7.1', '7');
      gate.losing = RegExp('^delete.*broadcast_members', caseSensitive: false);
      await expectLater(leave(a, '7.1'), throwsStateError);
      expect(await rows(), 0);
      expect(await leave(a, '7.1'), {'removed': '7'});
    });

    test('does not put back who leaves meanwhile', () async {
      final (a, gate) = await server('a');
      await join(a, '7.1', '7');
      await join(a, '8.1', '8');
      final (b, _) = await steady('b');
      await silence('a');
      await b.prune();
      // It has seen that its members are gone, and is about to write them.
      final writes = gate.hold('begin');
      final beaten = a.beat();
      await writes.reached;
      expect(await leave(a, '7.1'), {'removed': '7'}, reason: 'as they know');
      writes.open();
      await beaten;
      expect(await users(b), ['8']);
      expect(await rows(), 1);
      expect(
        (await told()).where((user) => user.endsWith('7')).last,
        '-7',
        reason: 'the clients do not show who left',
      );
    });

    test('puts its members back when they were deleted while it was silent, '
        'and its heartbeat was not', () async {
      final (a, _) = await server('a');
      await join(a, '7.1', '7');
      addTearDown(Clock.restore);
      Clock.travel(const Duration(seconds: 61));
      // As a server of 1.32 does that chose it before this heartbeat: it
      // deletes the members by the name, and leaves the server.
      await a.beat();
      await db.table('broadcast_members').delete();
      await a.beat();
      expect(await users(a), ['7']);
      expect(await told(), ['+7']);
    });

    test('tells once more of a member who subscribes again after it was '
        'silent', () async {
      final (a, _) = await server('a');
      await join(a, '7.1', '7');
      expect((await join(a, '7.1', '7'))['added'], isFalse);
      final (b, _) = await server('b');
      await join(b, '7.2', '7');
      addTearDown(Clock.restore);
      Clock.travel(const Duration(seconds: 40));
      await b.beat();
      expect(await leave(b, '7.2'), {'removed': '7'}); // that was told
      await a.beat();
      expect((await join(a, '7.1', '7'))['added'], isTrue);
      await a.beat();
      expect((await join(a, '7.1', '7'))['added'], isFalse);
    });

    test('and of one whose answer took as long', () async {
      final (a, gate) = await server('a');
      await join(a, '7.1', '7');
      final (b, _) = await server('b');
      await join(b, '7.2', '7');
      final read = gate.hold(
        RegExp('^select.*broadcast_members.*order by', caseSensitive: false),
        after: true,
      );
      final joined = join(a, '7.1', '7');
      await read.reached;
      addTearDown(Clock.restore);
      Clock.travel(const Duration(seconds: 40));
      await b.beat();
      expect(await leave(b, '7.2'), {'removed': '7'});
      await a.beat();
      await a.beat();
      read.open();
      expect((await joined)['added'], isTrue);
    });

    test('keeps a member who subscribes again as it is put back', () async {
      final (a, gate) = await server('a');
      await join(a, '7.1', '7');
      final (b, _) = await steady('b');
      await silence('a');
      await b.prune();
      // Put back, and the answer is on its way.
      final writes = gate.hold('begin', after: true);
      final beaten = a.beat();
      await writes.reached;
      // The new row is there, and the join not through.
      final read = gate.hold(
        RegExp('^select.*broadcast_members.*order by', caseSensitive: false),
        after: true,
      );
      final joined = join(a, '7.1', '7');
      // It may as well wait until the other is put back.
      await Future.any([
        read.reached,
        Future<void>.delayed(const Duration(milliseconds: 300)),
      ]);
      writes.open();
      await beaten;
      read.open();
      await joined;
      expect(await users(b), ['7']);
      expect(await rows(), 1);
      expect(await told(), ['-7', '+7']);
      expect(await leave(a, '7.1'), {'removed': '7'});
    });

    test('tells of a member who was said to have left while it was silent, '
        'though nobody deleted it', () async {
      final (a, _) = await server('a');
      await join(a, '7.1', '7');
      final (b, _) = await server('b');
      await join(b, '7.2', '7');
      addTearDown(Clock.restore);
      Clock.travel(const Duration(seconds: 40));
      await b.beat();
      // As the connections of a silent server do not count.
      expect(await leave(b, '7.2'), {'removed': '7'});
      await a.beat();
      await a.beat();
      expect(await users(b), ['7']);
      expect(await told(), ['+7']);
      await a.beat();
      expect(await told(), ['+7'], reason: 'once');
    });

    test('does not tell of one who leaves as it tells of all', () async {
      final (a, gate) = await server('a');
      await join(a, '7.1', '7');
      addTearDown(Clock.restore);
      Clock.travel(const Duration(seconds: 40));
      await a.beat();
      final writes = gate.hold('begin');
      final beaten = a.beat();
      await writes.reached;
      expect(await leave(a, '7.1'), {'removed': '7'});
      writes.open();
      await beaten;
      expect((await told()).lastOrNull, isNot('+7'));
      expect(await rows(), 0);
    });
  });

  group('a server that started again', () {
    test('keeps its new members when its earlier life is buried', () async {
      final (first, _) = await server('a');
      await join(first, '7.1', '7');
      final (b, gate) = await steady('b');
      await silence('a');
      final chosen = gate.hold(servers, after: true);
      final pruned = b.prune();
      await chosen.reached;
      final (second, _) = await server('a');
      await join(second, '8.1', '8');
      chosen.open();
      await pruned;
      expect(await users(b), ['8']);
      expect(await told(), ['-7'], reason: 'once');
    });

    test('is not buried by a server of 1.32 for its earlier life', () async {
      final (first, _) = await server('a');
      await join(first, '7.1', '7');
      // It reads the names of the dead once.
      final names = await db.table('broadcast_servers').get();
      final (second, _) = await server('a');
      await join(second, '8.1', '8');
      for (final row in names) {
        await db
            .table('broadcast_members')
            .where('server', row['server'])
            .delete();
      }
      expect(await users(second), ['8']);
    });

    test('deletes the members of an earlier life in 1.32', () async {
      await db.table('broadcast_servers').insert({
        'server': 'a',
        'seen_at': DateTime.now().millisecondsSinceEpoch ~/ 1000,
      });
      await db.table('broadcast_members').insert({
        'server': 'a',
        'socket': '7.1',
        'channel': _room,
        'user_id': '7',
        'created_at': 1,
      });
      final (a, _) = await server('a');
      expect(await users(a), isEmpty);
      expect(await told(), ['-7']);
    });
  });

  group('the members of a server that died are found', () {
    /// As a minute later.
    Future<void> age() =>
        db.table('broadcast_members').update({'created_at': 1});

    test('when they joined before it was forgotten', () async {
      final (a, _) = await server('a');
      final (b, gate) = await steady('b');
      await silence('a');
      final forgets = gate.hold(
        RegExp('^(delete.*broadcast_servers|begin)', caseSensitive: false),
      );
      final pruned = b.prune();
      await forgets.reached;
      await join(a, '7.1', '7'); // under way when it fell silent; it dies
      forgets.open();
      await pruned;
      await age();
      await b.prune();
      expect(await rows(), 0);
    });

    test('when they joined after it was forgotten', () async {
      final (a, _) = await server('a');
      final (b, _) = await steady('b');
      await silence('a');
      await b.prune();
      await join(a, '7.1', '7');
      await b.prune();
      expect(await rows(), 1, reason: 'it may live, and say so');
      await age();
      await b.prune();
      expect(await rows(), 0);
      expect(await told(), ['-7']);
    });
  });

  group('the relay', () {
    /// A relay of a server [name] that reads into the list.
    Future<(List<String>, DatabaseBroadcastRelay, SqlGate)> reading(
      String name, {
      Duration kept = const Duration(minutes: 1),
    }) async {
      final (db, gate) = own();
      final delivered = <String>[];
      final relay = DatabaseBroadcastRelay(
        db,
        state: DatabaseChannelState(db, server: name),
        poll: const Duration(milliseconds: 10),
      )..kept = kept;
      await relay.start((_, envelope) => delivered.add(envelope));
      addTearDown(relay.close);
      return (delivered, relay, gate);
    }

    /// The message [id] can be seen from now on; it was written [ago].
    Future<void> commit(int id, {int ago = 0}) =>
        db.table('broadcast_messages').insert({
          'id': id,
          'origin': 'c',
          'channel': 'news',
          'frame': '$id',
          'created_at': DateTime.now().millisecondsSinceEpoch ~/ 1000 - ago,
        });

    Future<void> commitIn(DatabaseManager db, String frame) =>
        db.table('broadcast_messages').insert({
          'origin': 'c',
          'channel': 'news',
          'frame': frame,
          'created_at': DateTime.now().millisecondsSinceEpoch ~/ 1000,
        });

    Future<void> until(FutureOr<bool> Function() done) async {
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (!await done() && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }

    test('delivers what was under way as it started, in front of the first '
        'message there was', () async {
      await commit(2);
      final (delivered, _, _) = await reading('a');
      await commit(1);
      await until(() => delivered.isNotEmpty);
      expect(delivered, ['1']);
    });

    test('delivers the message of a transaction that was open as it '
        'started', () async {
      if (db.dialectOf() == SqlDialect.sqlite) {
        markTestSkipped('one transaction at a time');
        return;
      }
      final (sent, commits) = (Completer<void>(), Completer<void>());
      final (other, _) = own();
      final slow = other.transaction(() async {
        await commitIn(other, 'slow');
        sent.complete();
        await commits.future;
      });
      await sent.future;
      await commitIn(db, 'fast');
      final (delivered, _, _) = await reading('a');
      commits.complete();
      await slow;
      await until(() => delivered.isNotEmpty);
      expect(delivered, ['slow']);
    });

    test('looks once more before it gives a message up', () async {
      const kept = Duration(milliseconds: 500);
      final (delivered, _, gate) = await reading('a', kept: kept);
      await commit(2);
      await until(() => delivered.isNotEmpty);
      // It looks for 1, which is not there; it is a moment later.
      final looked = gate.hold(
        RegExp(r'^select.*broadcast_messages.* in \(', caseSensitive: false),
        after: true,
      );
      await looked.reached;
      await commit(1);
      await Future<void>.delayed(kept);
      looked.open();
      await until(() => delivered.length == 2);
      expect(delivered, ['2', '1']);
    });

    test(
      'keeps a message that was committed late as long as any other',
      () async {
        final (delivered, _, _) = await reading(
          'a',
          kept: const Duration(milliseconds: 800),
        );
        await commit(2);
        await until(() => delivered.isNotEmpty);
        // Another server reads it a moment later than this one deletes.
        await Future<void>.delayed(const Duration(milliseconds: 600));
        await commit(1, ago: 61);
        final committed = DateTime.now();
        Future<bool> there() async =>
            await db.table('broadcast_messages').where('id', 1).exists();
        await until(() async => !await there());
        expect(await there(), isFalse, reason: 'it is deleted in the end');
        expect(
          DateTime.now().difference(committed).inMilliseconds,
          greaterThan(780),
        );
      },
    );
  });
}

void main() {
  group('sqlite', () {
    late Directory dir;
    setUpAll(
      () => dir = Directory.systemTemp.createTempSync('daravel_cluster_'),
    );
    tearDownAll(() => dir.deleteSync(recursive: true));
    clusterRaceTests(
      (gate) => DatabaseManager(
        DatabaseConfig(
          defaultConnection: 'sqlite',
          connections: {
            'sqlite': ConnectionConfig(
              driver: 'sqlite',
              database: '${dir.path}/shared.sqlite',
            ),
          },
        ),
        drivers: {
          'sqlite': (name, connection) =>
              RacingDriver(SqliteDriver.fromConfig(name, connection), gate),
        },
      ),
    );
  });
  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url != null && url.isNotEmpty) {
    group(
      'pgsql',
      () => clusterRaceTests(
        (gate) => DatabaseManager(
          postgresFromUrl(url).config,
          drivers: {
            'pgsql': (name, connection) =>
                RacingDriver(PostgresDriver.fromConfig(name, connection), gate),
          },
        ),
      ),
      tags: 'integration',
    );
  }
}
