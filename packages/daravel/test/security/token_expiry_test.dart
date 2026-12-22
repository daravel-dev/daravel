@Tags(['security'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../database/support/test_databases.dart';

final class Member extends Model with AuthenticatableModel {
  static final ModelDefinition<Member> definition = ModelDefinition<Member>(
    table: 'members',
    factory: Member.new,
    timestamps: false,
  );

  @override
  ModelDefinition<Member> get modelDefinition => Member.definition;
}

/// Only NULL and PostgreSQL's `infinity` mean "never" in a token's
/// `expires_at`. A value that is there and is no date counts as expired.
void main() {
  group('sqlite', () => _suite(() async => null));
  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url != null && url.isNotEmpty) {
    group('pgsql', () {
      late String own;
      setUpAll(() async => own = await ownPostgresDatabase(url, 'token_dates'));
      _suite(() async => own);
    }, tags: 'integration');
  }
}

void _suite(Future<String?> Function() databaseUrl) {
  late Application app;

  /// A tokens table whose dates are [dates] columns, with one member.
  Future<void> boot(String dates) async {
    final url = await databaseUrl();
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          if (url == null) 'DB_DATABASE': ':memory:' else 'DB_URL': url,
        })
        .withLogLevel(LogLevel.critical)
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    await app.run(() async {
      final schema = await Schema.builder();
      for (final table in ['members', 'personal_access_tokens']) {
        await schema.dropIfExists(table);
      }
      await schema.create('members', (t) => t.id());
      await DB.statement('INSERT INTO members (id) VALUES (7)');
      await schema.create('personal_access_tokens', (t) {
        t.id();
        t.morphs('tokenable');
        t.text('name');
        t.string('token', length: 64).unique();
        t.text('abilities').nullable();
      });
      for (final column in const [
        'last_used_at',
        'expires_at',
        'created_at',
        'updated_at',
      ]) {
        await DB.statement(
          'ALTER TABLE personal_access_tokens ADD COLUMN $column $dates NULL',
        );
      }
    });
  }

  /// Whether a token whose [column] holds [value] signs its member in.
  Future<bool> accepted(String column, Object? value, {Duration? expiration}) =>
      app.run(() async {
        final guard = TokenGuard<Member>(
          name: 'api',
          provider: ModelUserProvider<Member>(Member.definition),
          expiration: expiration,
        );
        final issued = await guard.issue(Member()..setAttr('id', 7), 'phone');
        await DB
            .table('personal_access_tokens')
            .where('id', issued.accessToken.id)
            .update({column: value});
        final user = await guard.resolveUser(
          Request.fake(
            headers: {'authorization': 'Bearer ${issued.plainTextToken}'},
          ),
        );
        return user != null;
      });

  final past = DateTime.utc(2020);
  final future = DateTime.utc(2999);

  test('expires_at in a timestamp column', () async {
    await boot('timestamp');
    expect(await accepted('expires_at', null), isTrue);
    expect(await accepted('expires_at', 'infinity'), isTrue);
    expect(await accepted('expires_at', future), isTrue);
    expect(await accepted('expires_at', past), isFalse);
    expect(await accepted('expires_at', '-infinity'), isFalse);
  });

  test('expires_at in a text column', () async {
    await boot('varchar(40)');
    expect(await accepted('expires_at', null), isTrue);
    expect(await accepted('expires_at', 'infinity'), isTrue);
    expect(await accepted('expires_at', '2999-01-01 00:00:00'), isTrue);
    expect(await accepted('expires_at', '2020-01-01 00:00:00'), isFalse);
    for (final text in ['-infinity', 'soon', '', ' ', '31/12/2999', '0']) {
      expect(await accepted('expires_at', text), isFalse, reason: '"$text"');
    }
  });

  test('created_at, with a lifetime for every token', () async {
    const hour = Duration(hours: 1);
    await boot('timestamp');
    Future<bool> created(Object? value) =>
        accepted('created_at', value, expiration: hour);
    // `issue` writes an expires_at of its own under a lifetime, which ends
    // in an hour as well: what is refused here is refused for created_at.
    expect(await created(Clock.now().toUtc()), isTrue);
    expect(await created('infinity'), isTrue);
    expect(await created(past), isFalse);
    expect(await created('-infinity'), isFalse);
  });

  test('created_at in a text column, with a lifetime', () async {
    await boot('varchar(40)');
    expect(
      await accepted(
        'created_at',
        'soon',
        expiration: const Duration(hours: 1),
      ),
      isFalse,
    );
    expect(await accepted('created_at', 'soon'), isTrue, reason: 'no lifetime');
  });

  test('a table without expires_at, as Sanctum 2 made it, still '
      'authenticates', () async {
    await boot('timestamp');
    await app.run(() async {
      final guard = TokenGuard<Member>(
        name: 'api',
        provider: ModelUserProvider<Member>(Member.definition),
      );
      final issued = await guard.issue(Member()..setAttr('id', 7), 'phone');
      await DB.statement(
        'ALTER TABLE personal_access_tokens DROP COLUMN expires_at',
      );
      for (final token in [
        issued.plainTextToken,
        issued.plainTextToken.split('|').last,
      ]) {
        final user = await guard.resolveUser(
          Request.fake(headers: {'authorization': 'Bearer $token'}),
        );
        expect(user, isNotNull);
      }
    });
  });
}
