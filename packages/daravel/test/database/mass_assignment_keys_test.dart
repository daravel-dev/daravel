import 'dart:collection';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

final class Guarded extends Model {
  static final ModelDefinition<Guarded> definition = ModelDefinition<Guarded>(
    table: 'ma_users',
    factory: Guarded.new,
    timestamps: false,
    guarded: const ['role', 'meta'],
    casts: {'meta': const JsonCast()},
    relations: {
      'posts': () => HasMany<GuardedPost>(
        () => GuardedPost.definition,
        foreignKey: 'user_id',
      ),
    },
  );
  @override
  ModelDefinition<Guarded> get modelDefinition => definition;
}

final class GuardedPost extends Model {
  static final ModelDefinition<GuardedPost> definition =
      ModelDefinition<GuardedPost>(
        table: 'ma_posts',
        factory: GuardedPost.new,
        timestamps: false,
        guarded: const ['role'],
      );
  @override
  ModelDefinition<GuardedPost> get modelDefinition => definition;
}

final class Fillable extends Model {
  static final ModelDefinition<Fillable> definition = ModelDefinition<Fillable>(
    table: 'ma_users',
    factory: Fillable.new,
    timestamps: false,
    fillable: const ['name', 'meta'],
    casts: {'meta': const JsonCast()},
  );
  @override
  ModelDefinition<Fillable> get modelDefinition => definition;
}

/// The keys that wrote a guarded column before: the grammar trims keys,
/// SQLite and MySQL match column names in any case, MySQL accepts a
/// table-qualified column, and `->` writes into a JSON column.
const List<String> bypassKeys = [
  'role ',
  ' role',
  'ROLE',
  'ma_users.role',
  'meta->role',
];

