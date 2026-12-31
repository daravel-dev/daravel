import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/orm/pivot_changes.dart';
import 'package:test/test.dart';

import '../support/growth.dart';
import '../support/in_time.dart';

final class Reader extends Model {
  static final ModelDefinition<Reader> definition = ModelDefinition<Reader>(
    table: 'readers',
    factory: Reader.new,
    timestamps: false,
    relations: {
      'labels': () => BelongsToMany<Label>(
        () => Label.definition,
        pivotTable: 'label_reader',
        foreignPivotKey: 'reader_id',
        relatedPivotKey: 'label_id',
      ),
    },
  );
  @override
  ModelDefinition<Reader> get modelDefinition => definition;
}

final class Label extends Model {
  static final ModelDefinition<Label> definition = ModelDefinition<Label>(
    table: 'labels',
    factory: Label.new,
    timestamps: false,
  );
  @override
  ModelDefinition<Label> get modelDefinition => definition;
}

/// A key that counts the comparisons and hashes made with it.
final class _Key {
  _Key(this.value);

  final int value;

  static int operations = 0;

  @override
  bool operator ==(Object other) {
    operations++;
    return other is _Key && other.value == value;
  }

  @override
  int get hashCode {
    operations++;
    return value.hashCode;
  }

  @override
  String toString() => 'Key($value)';
}

List<_Key> _keys(Iterable<int> values) => [for (final v in values) _Key(v)];

List<int> _values(List<Object?> keys) => [
  for (final k in keys) (k! as _Key).value,
];

