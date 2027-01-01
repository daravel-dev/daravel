import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../support/by_chance.dart';

/// The same few queries again and again on two connections of one file, while
/// rows, columns and the table itself change under them. A statement that is
/// kept says what one says that nobody has seen before.
void main() {
  late Directory folder;
  late Application app;

  setUpAll(() async {
    folder = Directory.systemTemp.createTempSync('kept');
    final file = '${folder.path}/kept.sqlite';
    ConnectionConfig config(Env _) => ConnectionConfig(
      driver: 'sqlite',
      database: file,
      options: const {'journal_mode': 'WAL', 'synchronous': 'OFF'},
    );
    app = Application.configure()
        .withEnv({
          'APP_ENV': 'testing',
          'LOG_CHANNEL': 'null',
          'DB_CONNECTION': 'a',
          'DB_DATABASE': file,
        })
        .withDatabaseConnection('a', config)
        .withDatabaseConnection('b', config)
        .create();
    await app.boot();
  });

  tearDownAll(() async {
    await app.shutdown();
    folder.deleteSync(recursive: true);
  });

  byChance(
    'a kept statement says what a new one says',
    6,
    (r) => app.run(() => _Program(r).run()),
  );
}

final class _Item extends Model {
  _Item();

  static final ModelDefinition<_Item> definition = ModelDefinition<_Item>(
    table: 'items',
    factory: _Item.new,
    guarded: const [],
    timestamps: false,
  );

  @override
  ModelDefinition<_Item> get modelDefinition => definition;
}

String _said(Object? value) => switch (value) {
  final Uint8List bytes => 'bytes $bytes',
  final String text => jsonEncode(text),
  final Model model => _said(model.attributes),
  final List<Object?> list => '[${list.map(_said).join(', ')}]',
  final Map<Object?, Object?> map =>
    '{${[for (final e in map.entries) '${e.key}: ${_said(e.value)}'].join(', ')}}',
  null => 'null',
  _ => '${value.runtimeType} $value',
};

final class _Program {
  _Program(this.r);

  final Random r;
  final done = <String>[];

  /// The column that comes and goes, by one name or another.
  String? extra;

  /// Makes a text that no connection has prepared yet.
  static var _new = 0;

  Object? value() => oneOf(r, [
    null, 0, 1, 2, -1, 2.0, 0.5, '1', 'a', 'A', '', 'é', 9007199254740993, //
    'x' * 5000, Uint8List.fromList([1, 0, 255]),
  ]);

  String connection() => oneOf(r, ['a', 'a', 'b']);

  Future<void> table() async {
    await DB.statement('DROP TABLE IF EXISTS items');
    await DB.statement('CREATE TABLE items (id INTEGER PRIMARY KEY, n, t)');
    extra = null;
    for (var id = 1; id <= 4; id++) {
      await insert('a', id);
    }
  }

  Future<void> insert(String on, [int? id]) => DB.manager.statement(
    'INSERT INTO items (id, n, t) VALUES (?, ?, ?)',
    [id, value(), value()],
    on,
  );

  Future<String> outcome(Future<Object?> Function() ask) async {
    try {
      return _said(await ask());
    } on QueryException catch (error) {
      return 'throws ${RegExp('no such [^,]*').stringMatch('$error')}';
    }
  }

  Future<void> read() async {
    final on = connection();
    final (sql, count) = oneOf(r, [
      ('SELECT * FROM items ORDER BY id', 0),
      ('SELECT id, n AS a, t AS a FROM items WHERE id > ? ORDER BY id', 1),
      ('SELECT typeof(?) AS x, count(*) AS c FROM items WHERE n = ?', 2),
      ('SELECT extra FROM items ORDER BY id', 0),
      ('SELECT i.*, j.* FROM items i JOIN items j ON j.id = i.id', 0),
    ]);
    final bindings = [for (var i = 0; i < count; i++) value()];
    done.add('$on reads $sql $bindings');
    // Now and then two of one text at once.
    final kept = await Future.wait([
      for (var i = r.nextInt(4) == 0 ? 2 : 1; i > 0; i--)
        outcome(() => DB.manager.select(sql, bindings, on)),
    ]);
    final anew = await outcome(
      () => DB.manager.select('$sql /* ${_new++} */', bindings, on),
    );
    expect(kept, everyElement(anew), reason: done.join('\n'));
  }

