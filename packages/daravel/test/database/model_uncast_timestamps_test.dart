import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/test_databases.dart';

/// A model's timestamps without a cast (#1042), as Laravel's `getDates()`:
/// a `DateTime` accessor reads them on a model just created, which holds
/// the `DateTime` it wrote, and on one read back, which holds the driver's
/// text on SQLite and MySQL.
/// `daravel_mysql/test/orm_matrix_test.dart` runs these on MySQL.
const _table = 'uncast_timestamp_notes';

final class Note extends Model {
  Note([this._definition]);

  final ModelDefinition<Note>? _definition;

  static final ModelDefinition<Note> definition = define();

  static ModelDefinition<Note> define({String? dateFormat}) {
    late final ModelDefinition<Note> made;
    return made = ModelDefinition<Note>(
      table: _table,
      factory: () => Note(made),
      guarded: [],
      softDeletes: true,
      dateFormat: dateFormat,
    );
  }

  @override
  ModelDefinition<Note> get modelDefinition => _definition ?? definition;

  DateTime? get createdAt => getAttr('created_at');
  DateTime get updatedAt => getAttr('updated_at');
  DateTime? get deletedAt => getAttr('deleted_at');
}

void uncastTimestampTests(DatabaseOpener open) {
  late DatabaseManager db;
  final now = DateTime.utc(2026, 1, 2, 3, 4, 5);

  setUp(() async {
    db = open();
    final schema = await freshSchema(db, [_table]);
    await schema.create(_table, (t) {
      t.id();
      t.dateTime('read_at').nullable();
      t.timestamps(precision: 3);
      t.softDeletes('deleted_at', 3);
    });
    Clock.fake(now);
  });
  tearDown(() async {
    Clock.restore();
    await db.closeAll();
  });

  test(
    'read as a DateTime on a model just created and one read back',
    () async {
      final made = await Note.definition.query(db: db).create();
      final read = (await Note.definition.query(db: db).find(made.key!))!;
      for (final note in [made, read, await made.refresh() as Note]) {
        expect(note.createdAt, now);
        expect(note.updatedAt, now);
        expect(note.updatedAt.isUtc, isTrue);
        expect(note.deletedAt, isNull);
        expect(note.isDirty(), isFalse);
      }
      await read.delete();
      expect(read.deletedAt, now);
      final trashed = await Note.definition.query(db: db).withTrashed().first();
      expect(trashed!.deletedAt, now);
    },
  );

  test('keep the fraction the dateFormat writes', () async {
    final precise = now.add(const Duration(milliseconds: 250));
    Clock.fake(precise);
    final definition = Note.define(dateFormat: 'Y-m-d H:i:s.v');
    final made = await definition.query(db: db).create();
    expect(made.createdAt, precise);
    final read = (await definition.query(db: db).find(made.key!))!;
    expect(read.createdAt, precise);
  });

  test('keep what the driver gives for any other type asked for', () async {
    await Note.definition.query(db: db).create();
    final read = (await Note.definition.query(db: db).first())!;
    final raw = read.attributes['created_at'];
    expect(read['created_at'], raw);
    expect(read.getAttr<Object?>('created_at'), raw);
    expect(read.toMap()['created_at'], raw);
    if (raw is String) {
      expect(read.getAttr<String?>('created_at'), raw);
    }
  });

  test(
    'are ISO-8601 in JSON, on a model just created and one read back',
    () async {
      final note = await Note.definition.query(db: db).create({'read_at': now});
      final made = note.toJson();
      await note.delete();
      final read = (await Note.definition.query(db: db).withTrashed().first())!;
      final json = read.toJson();
      const iso = '2026-01-02T03:04:05.000000Z';
      for (final key in ['created_at', 'updated_at', 'deleted_at']) {
        expect(json[key], iso, reason: key);
      }
      expect(made['created_at'], iso);
      // The text of the driver stays for a date the model knows nothing of.
      if (read.attributes['read_at'] is String) {
        expect(json['read_at'], read.attributes['read_at']);
      }
      // As it was read, with its fraction.
      final other = Note()
        ..hydrateFrom({
          'created_at': '2026-01-02 03:04:05.678',
          'updated_at': '2026-01-02T03:04:05+02:00',
          'deleted_at': 'yesterday',
        }, db: db);
      expect(other.toJson(), {
        'created_at': '2026-01-02T03:04:05.678000Z',
        'updated_at': '2026-01-02T01:04:05.000000Z',
        'deleted_at': 'yesterday',
      });
    },
  );

  test('text that is no SQL date stays as it is in JSON', () {
    for (final text in [
      '0000-00-00 00:00:00',
      '1704190830',
      '2024-13-01 00:00:00',
    ]) {
      final note = Note()..hydrateFrom({'created_at': text}, db: db);
      expect(note.toJson(), {'created_at': text});
    }
  });

  test('another date column without a cast is not read as one', () async {
    await Note.definition.query(db: db).create({'read_at': now});
    final read = (await Note.definition.query(db: db).first())!;
    if (read.attributes['read_at'] is String) {
      expect(
        () => read.getAttr<DateTime?>('read_at'),
        throwsA(isA<TypeError>()),
      );
    }
  });

  test('text that is not a date is an error, not a null', () {
    final note = Note()..hydrateFrom({'created_at': 'yesterday'}, db: db);
    expect(() => note.createdAt, throwsA(isA<TypeError>()));
  });
}

void main() => forEachDatabase(uncastTimestampTests);