void main() {
  group('the changes', () {
    test('sync: requested ids once, in the order first given', () {
      final changes = pivotSyncChanges(
        [3, 1, 3, 2, 1],
        [5, 2, 4],
        detaching: true,
      );
      expect(changes.attach, [3, 1]);
      expect(changes.detach, [5, 4]);
    });

    test('sync without detaching detaches nothing', () {
      final changes = pivotSyncChanges([1, 2], [2, 3], detaching: false);
      expect(changes.attach, [1]);
      expect(changes.detach, isEmpty);
    });

    test(
      'the text of a whole number is that number, as in an array of PHP',
      () {
        final synced = pivotSyncChanges(
          ['1', 2, '3', 3, '01', 'x', ' 4', '-5'],
          [1, '2', 4, -5, 'x', 6],
          detaching: true,
        );
        expect(synced.attach, ['3', '01', ' 4']);
        expect(synced.detach, [4, 6]);
        expect(synced.kept, ['1', 2, 'x', '-5']);
        final toggled = pivotToggleChanges(['1', '3', 3, '01'], [1, 4]);
        expect(toggled.attach, ['3', '01']);
        expect(toggled.detach, [1]);
      },
    );

    test('so is that of one which only a BigInt holds', () {
      const big = '9223372036854775808'; // A BIGINT UNSIGNED of MySQL.
      final synced = pivotSyncChanges(
        [big, '7', BigInt.from(8)],
        [BigInt.parse(big), BigInt.from(7), 8],
        detaching: true,
      );
      expect(synced.attach, isEmpty);
      expect(synced.detach, isEmpty);
      expect(synced.kept, [big, '7', BigInt.from(8)]);
      expect(pivotToggleChanges([big], [BigInt.parse(big)]).attach, isEmpty);
    });

    test('a whole number is one that fits, as PHP has it', () {
      for (final (text, number) in [
        ('0', 0),
        ('7', 7),
        ('-7', -7),
        ('9223372036854775807', 0x7fffffffffffffff),
        ('-9223372036854775808', -0x7fffffffffffffff - 1),
        for (final text in [
          '', '-', '-0', '+7', '07', '7 ', ' 7', '7.0', '7e0', '0x7', //
          '٧', '9223372036854775808', '-9223372036854775809',
          '7' * 21,
        ])
          (text, null),
      ]) {
        expect(wholeNumber(text), number, reason: '"$text"');
      }
    });

    test('1 and 1.0 are one, as null and null', () {
      const wanted = [1.0, null, 2, 2.0, '3'];
      const current = [1, null, '3', 4];
      final synced = pivotSyncChanges(wanted, current, detaching: true);
      expect(synced.attach, [2]);
      expect(synced.detach, [4]);
      final toggled = pivotToggleChanges(wanted, current);
      expect(toggled.attach, [2]);
      expect(toggled.detach, [1, null, '3']);
    });

    test('toggle: detached in the pivot order, attached as requested', () {
      final changes = pivotToggleChanges([2, 9, 1, 9, 2], [1, 5, 2]);
      expect(changes.detach, [1, 2]);
      expect(changes.attach, [9]);
    });

    for (final kind in ['sync', 'toggle']) {
      test('$kind: membership grows with n + m, not n * m', () {
        const n = 3000;
        // Half of the requested keys are attached; equal keys are distinct
        // objects, as keys read from the database are.
        final wanted = _keys(Iterable.generate(n, (i) => i + n ~/ 2));
        final current = _keys(Iterable.generate(n, (i) => i));
        _Key.operations = 0;
        final changes = kind == 'sync'
            ? pivotSyncChanges(wanted, current, detaching: true)
            : pivotToggleChanges(wanted, current);
        expect(_Key.operations, lessThan(10 * (n + n)));
        if (kind == 'sync') {
          expect(_values(changes.attach), [
            for (var i = n; i < n + n ~/ 2; i++) i,
          ]);
          expect(_values(changes.detach), [for (var i = 0; i < n ~/ 2; i++) i]);
        } else {
          expect(_values(changes.attach), [
            for (var i = n; i < n + n ~/ 2; i++) i,
          ]);
          expect(_values(changes.detach), [for (var i = n ~/ 2; i < n; i++) i]);
        }
      });
    }
  });

  group('on the database', () {
    late Directory base;
    late Application app;

    BelongsToMany<Label> labels() =>
        Reader.definition.relation('labels')! as BelongsToMany<Label>;

    Future<List<Object?>> attached() async {
      final rows = await DB
          .table('label_reader')
          .where('reader_id', 1)
          .orderBy('label_id')
          .get();
      return [for (final r in rows) r['label_id']];
    }

    setUp(() async {
      base = Directory.systemTemp.createTempSync('daravel_pivot_sync');
      app = Application.configure(basePath: base.path)
          .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
          .withLogLevel(LogLevel.critical)
          .create();
      await app.boot();
      await app.run(() async {
        await DB.statement('CREATE TABLE readers (id INTEGER PRIMARY KEY)');
        await DB.statement('CREATE TABLE labels (id INTEGER PRIMARY KEY)');
        // A negative label breaks the CHECK: an attach that fails.
        await DB.statement(
          'CREATE TABLE label_reader (reader_id INTEGER, '
          'label_id INTEGER CHECK (label_id > 0))',
        );
        await DB.table('readers').insert({'id': 1});
      });
    });

    tearDown(() async {
      await app.shutdown();
      base.deleteSync(recursive: true);
    });

    test('one long key again and again: linear in the keys', () async {
      await expectLinear(8192, (n) {
        final wanted = List<Object?>.filled(n, 'x' * n);
        return () => pivotSyncChanges(wanted, const [], detaching: true);
      });
    });

    test('the changes of a sync and a toggle: linear in the keys', () async {
      for (final changes in <PivotChanges Function(List<int>, List<int>)>[
        (wanted, current) => pivotSyncChanges(wanted, current, detaching: true),
        pivotToggleChanges,
      ]) {
        await expectLinear(20000, (n) {
          final current = [for (var i = 0; i < n; i++) i];
          final wanted = [for (var i = n ~/ 2; i < n + n ~/ 2; i++) i];
          return () => changes(wanted, current);
        });
      }
    });

    test(
      'a 20,000 by 20,000 sync, in batches the database takes',
      () => app.run(
        () => expectInTime(() async {
          await DB.table('label_reader').delete();
          final reader = (await Reader.definition.query().find(1))!;
          final db = App.make<DatabaseManager>();
          await labels().attach(reader, db, [
            for (var i = 1; i <= 20000; i++) i,
          ], const {});
          expect(await attached(), hasLength(20000));
          final watch = Stopwatch()..start();
          final result = await labels().sync(reader, db, [
            for (var i = 10001; i <= 30000; i++) i,
          ]);
          watch.stop();
          expect(result['attached'], [for (var i = 20001; i <= 30000; i++) i]);
          expect(result['detached'], [for (var i = 1; i <= 10000; i++) i]);
          expect(result['updated'], isEmpty);
          final now = await attached();
          expect(now, hasLength(20000));
          expect(now.first, 10001);
          expect(now.last, 30000);
          return late(watch.elapsed, const Duration(seconds: 1), 'the sync');
        }),
      ),
    );

    test(
      'a detach of 40,000 keys, in batches the database takes',
      () => app.run(() async {
        final reader = (await Reader.definition.query().find(1))!;
        final db = App.make<DatabaseManager>();
        await labels().attach(reader, db, [
          for (var i = 1; i <= 20000; i++) i,
        ], const {});
        final deleted = await labels().detach(reader, db, [
          for (var i = 1; i <= 40000; i++) i,
        ]);
        expect(deleted, 20000);
        expect(await attached(), isEmpty);
      }),
    );

    test(
      'the ids of a form or of JSON are those of the table: the rows that '
      'stay keep their other columns, and none is doubled',
      () => app.run(() async {
        final reader = (await Reader.definition.query().find(1))!;
        final db = App.make<DatabaseManager>();
        await DB.statement('ALTER TABLE label_reader ADD COLUMN note TEXT');
        Future<List<(Object?, Object?)>> rows() async => [
          for (final row
              in await DB.table('label_reader').orderBy('label_id').get())
            (row['label_id'], row['note']),
        ];

        await labels().attach(reader, db, [1, 2, 3], const {'note': 'kept'});
        expect(await labels().sync(reader, db, ['1', '2', '4']), {
          'attached': [4],
          'detached': [3],
          'updated': isEmpty,
        });
        expect(await rows(), [(1, 'kept'), (2, 'kept'), (4, null)]);
        // The keys of a map in JSON are texts.
        expect(
          await labels().sync(reader, db, {
            '1': {'note': 'new'},
            '2': null,
            '4': <String, Object?>{},
          }),
          {
            'attached': isEmpty,
            'detached': isEmpty,
            'updated': [1],
          },
        );
        expect(await rows(), [(1, 'new'), (2, 'kept'), (4, null)]);
        expect(await labels().toggle(reader, db, ['2', '5']), {
          'attached': [5],
          'detached': [2],
        });
        expect(await rows(), [(1, 'new'), (4, null), (5, null)]);
      }),
    );

    test(
      'a failing attach in sync leaves the pivot as it was',
      () => app.run(() async {
        final reader = (await Reader.definition.query().find(1))!;
        final db = App.make<DatabaseManager>();
        await labels().attach(reader, db, [1, 2], const {});
        await expectLater(
          labels().sync(reader, db, [2, 3, -1]),
          throwsA(isA<QueryException>()),
        );
        expect(await attached(), [1, 2]);
      }),
    );

    test(
      'a failing attach in toggle leaves the pivot as it was',
      () => app.run(() async {
        final reader = (await Reader.definition.query().find(1))!;
        final db = App.make<DatabaseManager>();
        await labels().attach(reader, db, [1, 2], const {});
        await expectLater(
          labels().toggle(reader, db, [1, -1]),
          throwsA(isA<QueryException>()),
        );
        expect(await attached(), [1, 2]);
      }),
    );

    test(
      'inside a transaction: a failed sync is undone, the transaction goes on',
      () => app.run(() async {
        final reader = (await Reader.definition.query().find(1))!;
        final db = App.make<DatabaseManager>();
        await labels().attach(reader, db, [1, 2], const {});
        await DB.transaction(() async {
          await expectLater(
            labels().sync(reader, db, [-1]),
            throwsA(isA<QueryException>()),
          );
          await labels().attach(reader, db, [3], const {});
        });
        expect(await attached(), [1, 2, 3]);
      }),
    );

    test(
      'inside a transaction: a sync rolls back with it',
      () => app.run(() async {
        final reader = (await Reader.definition.query().find(1))!;
        final db = App.make<DatabaseManager>();
        await labels().attach(reader, db, [1, 2], const {});
        await expectLater(
          DB.transaction(() async {
            await labels().sync(reader, db, [3]);
            expect(await attached(), [3]);
            throw StateError('undo');
          }),
          throwsStateError,
        );
        expect(await attached(), [1, 2]);
      }),
    );

    test(
      'sync with nothing to change writes nothing',
      () => app.run(() async {
        final reader = (await Reader.definition.query().find(1))!;
        final db = App.make<DatabaseManager>();
        await labels().attach(reader, db, [1, 2], const {});
        final sql = <String>[];
        final transactions = <TransactionEvent>[];
        DB.listen((event) => sql.add(event.sql));
        db.listenTransactions(transactions.add);
        final result = await labels().sync(reader, db, [2, 1, 2]);
        expect(result, {
          'attached': isEmpty,
          'detached': isEmpty,
          'updated': isEmpty,
        });
        expect(sql, hasLength(1));
        expect(sql.single.toUpperCase(), startsWith('SELECT'));
        expect(transactions, isEmpty);
      }),
    );

    test(
      'a row the pivot holds twice, and one that is gone, end a sync',
      () => app.run(() async {
        final reader = (await Reader.definition.query().find(1))!;
        final db = App.make<DatabaseManager>();
        await labels().attach(reader, db, [1, 1, 2], const {});
        // A trigger that keeps a row: no delete ever reaches it.
        await DB.statement(
          'CREATE TRIGGER kept BEFORE DELETE ON label_reader '
          'WHEN OLD.label_id = 2 BEGIN SELECT RAISE(IGNORE); END',
        );
        await labels().sync(reader, db, [3]);
        expect(await attached(), [2, 3]);
      }),
    );

    test(
      'rows that are others at each look end a sync with an error',
      () => app.run(() async {
        final reader = (await Reader.definition.query().find(1))!;
        final db = App.make<DatabaseManager>();
        await labels().attach(reader, db, [1], const {});
        await DB.statement(
          'CREATE TRIGGER moved BEFORE DELETE ON label_reader BEGIN '
          'UPDATE label_reader SET label_id = 3 - OLD.label_id '
          'WHERE label_id = OLD.label_id; SELECT RAISE(IGNORE); END',
        );
        var deletes = 0;
        db.listen((event) {
          if (event.sql.startsWith('DELETE') && ++deletes > 30) {
            throw UnsupportedError('a sync without end');
          }
        });
        await expectLater(labels().sync(reader, db, [3]), throwsStateError);
        expect(await attached(), [1]);
      }),
    );

    test(
      'inside a transaction: sync and toggle take a savepoint of it',
      () => app.run(() async {
        final reader = (await Reader.definition.query().find(1))!;
        final db = App.make<DatabaseManager>();
        final begun = <int>[];
        db.listenTransactions((event) {
          if (event is DbTransactionBeginning) {
            begun.add(event.depth);
          }
        });
        await DB.transaction(() async {
          await labels().sync(reader, db, [1, 2]);
          await labels().toggle(reader, db, [2, 3]);
        });
        expect(begun, [1, 2, 2]);
        expect(await attached(), [1, 3]);
      }),
    );
  });
}
