@Tags(['integration'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:test/test.dart';

final class Clerk extends Model with AuthenticatableModel {
  static final ModelDefinition<Clerk> definition = ModelDefinition<Clerk>(
    table: 'spelling_clerks',
    factory: Clerk.new,
    timestamps: false,
    fillable: ['email', 'phone', 'born', 'balance', 'password'],
  );

  @override
  ModelDefinition<Clerk> get modelDefinition => Clerk.definition;
}

/// MySQL compares texts by a collation, which finds a user by many more
/// spellings of an address than people type. The provider finds them by those
/// that a rate limiter counts as one.
void main() {
  final url = Platform.environment['DARAVEL_TEST_MYSQL'];
  final provider = ModelUserProvider<Clerk>(Clerk.definition);

  for (final collation in [
    'utf8mb4_unicode_ci',
    'utf8mb4_general_ci',
    'utf8mb4_0900_ai_ci',
  ]) {
    test('users are found by the spellings that count as one: '
        '$collation', () async {
      final app = Application.configure(basePath: Directory.systemTemp.path)
          .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
          .withEnv({'APP_ENV': 'testing', 'DB_URL': url!})
          .withLogLevel(LogLevel.emergency)
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      await app.run(() async {
        final known = await DB.select(
          'SELECT 1 FROM information_schema.COLLATIONS '
          'WHERE COLLATION_NAME = ?',
          [collation],
        );
        if (known.isEmpty) {
          markTestSkipped('This server has no $collation.');
          return;
        }
        await Schema.dropIfExists('spelling_clerks');
        addTearDown(
          () => app.run(() => Schema.dropIfExists('spelling_clerks')),
        );
        await DB.statement(
          'CREATE TABLE spelling_clerks (id BIGINT UNSIGNED PRIMARY KEY '
          'AUTO_INCREMENT, email VARCHAR(255) CHARACTER SET utf8mb4 '
          'COLLATE $collation UNIQUE, name VARCHAR(255) CHARACTER SET utf8mb4 '
          'COLLATE $collation, phone INT(8) ZEROFILL, born DATE, '
          'seen DATETIME(6), balance DECIMAL(15, 2), password VARCHAR(255))',
        );
        await Clerk.definition.query().create({
          'email': 'ana.weiss2@x.io',
          'phone': 812345,
          'born': '1990-05-07',
          'balance': 123,
          'password': 'x',
        });
        Future<bool> stored(String column, Object value) async =>
            await DB.table('spelling_clerks').where(column, value).count() == 1;
        Future<bool> found(String column, Object value) async =>
            await provider.retrieveByCredentials({column: value}) != null;

        final counted = RateLimiter.storeKey('ana.weiss2@x.io');
        var several = 0;
        for (final typed in [
          'ana.weiss2@x.io',
          'Ana.Weiss2@X.io',
          'ana.weiss2@x.io ',
          'àñâ.weïss2@x.io',
          'ana.wei\u0073\u0301s2@x.io',
          'ana.weiß2@x.io',
          'ａｎａ．ｗｅｉｓｓ２＠ｘ．ｉｏ',
          'ana.weiss٢@x.io',
          'ana\u200b.weiss2@x.io',
          'ⓐna.weiss2@x.io',
          'ªna.weiss2@x.io',
          'ana.weiss²@x.io',
          '𝐚na.weiss2@x.io',
          'ana.weiss3@x.io',
        ]) {
          final one = RateLimiter.storeKey(typed) == counted;
          expect(
            await found('email', typed),
            one && await stored('email', typed),
            reason: typed,
          );
          several += one ? 1 : 0;
        }
        expect(several, greaterThanOrEqualTo(8));

        // Names as one keyboard writes them and as another does.
        several = 0;
        for (final (name, typed) in const [
          ('たろう', 'タロウ'),
          ('ガッツ', 'カ\u3099ッツ'),
          ('김민수', '\u1100\u1175\u11b7\u1106\u1175\u11ab\u1109\u116e'),
          (
            '\u0958\u093e\u0926\u093f\u0930',
            '\u0915\u093c\u093e\u0926\u093f\u0930',
          ),
          ('\u09b0\u09be\u09df', '\u09b0\u09be\u09af\u09bc'),
          ('\u0b95\u0bca', '\u0b95\u0bc6\u0bbe'),
          ('\u0e19\u0e33', '\u0e19\u0e4d\u0e32'),
          ('დავით', 'ᲓᲐᲕᲘᲗ'),
          ('Ґалаґан', 'галаган'),
          ('שלום', 'שָׁלוֹם'),
        ]) {
          await DB.table('spelling_clerks').update({'name': name});
          expect(await found('name', name), isTrue, reason: name);
          expect(
            RateLimiter.storeKey(typed),
            RateLimiter.storeKey(name),
            reason: typed,
          );
          final one = await stored('name', typed);
          expect(await found('name', typed), one, reason: typed);
          several += one ? 1 : 0;
        }
        // `general_ci` knows none of them.
        expect(
          several,
          collation.contains('general') ? 0 : greaterThanOrEqualTo(6),
        );

        for (final typed in ['812345', '0812345', '000812345', '+812345']) {
          expect(await found('phone', typed), isTrue, reason: typed);
        }
        // A number with anything behind it is that number to the database,
        // and so is one that looks like a day with a time.
        for (final typed in [
          '812345abc',
          '812345 1:02',
          '812345 00:00:00',
          '812345t23:59:59.123456789z',
        ]) {
          expect(await stored('phone', typed), isTrue, reason: typed);
          expect(await found('phone', typed), isFalse, reason: typed);
        }
        for (final typed in ['123', '0123', '123.00', '123.0', 123, 123.0]) {
          expect(await found('balance', typed), isTrue, reason: '$typed');
        }
        await DB.table('spelling_clerks').update({'balance': '12.05'});
        for (final typed in ['12.05', '012.05', 12.05]) {
          expect(await found('balance', typed), isTrue, reason: '$typed');
        }
        expect(await found('balance', '12.5'), isFalse);
        expect(await found('phone', 812345), isTrue);
        expect(await found('phone', 812345.0), isTrue);
        expect(await stored('email', 0), isTrue);
        expect(await found('email', 0), isFalse);
        // `false` is 0 to the database and `true` is 1; a flag is one.
        expect(await stored('email', false), isTrue);
        expect(await found('email', false), isFalse);
        expect(await found('email', [false]), isFalse);
        await DB.table('spelling_clerks').update({'name': '1ana'});
        expect(await stored('name', true), isTrue);
        expect(await found('name', true), isFalse);
        await DB.table('spelling_clerks').update({'name': '1'});
        expect(await found('name', true), isTrue);
        await DB.table('spelling_clerks').update({'balance': 1});
        expect(await found('balance', true), isTrue);
        expect(await found('balance', false), isFalse);
        for (final typed in [
          '1990-05-07',
          '1990-5-7',
          '1990/05/07',
          '19900507',
          '1990-05-07 00:00:00',
          '1990-05-07 00:00:00.000000',
          DateTime(1990, 5, 7).toIso8601String(),
          DateTime.utc(1990, 5, 7).toIso8601String(),
          '${DateTime(1990, 5, 7)}',
          '${DateTime.utc(1990, 5, 7)}',
          '1990-05-07T00:00:00+00:00',
          '1990-05-07T00:00',
        ]) {
          expect(await found('born', typed), await stored('born', typed));
          expect(await found('born', typed), isTrue, reason: typed);
        }
        for (final typed in ['90-05-07', '1990^05^07', '1990-05-07T00']) {
          expect(await stored('born', typed), isTrue, reason: typed);
          expect(await found('born', typed), isFalse, reason: typed);
        }
        // MySQL rounds a fraction to six digits and MariaDB cuts it there.
        const typed = '1990-05-07 00:00:00.0000001';
        expect(await stored('born', typed), isTrue);
        expect(await found('born', typed), isFalse);
        expect(await found('born', '1990-05-08'), isFalse);

        final seen = DateTime.utc(1990, 5, 7, 8, 30);
        await DB.table('spelling_clerks').update({
          'seen': '1990-05-07 08:30:00',
        });
        for (final typed in [
          '1990-05-07 08:30:00',
          '1990-05-07T08:30',
          '1990-05-07 8:30',
          seen.toIso8601String(),
          '$seen',
          seen,
        ]) {
          expect(await found('seen', typed), isTrue, reason: '$typed');
        }
        expect(await found('seen', '1990-05-07 08:31:00'), isFalse);
        final later = seen.add(const Duration(milliseconds: 1500));
        await DB.table('spelling_clerks').update({
          'seen': '1990-05-07 08:30:01.5',
        });
        for (final typed in [
          '1990-05-07 08:30:01.500000',
          '1990-05-07 08:30:01.5',
          later.toIso8601String(),
          '$later',
        ]) {
          expect(await found('seen', typed), isTrue, reason: typed);
        }

        // Two whom the database takes for one: the first that it finds is
        // stored otherwise, and is not let in by what the second has.
        await DB.table('spelling_clerks').update({'name': 'ana\u00b2'});
        await DB.table('spelling_clerks').insert({
          'email': 'other@x.io',
          'name': 'ana2',
        });
        if (await DB.table('spelling_clerks').where('name', 'ana2').count() ==
            2) {
          expect(await found('name', 'ana2'), isFalse);
          expect(await found('name', 'ana\u00b2'), isTrue);
        }
      });
    }, skip: url == null ? 'DARAVEL_TEST_MYSQL is not set' : false);
  }
}
