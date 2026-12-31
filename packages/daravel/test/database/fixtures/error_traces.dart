import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:postgres/postgres.dart' as pg;

import '../support/fake_postgres.dart';

const _query = 'SELECT x FROM missing';
const _insert = r'INSERT INTO "notes" ("text") VALUES ($1) RETURNING "id"';
const _update = r'UPDATE "notes" SET "text" = $1 WHERE "notes"."id" = $2';

final class _Note extends Model {
  static final definition = ModelDefinition<_Note>(
    table: 'notes',
    factory: _Note.new,
    guarded: [],
    timestamps: false,
  );
  @override
  ModelDefinition<_Note> get modelDefinition => definition;
}

/// Prints [errorTraces]: also run as a native binary.
Future<void> main() async {
  stdout.writeln(jsonEncode(await errorTraces()));
  exit(0);
}

/// The traces of queries that fail, as the code that ran them gets them.
Future<Map<String, String>> errorTraces() async {
  final database = FakeTransactions(
    errors: {
      for (final sql in [_query, _insert, _update])
        sql: () => Reply.error('42P01', 'no such table'),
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
  final db = DatabaseManager(
    const DatabaseConfig(
      defaultConnection: 'pgsql',
      connections: {'pgsql': ConnectionConfig(driver: 'pgsql', database: 'x')},
    ),
    drivers: {'pgsql': (_, _) => driver},
  );
  try {
    await driver.connect();
    // Its connection is open from here on, as in an application.
    await db.executor();
    return {
      'the PostgreSQL driver': await _itsCaller(() => driver.select(_query)),
      'an executor that fails without a trace': await _itsCaller(
        () => QueryExceptionExecutor(_Failing(), 'other', null).select(_query),
      ),
      'a model that is created': await _itsCaller(
        () => _Note.definition.query(db: db).create({'text': 'a'}),
        refused: _insert,
      ),
      'a model that is updated': await _itsCaller(
        () => _Note.definition.hydrate({'id': 1, 'text': 'a'}, db: db).update({
          'text': 'b',
        }),
        refused: _update,
      ),
    };
  } finally {
    await driver.close();
    await server.stop();
  }
}

/// The trace of the error of [query]: with [refused], that of the server for
/// this statement, and no other.
Future<String> _itsCaller(
  Future<Object?> Function() query, {
  String? refused,
}) async {
  try {
    await _whoRunsTheQuery(query);
  } on Exception catch (error, stack) {
    if (refused != null) {
      if (error
          case QueryException(
            :final sql,
            previous: pg.ServerException(code: '42P01'),
          )
          when sql == refused) {
        return '$stack';
      }
      throw StateError('not the refused statement: $error');
    }
    return '$stack';
  }
  throw StateError('nothing failed');
}

Future<void> _whoRunsTheQuery(Future<Object?> Function() query) async {
  await query();
}

final class _Failing implements QueryExecutor {
  @override
  SqlDialect get dialect => SqlDialect.sqlite;

  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const [],
  ]) {
    final answer = Completer<List<Map<String, Object?>>>.sync();
    Timer.run(
      () => answer.completeError(
        const FormatException('no trace'),
        StackTrace.empty,
      ),
    );
    return answer.future;
  }

  @override
  Future<int> execute(String sql, [List<Object?> bindings = const []]) =>
      throw UnimplementedError();

  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const [],
  ]) => throw UnimplementedError();
}
