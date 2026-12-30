@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../database/support/test_databases.dart';

final class Clerk extends Model with AuthenticatableModel {
  static final ModelDefinition<Clerk> definition = ModelDefinition<Clerk>(
    table: 'rehash_clerks',
    factory: Clerk.new,
    timestamps: false,
    fillable: ['email', 'password'],
    globalScopes: [
      // No row of an outer join can be locked with it.
      (ModelQuery<Clerk> query) => query.leftJoin(
        'rehash_desks',
        'rehash_desks.clerk_id',
        '=',
        'rehash_clerks.id',
      ),
    ],
  );

  @override
  ModelDefinition<Clerk> get modelDefinition => Clerk.definition;
}

/// `rehashPasswordIfRequired` beside another connection that stores a
/// password at the same time.
void main() {
  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url == null || url.isEmpty) {
    test('rehash (skipped: DARAVEL_TEST_PG not set)', () {}, skip: true);
    return;
  }
  final low = HashManager(const HashConfig(bcryptRounds: 4));
  final high = HashManager(const HashConfig(bcryptRounds: 5));
  late DatabaseManager other;
  late Application app;
  late Clerk clerk;

  setUp(() async {
    other = postgresFromUrl(url);
    addTearDown(other.closeAll);
    final schema = await freshSchema(other, ['rehash_clerks', 'rehash_desks']);
    await schema.create('rehash_clerks', (table) {
      table.id();
      table.string('email');
      table.string('password');
    });
    await schema.create('rehash_desks', (table) {
      table.unsignedBigInteger('clerk_id');
    });
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({'APP_ENV': 'testing', 'DB_URL': url})
        .withLogLevel(LogLevel.emergency)
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    clerk = await app.run(
      () async => Clerk.definition.query().create({
        'email': 'ana@x.io',
        'password': await low.make('old'),
      }),
    );
  });

  Future<Object?> stored() async =>
      (await other.table('rehash_clerks').first())!['password'];

  Future<void> rehash() => app.run(
    () => ModelUserProvider<Clerk>(
      Clerk.definition,
      hasher: high,
    ).rehashPasswordIfRequired(clerk, {'password': 'old'}),
  );

  test('stores the new hash', () async {
    await rehash();
    expect(await stored(), startsWith(r'$2y$05$'));
  });

  test('waits for a password that is being stored, and leaves it', () async {
    final replacement = await low.make('new');
    final written = Completer<void>();
    final commit = Completer<void>();
    final change = other.transaction(() async {
      await other.table('rehash_clerks').update({'password': replacement});
      written.complete();
      await commit.future;
    });
    await written.future;
    final rehashed = rehash();
    // Until it waits for the row.
    final watch = Stopwatch()..start();
    while ((await other.select(
      'SELECT 1 FROM pg_locks l JOIN pg_stat_activity a USING (pid) '
      "WHERE NOT l.granted AND a.query LIKE '%rehash_clerks%'",
    )).isEmpty) {
      expect(watch.elapsed, lessThan(const Duration(seconds: 20)));
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    commit.complete();
    await change;
    await rehashed;
    expect(await stored(), replacement);
  });
}
