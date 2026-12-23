import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// A value no driver can send.
final class _Unsendable {}

/// Statements that the body of a transaction starts and does not wait for:
/// success has all of them, and when one fails nothing is kept. The same in a
/// nested transaction, for its own statements.
void leftStatementTests(DatabaseOpener open) {
  late DatabaseManager db;

  setUp(() async {
    db = open();
    addTearDown(db.closeAll);
    final schema = await freshSchema(db, ['left_rows']);
    addTearDown(() => schema.dropIfExists('left_rows'));
    await schema.create('left_rows', (t) => t.integer('id').primary());
  });

  Future<int> insert(Object id) => db.table('left_rows').insert({'id': id});
  Future<List<Object?>> ids() async =>
      await db.table('left_rows').orderBy('id').pluck('id') as List<Object?>;

  /// Starts them, and tells what each ended with.
  List<Future<void>> leave(List<Object> ids, List<Object> failed) => [
    for (final id in ids)
      insert(id).then<void>((_) {}, onError: (Object e) => failed.add(e)),
  ];

  final cases = {
    'one that fails between others': [1, 1, 2],
    'a value that cannot be sent between others': [1, _Unsendable(), 2],
    'a value that cannot be sent first': [_Unsendable(), 1],
    'the last one': [1, 2, 2],
  };
  for (final MapEntry(key: name, value: values) in cases.entries) {
    for (final nested in [false, true]) {
      test('$name, ${nested ? 'nested' : 'flat'}: nothing is kept', () async {
        final failed = <Object>[];
        final left = <Future<void>>[];
        Future<void> body() async => left.addAll(leave(values, failed));
        await expectLater(
          db.transaction(() => nested ? db.transaction(body) : body()),
          throwsA(isNot(isA<StateError>())),
        );
        await Future.wait(left);
        expect(failed, isNotEmpty);
        expect(await ids(), isEmpty);
      });
    }
  }

  for (final nested in [false, true]) {
    test('all go well, ${nested ? 'nested' : 'flat'}: all are kept', () async {
      final failed = <Object>[];
      Future<void> body() async => leave([1, 7, 2], failed);
      await db.transaction(() => nested ? db.transaction(body) : body());
      expect(failed, isEmpty);
      expect(await ids(), [1, 2, 7]);
    });
  }

  test('the error is the one of the query, with its SQL', () async {
    for (final nested in [false, true]) {
      Future<void> body() async => leave([1, 1], []);
      await expectLater(
        db.transaction(() => nested ? db.transaction(body) : body()),
        throwsA(
          isA<UniqueConstraintViolationException>()
              .having((e) => e.sql, 'sql', contains('left_rows'))
              .having((e) => e.bindings, 'bindings', [1]),
        ),
      );
    }
  });

  test(
    'a body that waits for the failing one and catches it goes on',
    () async {
      for (final (row, value) in [(1, _Unsendable()), (2, 1)]) {
        await db.transaction(() async {
          await insert(row);
          await db.transaction(() async {
            try {
              // On PostgreSQL a refused statement ends its savepoint.
              await db.transaction(() => insert(value));
            } on Object {
              // And returns at once.
            }
          });
        });
      }
      await db.transaction(() async {
        try {
          await insert(_Unsendable());
        } on Object {
          // Never sent: the transaction is as it was.
        }
      });
      expect(await ids(), [1, 2]);
    },
  );

  test(
    'the level above catches the error of a nested one and goes on',
    () async {
      await db.transaction(() async {
        await insert(1);
        await expectLater(
          db.transaction(() async => leave([2, _Unsendable(), 3], [])),
          throwsA(anything),
        );
        await insert(4);
      });
      expect(await ids(), [1, 4]);
    },
  );

  test('a query of the level above that fails beside a nested one is no '
      'failure of that', () async {
    await db.transaction(() async {
      final beside = expectLater(insert(_Unsendable()), throwsA(anything));
      await Future.wait([
        db.transaction(() async {
          await insert(1);
          await insert(2);
        }),
        beside,
      ]);
    });
    expect(await ids(), [1, 2]);
  });

  test('three levels: each has its own', () async {
    await db.transaction(() async {
      await insert(1);
      await db.transaction(() async {
        await insert(2);
        await expectLater(
          db.transaction(() async => leave([3, 3], [])),
          throwsA(isA<UniqueConstraintViolationException>()),
        );
        await insert(4);
      });
    });
    expect(await ids(), [1, 2, 4]);
  });

  test('what a body left behind asks for later is refused', () async {
    final late = Completer<Object>();
    await db.transaction(() async {
      unawaited(
        insert(1).then<void>((_) async {
          await Future<void>.delayed(Duration.zero);
          try {
            await insert(2);
            late.complete('it ran');
          } on Object catch (error) {
            late.complete(error);
          }
        }),
      );
    });
    expect(await late.future, isA<StateError>());
    expect(await ids(), [1]);
  });

  test('and so it is while the transaction still waits for others', () async {
    final late = Completer<Object>();
    final other = Completer<void>();
    await db.transaction(() async {
      await insert(1);
      unawaited(db.holdOpen(() => other.future));
      unawaited(
        Future<void>.delayed(Duration.zero, () => insert(2)).then<void>(
          (_) => late.complete('it ran'),
          onError: (Object error) => late.complete(error),
        ),
      );
      unawaited(late.future.whenComplete(other.complete));
    });
    expect(await late.future, isA<StateError>());
    expect(await ids(), [1]);
  });
}

void main() => forEachDatabase(leftStatementTests);
