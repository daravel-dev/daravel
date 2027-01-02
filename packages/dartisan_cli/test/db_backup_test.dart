import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

int _prune(String path, DateTime start) {
  sleep(start.difference(DateTime.now()));
  return pruneBackups(path, 1, database: '$path/../database.sqlite').length;
}

void main() {
  late Directory root;
  late String path;

  DatabaseManager open(String file) => DatabaseManager(
    DatabaseConfig(
      defaultConnection: 'sqlite',
      connections: {
        'sqlite': ConnectionConfig(driver: 'sqlite', database: file),
      },
    ),
  );

  setUp(() async {
    root = Directory.systemTemp.createTempSync('daravel_backup_');
    path = p.join(root.path, 'database.sqlite');
    final db = open(path);
    await db.statement(
      'CREATE TABLE "orders" ("id" INTEGER PRIMARY KEY, "note" TEXT)',
    );
    for (var i = 0; i < 200; i++) {
      await db.table('orders').insert({'note': 'order $i'});
    }
    await db.closeAll();
  });
  tearDown(() => root.deleteSync(recursive: true));

  test('VACUUM INTO makes a checked copy and never overwrites', () async {
    final db = open(path);
    addTearDown(db.closeAll);
    final target = p.join(root.path, 'backups', 'one.sqlite');
    final size = await backupSqlite(db, target);
    expect(size, File(target).lengthSync());
    final copy = open(target);
    addTearDown(copy.closeAll);
    expect(await copy.table('orders').count(), 200);
    await expectLater(backupSqlite(db, target), throwsStateError);
  });

  test(
    'a backup taken while another connection writes is consistent',
    () async {
      final reader = open(path);
      final writer = open(path);
      addTearDown(reader.closeAll);
      addTearDown(writer.closeAll);
      var writing = true;
      var written = 0;
      final load = () async {
        while (writing) {
          await writer.transaction(() async {
            await writer.table('orders').insert({'note': 'a'});
            await writer.table('orders').insert({'note': 'b'});
          });
          written += 2;
          await Future<void>.delayed(Duration.zero);
        }
      }();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final target = p.join(root.path, 'hot.sqlite');
      await backupSqlite(reader, target);
      writing = false;
      await load;
      expect(written, greaterThan(0), reason: 'writes overlapped the backup');
      final copy = open(target);
      addTearDown(copy.closeAll);
      final rows = await copy.table('orders').count();
      // A snapshot: the seed plus whole transactions (pairs), never half.
      expect(rows, greaterThanOrEqualTo(200));
      expect(rows.isEven, isTrue);
    },
  );

  test('a backup that fails leaves nothing that --keep takes for one', () async {
    var db = open(path);
    await db.transaction(() async {
      for (var i = 0; i < 400; i++) {
        await db.table('orders').insert({'note': '$i' * 1000});
      }
    });
    await db.closeAll();
    // A damaged page near the end: the copy is under way when SQLite meets it,
    // as with a disk that gets full.
    final file = File(path).openSync(mode: FileMode.append);
    file
      ..setPositionSync(file.lengthSync() - 40 * 4096)
      ..writeFromSync(List.filled(30 * 4096, 0xff))
      ..closeSync();
    db = open(path);
    addTearDown(db.closeAll);
    final backups = Directory(p.join(root.path, 'backups'));
    await expectLater(
      backupSqlite(db, p.join(backups.path, 'one.sqlite')),
      throwsA(isA<QueryException>()),
    );
    expect(backups.listSync(), isEmpty);
  });

  test('a name that is taken while the copy is made stays as it is', () async {
    final db = open(path);
    addTearDown(db.closeAll);
    final target = File(p.join(root.path, 'backups', 'one.sqlite'));
    db.listen((_) => target.writeAsStringSync('of another'));
    await expectLater(backupSqlite(db, target.path), throwsStateError);
    expect(target.readAsStringSync(), 'of another');
    expect(target.parent.listSync(), hasLength(1));
  });

  test('pruneBackups keeps the newest N', () {
    final dir = Directory(p.join(root.path, 'backups'))..createSync();
    for (final day in ['01', '02', '03', '04']) {
      File(p.join(dir.path, 'app-2026-10-$day-020000.sqlite'))
          .writeAsStringSync('x');
    }
    File(p.join(dir.path, 'notes.txt')).writeAsStringSync('x');
    final removed = pruneBackups(dir.path, 2).map(p.basename);
    expect(removed, [
      'app-2026-10-02-020000.sqlite',
      'app-2026-10-01-020000.sqlite',
    ]);
    expect(dir.listSync().map((f) => p.basename(f.path)).toSet(), {
      'app-2026-10-04-020000.sqlite',
      'app-2026-10-03-020000.sqlite',
      'notes.txt',
    });
  });

  group('db:backup --keep', () {
    Future<int> backup(List<String> args) => DartisanRunner(
      () => Application.configure(basePath: root.path).withEnv({
        'APP_ENV': 'local',
        'DB_CONNECTION': 'sqlite',
        'DB_DATABASE': 'database.sqlite',
      }).create(),
    ).execute(['db:backup', ...args]);

    test('counts the backups of this database alone', () async {
      final dir = Directory(p.join(root.path, 'storage', 'backups'))
        ..createSync(recursive: true);
      // Of other databases, before and after this one by name.
      const others = {
        'audit-2026-10-01-020000.sqlite',
        'database-old-2026-10-01-020000.sqlite',
        'shop-2026-10-01-020000.sqlite',
        'shop-2026-10-02-020000.sqlite',
        'shop.sqlite',
      };
      const old = 'database-2026-10-01-020000.sqlite';
      for (final name in [...others, old]) {
        File(p.join(dir.path, name)).writeAsStringSync('x');
      }
      expect(await backup(['--keep=1']), 0);
      final left = {for (final file in dir.listSync()) p.basename(file.path)};
      expect(left, containsAll(others));
      expect(left, isNot(contains(old)));
      expect(left.difference(others), hasLength(1), reason: 'the new backup');
    });

    test('goes by the name of --output, whose digits are its time', () async {
      final dir = Directory(p.join(root.path, 'mnt'))..createSync();
      for (final name in ['app1-2026-10-01', 'app1-2026-10-02', 'app2-x']) {
        File(p.join(dir.path, '$name.sqlite')).writeAsStringSync('x');
      }
      final target = p.join(dir.path, 'app1-2026-10-03.sqlite');
      expect(await backup(['--output=$target', '--keep=2']), 0);
      expect(
        {for (final file in dir.listSync()) p.basename(file.path)},
        {'app1-2026-10-02.sqlite', 'app1-2026-10-03.sqlite', 'app2-x.sqlite'},
      );
    });

    test('tells shop1 from shop2', () {
      final dir = Directory(p.join(root.path, 'two'))..createSync();
      String file(String name) =>
          (File(p.join(dir.path, name))..writeAsStringSync('x')).path;
      file('shop2-2026-10-01-020000.sqlite');
      final old = file('shop1-2026-10-01-020000.sqlite');
      final made = file('shop1-2026-10-02-020000.sqlite');
      expect(
        pruneBackups(dir.path, 1, made: made, database: 'data/shop1.sqlite'),
        [old],
      );
    });

    test('a database whose name is a number keeps N too', () {
      final dir = Directory(p.join(root.path, 'number'))..createSync();
      final [old, made] = [
        for (final name in ['2-2026-11-30-010000', '2-2026-12-22-020000'])
          (File(p.join(dir.path, '$name.sqlite'))..writeAsStringSync('x')).path,
      ];
      expect(pruneBackups(dir.path, 1, made: made, database: '2.sqlite'), [
        old,
      ]);
    });

    /// What a prune with `--keep=1` removes of [names], the last just made.
    List<String> removed(List<String> names, {String database = 'db.sqlite'}) {
      final dir = Directory.systemTemp.createTempSync('daravel_prune_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final files = [
        for (final name in names)
          (File(p.join(dir.path, '$name.sqlite'))..writeAsStringSync('x')).path,
      ];
      return [
        for (final path in pruneBackups(
          dir.path,
          1,
          made: files.last,
          database: database,
        ))
          p.basenameWithoutExtension(path),
      ];
    }

    test('of two at once the newer backup is left', () {
      final [first, second] = ['db-2027-01-02-020000', 'db-2027-01-02-020001'];
      // Both are made, and then each deletes.
      expect(removed([second, first]), isEmpty, reason: 'one more for once');
      expect(removed([first, second]), [first]);
    });

    test(
      'of two at once, neither stumbles over what the other deleted',
      () async {
        final dir = Directory(p.join(root.path, 'race'))..createSync();
        final path = dir.path;
        for (var i = 0; i < 600; i++) {
          final day = '$i'.padLeft(6, '0');
          File(p.join(path, 'db-2026-01-01-$day.sqlite'))
              .writeAsStringSync('x');
        }
        final start = DateTime.now().add(const Duration(milliseconds: 500));
        final counts = await Future.wait([
          for (var i = 0; i < 3; i++) Isolate.run(() => _prune(path, start)),
        ]);
        expect(counts, everyElement(lessThan(600)));
        // macOS tells two at once that each of them deleted the same file.
        expect(
          counts.reduce((a, b) => a + b),
          Platform.isMacOS ? greaterThanOrEqualTo(599) : 599,
        );
        expect(dir.listSync(), hasLength(1));
      },
    );

    test('takes the digits of a date and of a time for others', () {
      for (final (old, made) in [
        ('app1-2027-01-01', 'app1-2027-01-02'),
        ('app1-2027-01-01-020000', 'app1-2027-01-02-020000'),
        ('20270101T0200', '20270102T0200'),
        ('app_20270101020000', 'app_20270102020000'),
        ('app.2027.01.01_02.00.00', 'app.2027.01.02_02.00.00'),
        ('app-31-01-2027', 'app-01-02-2027'),
        ('app-2026-12', 'app-2027-01'),
        ('app-1798761600', 'app-1798848000'),
        ('2-2026-11-30-010000', '2-2026-12-22-020000'),
      ]) {
        expect(removed([old, made]), [old], reason: made);
      }
    });

    test('sorts days written first by their date', () {
      final dir = Directory(p.join(root.path, 'days'))..createSync();
      final [old, _, made] = [
        for (final day in ['31-01-2027', '01-02-2027', '02-02-2027'])
          (File(p.join(dir.path, '$day.sqlite'))..writeAsStringSync('x')).path,
      ];
      expect(pruneBackups(dir.path, 2, made: made, database: 'a.sqlite'), [
        old,
      ]);
    });

    test('takes no other digit for a part of them', () {
      for (final (other, made) in [
        ('app2-2027-01-01', 'app1-2027-01-02'),
        ('app-02-2027-01-01', 'app-01-2027-01-02'),
        ('app-1002-2027-01-01', 'app-1001-2027-01-02'),
        ('2027-01-01-2', '2027-01-02-1'),
        ('app02-01-2027', 'app01-02-2027'),
        ('app-1002', 'app-1001'),
        ('app-v2', 'app-v1'),
        ('shop-201202-2027-01-01', 'shop-201201-2027-01-02'),
      ]) {
        expect(removed([other, made]), isEmpty, reason: made);
      }
      // Nor the name of the database itself, where it is a date.
      final [other, made] = ['x-20260102-2027-01-01', 'x-20260101-2027-01-02'];
      expect(removed([other, made], database: '20260101.sqlite'), isEmpty);
    });

    test('20 hours and 30 minutes are no year', () {
      // As `date +%F-%H%M` names them: `02-01-2030` is in the last one.
      final names = [
        'db-2027-01-02-2030',
        'db-2027-01-03-2030',
        'db-2027-02-01-2030',
      ];
      expect(removed(names), [names[1], names[0]]);
    });

    test('takes no file for one of them that holds no date itself', () {
      expect(removed(['app-1234-56-78', 'app-2027-01-02']), isEmpty);
      // Nor another database's, whose number comes after the time.
      expect(
        removed([
          '2027-01-01-020000-1002',
          '2027-01-02-020000-1001',
        ], database: '1001.sqlite'),
        isEmpty,
      );
    });

    test('the live database stays when its path is a link to it', () {
      final data = Directory(p.join(root.path, 'dated'))..createSync();
      final live = File(p.join(data.path, 'app-2026-01-01.sqlite'))
        ..writeAsStringSync('live');
      final link = Link(p.join(root.path, 'live.sqlite'))
        ..createSync(live.path);
      final made = File(p.join(data.path, 'app-2026-01-02.sqlite'))
        ..writeAsStringSync('x');
      expect(
        pruneBackups(data.path, 1, made: made.path, database: link.path),
        isEmpty,
      );
    }, testOn: '!windows');

    test('the live database stays when a link leads to its directory', () {
      final data = Directory(p.join(root.path, 'data'))..createSync();
      final live = File(p.join(data.path, 'app-2026-01-01.sqlite'))
        ..writeAsStringSync('live');
      final link = Link(p.join(root.path, 'link'))..createSync(data.path);
      final made = File(p.join(link.path, 'app-2026-01-02.sqlite'))
        ..writeAsStringSync('x');
      expect(
        pruneBackups(link.path, 1, made: made.path, database: live.path),
        isEmpty,
      );
      expect(live.existsSync(), isTrue);
    });

    test('with --output beside the database deletes neither', () async {
      final target = p.join(root.path, 'a.sqlite');
      expect(await backup(['--output=$target', '--keep=1']), 0);
      expect(File(path).existsSync(), isTrue, reason: 'the live database');
      expect(File(target).existsSync(), isTrue, reason: 'the new backup');
    });
  });

  test(
    'db:backup writes to storage/backups and refuses other drivers',
    () async {
      Application app(String connection) =>
          Application.configure(basePath: root.path).withEnv({
            'APP_ENV': 'local',
            'DB_CONNECTION': connection,
            'DB_DATABASE': connection == 'sqlite' ? 'database.sqlite' : 'shop',
          }).create();
      final runner = DartisanRunner(() => app('sqlite'));
      final dir = p.join(root.path, 'storage', 'backups');
      expect(await runner.execute(['db:backup']), 0);
      List<String> names() => [
        for (final f in Directory(dir).listSync().whereType<File>())
          p.basename(f.path),
      ];
      expect(names().single, matches(RegExp(r'^database-[\d-]{17}\.sqlite$')));
      // A later name sorts after it; --keep=1 leaves only that one.
      final later = p.join(dir, 'database-2099-12-31-235959.sqlite');
      expect(
        await runner.execute(['db:backup', '--output=$later', '--keep=1']),
        0,
      );
      expect(names(), ['database-2099-12-31-235959.sqlite']);
      // The same name again is refused, not overwritten.
      expect(await runner.execute(['db:backup', '--output=$later']), 1);
      expect(
        await DartisanRunner(() => app('pgsql')).execute(['db:backup']),
        1,
      );
    },
  );
}