/// Mass assignment never writes a guarded column, whatever the key's
/// spelling (Laravel's `GuardsAttributes::isFillable`), on SQLite and (with
/// `DARAVEL_TEST_PG`) PostgreSQL. The MySQL run is in `daravel_mysql`.
void main() {
  final pg = Platform.environment['DARAVEL_TEST_PG'];
  Application build(Map<String, String> env) =>
      Application.configure(basePath: Directory.systemTemp.path)
          .withEnv({'APP_ENV': 'testing', ...env})
          .withLogLevel(LogLevel.critical)
          .create();
  final runs = <String, Application Function()>{
    'SQLite': () => build({
      'DB_CONNECTION': 'sqlite',
      'DB_DATABASE': p.join(
        Directory.systemTemp.createTempSync('mass_assignment_').path,
        'db.sqlite',
      ),
    }),
    if (pg != null && pg.isNotEmpty)
      'PostgreSQL': () => build({'DB_CONNECTION': 'pgsql', 'DB_URL': pg}),
  };

  // fill() goes through a map by forEach, which a map of its own may inherit.
  test('fill() takes what the entries of any map say', () {
    final given = <String, Object?>{
      'name': 'Ada',
      'role': 'admin',
      'meta': {'a': 1},
    };
    for (final attributes in <Map<String, Object?>>[
      given,
      UnmodifiableMapView(given),
      _Upper(given),
    ]) {
      final model = Fillable()..fill(attributes);
      final expected = Fillable();
      for (final MapEntry(:key, :value) in attributes.entries) {
        if (key != 'role') {
          expected.setAttr(key, value);
        }
      }
      expect(model.attributes, expected.attributes);
      expect(model.attributes.keys, ['name', 'meta']);
    }
    expect((Fillable()..fill(_Upper(given)))['name'], 'ADA');
  });

  group('isFillable', () {
    test('guarded columns: a plain identifier not guarded in any case; '
        'never a `.` or a leading `_`', () {
      final d = Guarded.definition;
      expect(d.isFillable('name'), isTrue);
      for (final key in [
        ...bypassKeys,
        'Role',
        'role\u0000',
        'r${String.fromCharCode(0x043e)}le', // Cyrillic o
        '${String.fromCharCode(0xff52)}ole', // fullwidth r
        '_secret',
        'a.b',
        '',
      ]) {
        expect(d.isFillable(key), isFalse, reason: key);
      }
    });

    test('fillable: only a key listed exactly, so not `meta->role` with '
        '`meta` listed (as Laravel 13.40)', () {
      final d = Fillable.definition;
      expect(d.isFillable('name'), isTrue);
      expect(d.isFillable('meta'), isTrue);
      for (final key in [...bypassKeys, 'NAME', 'name ', 'meta->x']) {
        expect(d.isFillable(key), isFalse, reason: key);
      }
    });

    test('guarded empty: anything but a `.` or a leading `_`, as Laravel', () {
      final d = ModelDefinition<Guarded>(
        table: 'x',
        factory: Guarded.new,
        guarded: const [],
      );
      expect(d.isFillable('meta->role'), isTrue);
      expect(d.isFillable('role'), isTrue);
      expect(d.isFillable('x.role'), isFalse);
      expect(d.isFillable('_token'), isFalse);
    });

    test('guarded `*` and no fillable: nothing', () {
      final d = ModelDefinition<Guarded>(table: 'x', factory: Guarded.new);
      expect(d.isFillable('name'), isFalse);
    });
  });

  for (final MapEntry(key: name, value: create) in runs.entries) {
    group(name, () {
      late Application app;

      setUp(() async {
        Model.preventSilentlyDiscardingAttributes = false;
        app = create();
        await app.boot();
        await app.run(() async {
          final schema = await Schema.builder();
          await schema.dropIfExists('ma_posts');
          await schema.dropIfExists('ma_users');
          await schema.create('ma_users', (t) {
            t.id();
            t.string('name').nullable();
            t.string('role').nullable();
            t.json('meta').nullable();
          });
          await schema.create('ma_posts', (t) {
            t.id();
            t.integer('user_id').nullable();
            t.string('title').nullable();
            t.string('role').nullable();
          });
        });
      });

      tearDown(() async {
        Model.preventSilentlyDiscardingAttributes = false;
        await app.run(() async {
          final schema = await Schema.builder();
          await schema.dropIfExists('ma_posts');
          await schema.dropIfExists('ma_users');
        });
        await app.shutdown();
      });

      /// A user whose guarded columns hold `user`.
      Future<Guarded> seeded() async {
        final user = Guarded.definition.newInstance()
          ..forceFill({
            'name': 'Ana',
            'role': 'user',
            'meta': {'role': 'user'},
          });
        await user.save();
        return user;
      }

      Future<(Object?, Object?)> guardedOf(Object? id) async {
        final row = (await DB.table('ma_users').where('id', id).first())!;
        final meta = row['meta'];
        return (
          row['role'],
          meta == null ? null : Guarded.definition.casts['meta']!.get(meta),
        );
      }

      void expectUntouched((Object?, Object?) values, String key) {
        expect(values.$1, anyOf(isNull, 'user'), reason: 'role via $key');
        expect(
          values.$2,
          anyOf(isNull, {'role': 'user'}),
          reason: 'meta via $key',
        );
      }

      for (final key in bypassKeys) {
        test('fill + save with ${key.trim()} (${key.length} chars) keeps the '
            'guarded column', () async {
          await app.run(() async {
            final user = await seeded();
            user.fill({key: 'admin', 'name': 'Bo'});
            await user.save();
            expectUntouched(await guardedOf(user.key), key);
            expect(
              (await DB
                  .table('ma_users')
                  .where('id', user.key)
                  .first())!['name'],
              'Bo',
            );
          });
        });

        test('create with ${key.trim()} (${key.length} chars) leaves the '
            'guarded column empty', () async {
          await app.run(() async {
            final user = await Guarded.definition.query().create({
              key: 'admin',
              'name': 'Bo',
            });
            expectUntouched(await guardedOf(user.key), key);
          });
        });
      }

      test('every path that mass assigns: update, firstOrCreate, '
          'updateOrCreate, newInstance, a relation create', () async {
        await app.run(() async {
          for (final key in bypassKeys) {
            final user = await seeded();
            await user.update({key: 'admin'});
            expectUntouched(await guardedOf(user.key), 'update $key');

            final first = await Guarded.definition.query().firstOrCreate(
              {'name': 'first $key'},
              {key: 'admin'},
            );
            expectUntouched(await guardedOf(first.key), 'firstOrCreate $key');

            final upserted = await Guarded.definition.query().updateOrCreate(
              {'name': 'Ana'},
              {key: 'admin'},
            );
            expectUntouched(
              await guardedOf(upserted.key),
              'updateOrCreate $key',
            );
            final created = await Guarded.definition.query().updateOrCreate(
              {'name': 'new $key'},
              {key: 'admin'},
            );
            expectUntouched(
              await guardedOf(created.key),
              'updateOrCreate $key',
            );

            final fresh = Guarded.definition.newInstance({
              key: 'admin',
              'name': 'fresh',
            });
            await fresh.save();
            expectUntouched(await guardedOf(fresh.key), 'newInstance $key');

            final postKey = key.replaceAll('ma_users', 'ma_posts');
            final relation = Guarded.definition.requireRelation(
              'posts',
            ) as HasMany<GuardedPost>;
            final post = await relation.create(
              user,
              App.make<DatabaseManager>(),
              {postKey: 'admin', 'title': 't'},
            );
            final row = (await DB
                .table('ma_posts')
                .where('id', post.key)
                .first())!;
            expect(row['role'], isNull, reason: 'relation create $postKey');
          }
        });
      });

      test('with preventSilentlyDiscardingAttributes the key is refused '
          'as a guarded one', () async {
        Model.preventSilentlyDiscardingAttributes = true;
        await app.run(() async {
          final user = await seeded();
          for (final key in bypassKeys) {
            expect(
              () => user.fill({key: 'admin'}),
              throwsA(isA<MassAssignmentException>()),
              reason: key,
            );
          }
        });
      });

      test(
        'random spellings of the guarded columns never change them',
        () async {
          final random = Random(20261113);
          final pieces = [
            ' ',
            String.fromCharCode(9), // tab
            '.',
            '->',
            String.fromCharCode(0),
            String.fromCharCode(0x00a0), // no-break space
            '_',
            String.fromCharCode(0x043e), // Cyrillic o
          ];
          String spell() {
            final base = random.nextBool() ? 'role' : 'meta';
            final cased = String.fromCharCodes([
              for (final c in base.codeUnits)
                random.nextBool() && c >= 97 ? c - 32 : c,
            ]);
            final before = random.nextInt(3) == 0
                ? pieces[random.nextInt(pieces.length)]
                : '';
            final after = random.nextInt(2) == 0
                ? pieces[random.nextInt(pieces.length)] +
                      (random.nextBool() ? 'role' : '')
                : '';
            final table = random.nextInt(4) == 0 ? 'ma_users.' : '';
            return '$table$before$cased$after';
          }

          await app.run(() async {
            final user = await seeded();
            for (var i = 0; i < 300; i++) {
              final key = spell();
              try {
                user.fill({key: 'admin'});
                await user.save();
              } on QueryException {
                // A key that is no column at all: refused by the database.
                await user.refresh();
              }
              expectUntouched(await guardedOf(user.key), key);
            }
          });
        },
      );
    }, tags: name == 'PostgreSQL' ? 'integration' : null);
  }
}

/// A map of an application: its texts are read in upper case, and all but
/// the four members that it has to have are inherited.
final class _Upper extends MapBase<String, Object?> {
  _Upper(this._values);

  final Map<String, Object?> _values;

  @override
  Iterable<String> get keys => _values.keys;
  @override
  Object? operator [](Object? key) => switch (_values[key]) {
    final String text => text.toUpperCase(),
    final other => other,
  };
  @override
  void operator []=(String key, Object? value) => throw UnsupportedError('');
  @override
  Object? remove(Object? key) => throw UnsupportedError('');
  @override
  void clear() => throw UnsupportedError('');
}
