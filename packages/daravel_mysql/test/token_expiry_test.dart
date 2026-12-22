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

/// Without strict mode MySQL and MariaDB store a date they cannot read as
/// the zero date, which a row gives as null. In a token's `expires_at` it
/// must not read as the null that means "never".
void main() {
  final url = Platform.environment['DARAVEL_TEST_MYSQL'];

  test('a zero date in a token counts as expired', () async {
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
        .withEnv({'APP_ENV': 'testing', 'DB_URL': '$url?strict=false'})
        .withLogLevel(LogLevel.critical)
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    await app.run(() async {
      final schema = await Schema.builder();
      Future<void> drop() async {
        for (final table in ['expiry_members', 'expiry_tokens']) {
          await schema.dropIfExists(table);
        }
      }

      await drop();
      addTearDown(() => app.run(drop));
      await schema.create('expiry_members', (t) => t.id());
      await DB.statement('INSERT INTO expiry_members (id) VALUES (7)');
      await schema.create('expiry_tokens', (t) {
        t.id();
        t.morphs('tokenable');
        t.text('name');
        t.string('token', length: 64).unique();
        t.text('abilities').nullable();
        t.timestamp('last_used_at').nullable();
        t.timestamp('expires_at').nullable();
        t.timestamps();
      });

      /// Whether a token whose [column] was set to [value] signs its member
      /// in, by its id and by its secret alone.
      Future<bool> accepted(
        String column,
        Object? value, {
        Duration? expiration,
        String? stored,
      }) async {
        final guard = TokenGuard<Member>(
          name: 'api',
          table: 'expiry_tokens',
          provider: ModelUserProvider<Member>(Member.definition),
          expiration: expiration,
        );
        final member = Member()..setAttr('id', 7);
        await guard.revokeAll(member);
        final issued = await guard.issue(member, 'phone');
        await DB.statement('UPDATE expiry_tokens SET $column = ?', [value]);
        final row = (await DB.select(
          'SELECT CAST($column AS CHAR) AS held FROM expiry_tokens',
        )).single;
        if (stored != null) {
          expect(row['held'], stored);
        }
        final token = issued.plainTextToken;
        final results = [
          for (final bearer in [token, token.split('|').last])
            await guard.resolveUser(
                  Request.fake(headers: {'authorization': 'Bearer $bearer'}),
                ) !=
                null,
        ];
        expect(results.toSet(), hasLength(1));
        final listed = (await guard.tokens(member)).single;
        if (column == 'expires_at') {
          expect(listed.isExpired(), !results.first);
        }
        return results.first;
      }

      const zero = '0000-00-00 00:00:00';
      expect(await accepted('expires_at', null), isTrue);
      expect(await accepted('expires_at', '2037-01-01 00:00:00'), isTrue);
      expect(await accepted('expires_at', '2020-01-01 00:00:00'), isFalse);
      expect(await accepted('expires_at', zero, stored: zero), isFalse);
      // Text that is no date.
      expect(await accepted('expires_at', 'soon', stored: zero), isFalse);
      expect(
        await accepted('created_at', zero, stored: zero),
        isTrue,
        reason: 'no lifetime',
      );
      const years = Duration(days: 3650);
      expect(
        await accepted('created_at', zero, stored: zero, expiration: years),
        isFalse,
      );
      expect(
        await accepted('created_at', '2026-01-01 00:00:00', expiration: years),
        isTrue,
      );
    });
  }, skip: url == null || url.isEmpty ? 'DARAVEL_TEST_MYSQL not set' : false);
}
