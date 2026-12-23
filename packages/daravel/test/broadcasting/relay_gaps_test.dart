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
