import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// What a driver's failure looks like to the code that ran the query: the
/// stack trace a [QueryException] is thrown with.
void main() {
  group('the stack trace of a QueryException', () {
    QueryExceptionExecutor guarding(_Failing inner) =>
        QueryExceptionExecutor(inner, 'main', null);

    Future<StackTrace> thrownBy(Future<Object?> Function() run) async {
      try {
        await run();
      } on QueryException catch (_, stack) {
        return stack;
      }
      fail('no QueryException');
    }

    // The name of this function must be in the trace: it ran the query
    // and awaits it. (A function that hands the future on without
    // awaiting it is in no asynchronous trace.)
    Future<StackTrace> ranByTheRepository(
      QueryExceptionExecutor executor,
    ) async {
      return await thrownBy(() => executor.select('select 1'));
    }

    test('a driver that fails without one: the trace of the code that ran '
        'the query', () async {
      // As a driver that completes a query from a socket callback does:
      // Completer.completeError without a stack trace.
      final executor = guarding(_Failing(withStack: false));
      final stack = await ranByTheRepository(executor);
      expect(stack, isNot(same(StackTrace.empty)));
      expect('$stack', contains('ranByTheRepository'));
      expect('$stack', contains('query_exception_stack_test.dart'));
    });

    test('execute, insertGetId and unprepared carry one too', () async {
      final executor = guarding(_Failing(withStack: false));
      for (final run in <Future<Object?> Function()>[
        () => executor.execute('update t set a = 1'),
        () => executor.insertGetId('insert into t (a) values (1)'),
        () => executor.unprepared('vacuum'),
      ]) {
        final stack = await thrownBy(run);
        expect('$stack', contains('query_exception_stack_test.dart'));
      }
    });

    test('a driver that fails with one: the driver\'s trace is kept', () async {
      final inner = _Failing(withStack: true);
      final stack = await thrownBy(() => guarding(inner).select('select 1'));
      expect(stack, same(inner.thrownWith));
    });

    test(
      'the exception still names the connection, the SQL and the cause',
      () async {
        final executor = guarding(_Failing(withStack: false));
        try {
          await executor.select('select ?', [7]);
          fail('no QueryException');
        } on QueryException catch (error) {
          expect(error.connectionName, 'main');
          expect(error.sql, 'select ?');
          expect(error.bindings, [7]);
          expect(error.previous, isA<_DriverError>());
        }
      },
    );
  });
}

final class _DriverError implements Exception {}

/// An executor whose every statement fails, with or without a stack trace.
final class _Failing implements QueryExecutor, UnpreparedExecutor {
  _Failing({required this.withStack});

  final bool withStack;

  /// The trace the last failure was completed with, when it had one.
  StackTrace? thrownWith;

  Future<T> _fail<T>() {
    final completer = Completer<T>();
    scheduleMicrotask(() {
      if (withStack) {
        final stack = thrownWith = StackTrace.current;
        completer.completeError(_DriverError(), stack);
      } else {
        completer.completeError(_DriverError());
      }
    });
    return completer.future;
  }

  @override
  SqlDialect get dialect => SqlDialect.sqlite;

  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _fail();

  @override
  Future<int> execute(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _fail();

  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _fail();

  @override
  Future<void> unprepared(String sql) => _fail();
}
