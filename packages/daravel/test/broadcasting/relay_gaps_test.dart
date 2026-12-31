import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../database/support/test_databases.dart';

/// The ids of the relayed messages are given out as they are written and
/// seen as they are committed: the reader of the database relay comes past
/// ids that are not there yet, and ids that never will be.
void main() {
  late Directory dir;
  late Application app;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('daravel_relay_gaps_');
    app = Application.configure(basePath: dir.path).withEnv({
      'APP_ENV': 'testing',
      'DB_DATABASE': '${dir.path}/relay.sqlite',
    }).create();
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
  });

  tearDown(() async {
    await app.shutdown();
    dir.deleteSync(recursive: true);
  });

  /// Runs [body] with a relay that reads into the list, and a way to commit
  /// the messages with the given ids.
  Future<void> reading(
    Future<void> Function(
      List<String> delivered,
      Future<void> Function(Iterable<int> ids) commit,
      List<String> queries,
    )
    body, {
    Iterable<int> before = const [],
  }) => app.run(() async {
    final db = App.make<DatabaseManager>();
    final delivered = <String>[];
    final queries = <String>[];
    Future<void> commit(Iterable<int> ids) =>
        db.table('broadcast_messages').insert([
          for (final id in ids)
            {
              'id': id,
              'origin': 'b',
              'channel': 'news',
              'frame': '$id',
              'created_at': DateTime.now().millisecondsSinceEpoch ~/ 1000,
            },
        ]);
    if (before.isNotEmpty) {
      await commit(before);
    }
    final relay = DatabaseBroadcastRelay(
      db,
      state: DatabaseChannelState(db, server: 'a'),
      poll: const Duration(milliseconds: 10),
    );
    await relay.start((channel, envelope) => delivered.add(envelope));
    final stop = db.listen((event) {
      if (event.sql.contains('broadcast_messages') &&
          event.sql.toLowerCase().startsWith('select')) {
        queries.add(event.sql);
      }
    });
    try {
      await body(delivered, commit, queries);
    } finally {
      stop();
      await relay.close();
    }
  });

  Future<void> until(bool Function() done) async {
    final deadline = DateTime.now().add(const Duration(seconds: 3));
    while (!done() && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  List<String> texts(Iterable<int> ids) => [for (final id in ids) '$id'];
  Iterable<int> ids(int from, int to) => [
    for (var id = from; id <= to; id++) id,
  ];

  test('messages committed long after later ones are delivered, each once, '
      'whichever part of them comes first', () async {
    await reading((delivered, commit, _) async {
      await commit([1]);
      await commit(ids(500, 700));
      await until(() => delivered.length == 202);
      expect(delivered, texts([1, ...ids(500, 700)]));
      delivered.clear();
      await commit([250]);
      await until(() => delivered.isNotEmpty);
      await commit([2, 499, 300]);
      await until(() => delivered.length == 4);
      await commit(ids(3, 249));
      await until(() => delivered.length == 251);
      expect(delivered, texts([250, 2, 300, 499, ...ids(3, 249)]));
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      expect(delivered, hasLength(251), reason: 'none twice');
    });
  });

  test('more late messages than one read takes come in their order', () async {
    await reading((delivered, commit, _) async {
      await commit([for (var id = 1002; id <= 1502; id += 2) id]);
      await until(() => delivered.length == 251);
      delivered.clear();
      await commit([...ids(1, 1001), 1501, 1503]);
      await until(() => delivered.length == 1003);
      expect(delivered, texts([...ids(1, 1001), 1501, 1503]));
    });
  });

  test('a message committed late is delivered also behind hundreds of ids that '
      'never come', () async {
    await reading((delivered, commit, _) async {
      // Every second id, as servers that write to a database each leave them.
      final even = [for (var id = 2; id <= 3002; id += 2) id];
      await commit(even);
      await until(() => delivered.length == even.length);
      await commit([1]);
      await until(() => delivered.length > even.length);
      expect(delivered.last, '1');
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      expect(delivered, hasLength(even.length + 1), reason: 'none twice');
    });
  });

  test('messages between hundreds of ids that never came are deleted a while '
      'after they were read', () async {
    await app.run(() async {
      final db = App.make<DatabaseManager>();
      final errors = <Object>[];
      final relay = DatabaseBroadcastRelay(
        db,
        state: DatabaseChannelState(db, server: 'a'),
        poll: const Duration(milliseconds: 10),
        onError: errors.add,
      );
      await relay.start((_, _) {});
      Future<void> commit(Iterable<int> ids) =>
          db.table('broadcast_messages').insert([
            for (final id in ids)
              {
                'id': id,
                'origin': 'b',
                'channel': 'news',
                'frame': '$id',
                'created_at': DateTime.now().millisecondsSinceEpoch ~/ 1000,
              },
          ]);
      await commit([for (var id = 2; id <= 3002; id += 2) id]);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      // The first look remembers what there is, the second one deletes that.
      relay.kept = const Duration(milliseconds: 300);
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (await db.table('broadcast_messages').count() > 0 &&
          errors.isEmpty &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await relay.close();
      expect(errors, isEmpty);
      expect(await db.table('broadcast_messages').count(), 0);
    });
  });

  test('a message under way as the reader starts is delivered, those sent '
      'before are not', () async {
    await reading(before: [...ids(1, 40), ...ids(42, 200)], (
      delivered,
      commit,
      _,
    ) async {
      await commit([41]);
      await commit([201]);
      await until(() => delivered.length == 2);
      expect(delivered, unorderedEquals(texts([41, 201])));
    });
  });

  test('a start whose first heartbeat fails is refused, and the next one hands '
      'out nothing that was sent before it', () async {
    await app.run(() async {
      final db = App.make<DatabaseManager>();
      Future<void> commit(Iterable<int> ids) =>
          db.table('broadcast_messages').insert([
            for (final id in ids)
              {
                'id': id,
                'origin': 'b',
                'channel': 'news',
                'frame': '$id',
                'created_at': DateTime.now().millisecondsSinceEpoch ~/ 1000,
              },
          ]);
      await commit(ids(1, 50));
      await db.statement(
        'ALTER TABLE broadcast_servers RENAME TO broadcast_servers_away',
      );
      final delivered = <String>[];
      final relay = DatabaseBroadcastRelay(
        db,
        state: DatabaseChannelState(db, server: 'a'),
        poll: const Duration(milliseconds: 10),
      );
      Future<void> start() =>
          relay.start((channel, envelope) => delivered.add(envelope));
      Object? refused;
      try {
        await start();
      } on Object catch (error) {
        refused = error;
      }
      await until(() => delivered.isNotEmpty || refused != null);
      expect(delivered, isEmpty, reason: 'sent before this server started');
      expect('$refused', contains('broadcast_servers'));

      await db.statement(
        'ALTER TABLE broadcast_servers_away RENAME TO broadcast_servers',
      );
      await commit([51]);
      await start();
      await commit([52]);
      await until(() => delivered.isNotEmpty);
      await relay.close();
      expect(delivered, ['52']);
    });
  });

  test('what is sent now does not wait for every part of what came '
      'late', () async {
    await app.run(() async {
      final db = App.make<DatabaseManager>();
      Future<void> commit(Iterable<int> ids) =>
          db.table('broadcast_messages').insert([
            for (final id in ids)
              {
                'id': id,
                'origin': 'b',
                'channel': 'news',
                'frame': '$id',
                'created_at': DateTime.now().millisecondsSinceEpoch ~/ 1000,
              },
          ]);
      final delivered = <String>[];
      final relay = DatabaseBroadcastRelay(
        db,
        state: DatabaseChannelState(db, server: 'a'),
        poll: const Duration(seconds: 1),
      );
      await relay.start((channel, envelope) => delivered.add(envelope));
      await commit([5001]);
      await until(() => delivered.length == 1);
      await db.transaction(() async {
        for (var from = 1; from < 4500; from += 500) {
          await commit(ids(from, from + 499));
        }
        await commit([5002]);
      });
      await until(() => delivered.length > 1);
      final since = Stopwatch()..start();
      await until(() => delivered.contains('5002'));
      expect(since.elapsed, lessThan(const Duration(seconds: 2)));
      expect(delivered, hasLength(4502));
      await relay.close();
    });
  });

  test('ids that never come cost a read a second, and nothing without '
      'them', () async {
    await reading((delivered, commit, queries) async {
      await commit(ids(1, 10));
      await until(() => delivered.length == 10);
      queries.clear();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(queries.toSet(), hasLength(1), reason: '$queries');
      // As a transaction that rolls back leaves them.
      await commit(ids(20, 30));
      await until(() => delivered.length == 21);
      await Future<void>.delayed(const Duration(milliseconds: 2500));
      queries.clear();
      await Future<void>.delayed(const Duration(milliseconds: 2000));
      expect(queries.length, lessThanOrEqualTo(6), reason: '$queries');
      expect(delivered, hasLength(21));
    });
  });
}
