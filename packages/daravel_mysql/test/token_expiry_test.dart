@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

final class Member extends Model with AuthenticatableModel {
  static final ModelDefinition<Member> definition = ModelDefinition<Member>(
    table: 'expiry_members',
    factory: Member.new,
    timestamps: false,
  );

  @override
  ModelDefinition<Member> get modelDefinition => Member.definition;
}

/// `expires_at` of a personal access token on MySQL and MariaDB:
/// `daravel/test/security/token_expiry_test.dart` has SQLite and PostgreSQL.
void main() {
  final url = Platform.environment['DARAVEL_TEST_MYSQL'];

  group('token expiry', () {
    late Application app;

    setUp(() async {
      app = Application.configure(basePath: Directory.systemTemp.path)
          .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
          .withEnv({'APP_ENV': 'testing', 'DB_URL': '$url?strict=true'})
          .withLogLevel(LogLevel.critical)
          .create();
      await app.boot();
    });

    Future<void> drop() => app.run(() async {
      final schema = await Schema.builder();
      for (final table in ['expiry_members', 'expiry_tokens']) {
        await schema.dropIfExists(table);
      }
    });

    tearDown(() async {
      await drop();
      await app.shutdown();
    });

    /// One member and a tokens table with an `expires_at` of the type
    /// [expiresAt], or without that column.
    Future<void> tables(String? expiresAt) async {
      await drop();
      await app.run(() async {
        final schema = await Schema.builder();
        await schema.create('expiry_members', (t) => t.id());
        await DB.statement('INSERT INTO expiry_members (id) VALUES (7)');
        await schema.create('expiry_tokens', (t) {
          t.id();
          t.morphs('tokenable');
          t.text('name');
          t.string('token', length: 64).unique();
          t.text('abilities').nullable();
          t.timestamp('last_used_at').nullable();
          t.timestamps();
        });
        if (expiresAt != null) {
          await DB.statement(
            'ALTER TABLE expiry_tokens ADD COLUMN expires_at $expiresAt NULL',
          );
        }
      });
    }

    /// Whether a token row with [values] signs its member in.
    Future<bool> accepted([
      Map<String, Object?> values = const {},
    ]) => app.run(() async {
      final guard = TokenGuard<Member>(
        name: 'api',
        table: 'expiry_tokens',
        provider: ModelUserProvider<Member>(Member.definition),
      );
      await DB.table('expiry_tokens').delete();
      final id = await DB.table('expiry_tokens').insertGetId({
        'tokenable_type': guard.users.morphClass,
        'tokenable_id': 7,
        'name': 'phone',
        // The SHA-256 of `secret`.
        'token':
            '2bb80d537b1da3e38bd30361aa855686bde0eacd7162fef6a25fe97bf527a25b',
        'abilities': '["*"]',
        'created_at': Clock.now().toUtc(),
        ...values,
      });
      final user = await guard.resolveUser(
        Request.fake(headers: {'authorization': 'Bearer $id|secret'}),
      );
      return user != null;
    });

    test('in a timestamp column', () async {
      await tables('timestamp');
      expect(await accepted({'expires_at': null}), isTrue);
      expect(await accepted({'expires_at': DateTime.utc(2037)}), isTrue);
      expect(await accepted({'expires_at': DateTime.utc(2020)}), isFalse);
      // Strict mode, the default, stores no date it cannot read.
      await expectLater(
        accepted({'expires_at': 'soon'}),
        throwsA(isA<QueryException>()),
      );
    });

    test('text that is no date, in a text column, counts as expired', () async {
      await tables('varchar(40)');
      expect(await accepted({'expires_at': '2999-01-01 00:00:00'}), isTrue);
      expect(await accepted({'expires_at': 'soon'}), isFalse);
      expect(await accepted({'expires_at': '-infinity'}), isFalse);
    });

    test('a table without expires_at, as Sanctum 2 made it, still '
        'authenticates', () async {
      await tables(null);
      expect(await accepted(), isTrue);
    });
  }, skip: url == null || url.isEmpty ? 'DARAVEL_TEST_MYSQL not set' : false);
}
