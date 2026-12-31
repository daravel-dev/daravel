import 'dart:async';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/fake_postgres.dart';

// Two saves of one model at once: when both are done, the model says of each
// column what the row holds, and what it holds that the row does not is still
// to be saved.

final class Point extends Model {
  static final definition = ModelDefinition<Point>(
    table: 'points',
    factory: Point.new,
    guarded: [],
    timestamps: false,
  );
  @override
  ModelDefinition<Point> get modelDefinition => definition;
}

/// No wait of these tests is longer.
const _bound = Duration(seconds: 10);

void main() {
  test('a value set back while the save that wrote the other runs is still '
      'to be saved', () async {
    final x = Completer<void>();
    final y = Completer<void>();
    final sentX = Completer<void>();
    final database = FakeTransactions(
      errors: {
        r'UPDATE "points" SET "x" = $1 WHERE "points"."id" = $2': () async {
          sentX.complete();
          await x.future;
          return null;
        },
        r'UPDATE "points" SET "y" = $1 WHERE "points"."id" = $2': () async {
          await y.future;
          return null;
        },
      },
    );
    final server = await FakePostgres.start(
      onBatch: (session, last) => last == ''
          ? session.send(Reply.trusted)
          : database.answer(session, last),
    );
    final driver = PostgresDriver(
      host: '127.0.0.1',
      port: server.port,
      database: 'x',
      username: 'x',
      password: 'x',
    );
    addTearDown(() async {
      await driver.close();
      await server.stop();
    });
    final db = DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'pgsql',
        connections: {
          'pgsql': ConnectionConfig(driver: 'pgsql', database: 'x'),
        },
      ),
      drivers: {'pgsql': (_, _) => driver},
    );
    // Before the server stops: what it holds back is let go.
    addTearDown(() {
      for (final gate in [x, y]) {
        if (!gate.isCompleted) {
          gate.complete();
        }
      }
    });
    await driver.connect();
    await db.executor();

    final point = Point.definition.hydrate({'id': 1, 'x': 0, 'y': 0}, db: db)
      ..setAttr('x', 1);
    final first = point.save();
    await Future.any([
      sentX.future,
      first.then((_) => fail('not the update that is held: ${database.seen}')),
    ]).timeout(_bound);
    point
      ..setAttr('x', 0)
      ..setAttr('y', 1);
    final second = point.save();
    x.complete();
    await first.timeout(_bound);
    y.complete();
    await second.timeout(_bound);

    expect(point.original, {'id': 1, 'x': 1, 'y': 1});
    expect(point.getDirty(), {'x': 0});
  });

  test('however they overlap', () async {
    for (var seed = 0; seed < 400; seed++) {
      final random = Random(seed);
      final held = _HeldUpdates({'id': 1, 'x': 0, 'y': 0, 'z': 0});
      final db = DatabaseManager(
        const DatabaseConfig(
          defaultConnection: 'held',
          connections: {
            'held': ConnectionConfig(driver: 'held', database: 'x'),
          },
        ),
        drivers: {'held': (_, _) => held},
      );
      await db.executor();
      final point = Point.definition.hydrate({...held.row}, db: db);
      final saves = <Future<void>>[];
      (Object, StackTrace)? failure;
      for (var step = 0; step < 14; step++) {
        switch (random.nextInt(5)) {
          case 0 || 1:
            point.setAttr('xyz'[random.nextInt(3)], random.nextInt(3));
          case 2:
            saves.add(
              point.save().then<void>(
                (_) {},
                onError: (Object error, StackTrace stack) =>
                    failure ??= (error, stack),
              ),
            );
          case 3 when held.pending.isNotEmpty:
            held.answer(random.nextInt(held.pending.length));
        }
        for (var turn = random.nextInt(6); turn > 0; turn--) {
          await null;
        }
      }
      var isDone = false;
      unawaited(Future.wait(saves).then((_) => isDone = true));
      for (var turn = 0; !isDone; turn++) {
        if (turn == 1000) {
          fail('seed $seed: a save does not end');
        }
        if (held.pending.isNotEmpty) {
          held.answer(random.nextInt(held.pending.length));
        }
        await Future<void>.delayed(Duration.zero);
      }
      if (failure case (final error, final stack)?) {
        fail('seed $seed: $error\n$stack');
      }
      expect(point.original, held.row, reason: 'seed $seed');
      expect(point.getDirty(), {
        for (final MapEntry(:key, :value) in point.attributes.entries)
          if (held.row[key] != value) key: value,
      }, reason: 'seed $seed');
    }
  });
}

/// One row, whose updates each wait until they are answered.
final class _HeldUpdates implements DatabaseDriver {
  _HeldUpdates(this.row);

  final Map<String, Object?> row;
  final List<(Map<String, Object?>, Completer<int>)> pending = [];

  void answer(int index) {
    final (values, answer) = pending.removeAt(index);
    row.addAll(values);
    answer.complete(1);
  }

  static final RegExp _column = RegExp(r'"(\w+)" = \?');

  @override
  Future<int> execute(String sql, [List<Object?> bindings = const []]) {
    final set = sql.substring(0, sql.indexOf(' WHERE '));
    final names = [for (final match in _column.allMatches(set)) match[1]!];
    final answer = Completer<int>();
    pending.add((
      Map.fromIterables(names, bindings.take(names.length)),
      answer,
    ));
    return answer.future;
  }

  @override
  SqlDialect get dialect => SqlDialect.sqlite;
  @override
  String get name => 'held';
  @override
  bool get isConnected => true;
  @override
  Future<void> connect() async {}
  @override
  Future<void> close() async {}
  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const [],
  ]) => throw UnimplementedError();
  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) =>
      throw UnimplementedError();
  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const [],
  ]) => throw UnimplementedError();
}