  /// What the query builder and the models keep the text of.
  Future<void> ask() async {
    final on = connection(), id = 1 + r.nextInt(6), number = value();
    done.add('$on asks for $id and ${_said(number)}');
    Future<String> raw(String sql, [List<Object?> bindings = const []]) =>
        outcome(() => DB.manager.select('$sql /* ${_new++} */', bindings, on));
    final row = await raw('SELECT * FROM items WHERE id = ?', [id]);
    final all = await raw('SELECT * FROM items ORDER BY id');
    final items = DB.table('items', connection: on);
    expect(
      '[${[?await items.find(id)].map(_said).join()}]',
      row,
      reason: done.join('\n'),
    );
    expect(
      await outcome(
        () => DB.table('items', connection: on).orderBy('id').get(),
      ),
      all,
      reason: done.join('\n'),
    );
    if (on == 'a') {
      expect(
        _said([?await _Item.definition.query().find(id)]),
        row,
        reason: done.join('\n'),
      );
      expect(
        _said(await _Item.definition.query().orderBy('id').get()),
        all,
        reason: done.join('\n'),
      );
    }
    if (number != null) {
      expect(
        '[{c: int ${await DB.table('items', connection: on).where('n', number).count()}}]',
        await raw('SELECT count(*) AS c FROM items WHERE n = ?', [number]),
        reason: done.join('\n'),
      );
    }
  }

  Future<void> write(String on) async {
    final id = 1 + r.nextInt(6);
    done.add('$on writes $id');
    switch (r.nextInt(4)) {
      case 0:
        await insert(on);
      case 1:
        await DB.table('items', connection: on).where('id', id).delete();
      case 2:
        final written = {
          'n': value(),
          if (r.nextBool()) 't': value(),
          ?extra: value(),
        };
        await DB.table('items', connection: on).where('id', id).update(written);
        final row = await DB.table('items', connection: on).find(id);
        if (row != null) {
          expect(
            _said({for (final key in written.keys) key: row[key]}),
            _said(written),
            reason: done.join('\n'),
          );
        }
      default:
        final written = {'n': value(), 't': value()};
        final made = await DB
            .table('items', connection: on)
            .insertGetId(written);
        expect(
          _said(await DB.table('items', connection: on).find(made)),
          _said({'id': made, ...written, ?extra: null}),
          reason: done.join('\n'),
        );
    }
  }

  Future<void> change() async {
    final on = connection();
    if (r.nextInt(3) == 0) {
      done.add('the table is made again');
      await table();
    } else {
      // SQLite adds a column to the table as this connection last saw it.
      await DB.manager.select('SELECT * FROM items', const [], on);
      done.add('$on has $extra and changes it');
      final gone = extra;
      extra = gone == null ? oneOf(r, ['extra', 'other']) : null;
      await DB.manager.statement(
        gone == null
            ? 'ALTER TABLE items ADD $extra'
            : 'ALTER TABLE items DROP COLUMN $gone',
        const [],
        on,
      );
    }
  }

  Future<void> run() async {
    await table();
    for (var i = 0; i < 25; i++) {
      switch (r.nextInt(8)) {
        case 0 || 1 || 2:
          await read();
        case 3 || 4:
          await ask();
        case 5:
          await write(connection());
        case 6:
          await change();
        default:
          // Read and written inside, and then taken back.
          final before = extra, goesBack = r.nextBool();
          done.add('a transaction');
          try {
            await DB.transaction(() async {
              await write('a');
              if (r.nextBool()) await read();
              await write('a');
              if (goesBack) throw const FormatException();
            }, connection: 'a');
          } on FormatException {
            done.add('goes back');
            extra = before;
          }
      }
    }
  }
}
