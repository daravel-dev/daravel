import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/query_executor.dart';
import 'package:daravel/src/foundation/wait_marks.dart';
import 'package:test/test.dart';

/// A driver that answers when told to, and takes what comes behind a query
/// if [takes].
final class _Driver implements QueryExecutor, EndsQueries {
  _Driver({required this.takes});

  final bool takes;

  @override
  SqlDialect get dialect => SqlDialect.sqlite;
  final List<Completer<int>> asked = [];

  /// What was set when a query was asked, and is set now.
  final List<QueryEnding<Object?>?> seen = [];
  QueryEnding<Object?>? now;
  Object? refusal;

  /// Of each query that was answered, whether what is behind it was taken.
  final List<bool> took = [];

  /// What a query fails with, in the future that the call returns.
  Object? failure;

  @override
  set ending(QueryEnding<Object?>? ending) => now = ending;

  @override
  Future<int> execute(String sql, [List<Object?> bindings = const []]) {
    seen.add(now);
    if (refusal case final refusal?) {
      throw refusal;
    }
    final answer = Completer<int>.sync();
    asked.add(answer);
    final ending = now;
    took.add(takes && ending is QueryEnding<int>);
    if (!takes || ending is! QueryEnding<int>) {
      return failure == null ? answer.future : Future.error(failure!);
    }
    ending.isTaken = true;
    if (failure case final failure?) {
      return Future.sync(() => ending.error(failure, StackTrace.empty));
    }
    return answer.future.then(ending.value, onError: ending.error);
  }

  @override
  Object? noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('${invocation.memberName}');
}

void main() {
  for (final takes in [true, false]) {
    group('a driver that ${takes ? 'takes' : 'leaves'} what comes behind a '
        'query,', () {
      late _Driver driver;
      late QueryExceptionExecutor guard;
      late List<String> done;

      setUp(() {
        driver = _Driver(takes: takes);
        done = [];
        guard = QueryExceptionExecutor.of(
          null,
          driver,
          'main',
          driver,
          onDone: (String sql, SqlDialect dialect) => done.add(sql),
        );
      });

      tearDown(() => expect(driver.took, everyElement(takes)));

      test('has it done once, before the caller is told', () async {
        var told = false;
        final answer = guard.execute('update t set a = ?', [1]);
        unawaited(answer.then((_) => told = true));
        expect(done, isEmpty);
        driver.asked.single.complete(3);
        expect(done, ['update t set a = ?']);
        expect(await answer, 3);
        expect(told, isTrue);
        expect(done, hasLength(1));
      });

      test('has an error told as that of the query, once', () async {
        final told = expectLater(
          guard.execute('update t set a = ?', [1]),
          throwsA(
            isA<QueryException>()
                .having((it) => it.sql, 'sql', 'update t set a = ?')
                .having((it) => it.previous, 'previous', isFormatException),
          ),
        );
        driver.asked.single.completeError(
          const FormatException('no'),
          StackTrace.current,
        );
        await told;
        expect(done, isEmpty);
      });

      test('is shown it for the time of the call alone', () async {
        final first = guard.execute('update t set a = 1');
        expect(driver.now, isNull);
        final second = guard.execute('update t set a = 2');
        expect(driver.now, isNull);
        expect(driver.seen, hasLength(2));
        expect(driver.seen, everyElement(isNotNull));
        expect(driver.seen.first, isNot(same(driver.seen.last)));
        // Each has its own, in whatever order they are answered.
        driver.asked.last.complete(2);
        expect(done, ['update t set a = 2']);
        driver.asked.first.complete(1);
        expect(await Future.wait([first, second]), [1, 2]);
      });

      test('may refuse at once', () async {
        driver.refusal = const FormatException('no');
        await expectLater(
          guard.execute('update t set a = 1'),
          throwsA(isA<QueryException>()),
        );
        expect(driver.now, isNull);
        expect(done, isEmpty);
      });

      test('may fail before its call returns', () async {
        driver.failure = const FormatException('no');
        await Container().runScoped<void>('request', (_) async {
          final scope = Scope.current!;
          await expectLater(
            guard.execute('update t set a = 1'),
            throwsA(
              isA<QueryException>().having(
                (it) => it.previous,
                'previous',
                isFormatException,
              ),
            ),
          );
          expect(WaitMark.telling(scope), isNull);
        });
        expect(done, isEmpty);
      });
    });
  }
}
