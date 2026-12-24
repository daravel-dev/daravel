import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';

import '../support/fake_postgres.dart';

const _query = 'SELECT x FROM missing';

/// Prints [errorTraces]: also run as a native binary.
Future<void> main() async {
  stdout.writeln(jsonEncode(await errorTraces()));
  exit(0);
}

/// The traces of queries that fail, as the code that ran them gets them.
Future<Map<String, String>> errorTraces() async {
  final database = FakeTransactions(
    errors: {_query: () => Reply.error('42P01', 'no such table')},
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
  try {
    await driver.connect();
    return {
      'the PostgreSQL driver': await _itsCaller(driver),
      'an executor that fails without a trace': await _itsCaller(
        QueryExceptionExecutor(_Failing(), 'other', null),
      ),
    };
  } finally {
    await driver.close();
    await server.stop();
  }
}

Future<String> _itsCaller(QueryExecutor executor) async {
  try {
    await _whoRunsTheQuery(executor);
  } on Exception catch (_, stack) {
    return '$stack';
  }
  throw StateError('nothing failed');
}

Future<void> _whoRunsTheQuery(QueryExecutor executor) async {
  await executor.select(_query);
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
