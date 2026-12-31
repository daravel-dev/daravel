import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `Schema.create` on MySQL and MariaDB, where every statement is committed
/// on its own.
void main() {
  for (final dialect in [SqlDialect.mysql, SqlDialect.mariadb]) {
    group(dialect.name, () {
      test('makes a table with its indexes in one statement', () async {
        final server = _Server(dialect);
        await SchemaBuilder(server).create('users', (t) {
          t.id();
          t.string('email').unique();
          t.string('city').index();
          t.string('code');
          t.unique(['city', 'code'], name: 'city_code');
        });
        expect(server.statements, [
          'CREATE TABLE `users` (`id` BIGINT UNSIGNED NOT NULL AUTO_INCREMENT '
              'PRIMARY KEY, `email` VARCHAR(255) NOT NULL, '
              '`city` VARCHAR(255) NOT NULL, `code` VARCHAR(255) NOT NULL, '
              'INDEX `users_city_index` (`city`), '
              'UNIQUE INDEX `users_email_unique` (`email`), '
              'UNIQUE INDEX `city_code` (`city`, `code`)) '
              'DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci',
        ]);
      });

      test('a migration that ends after any statement and runs again leaves '
          'the unique index', () async {
        for (var end = 1; end < 5; end++) {
          final server = _Server(dialect)..endsAfter = end;
          Future<void> up() =>
              SchemaBuilder(server).createIfNotExists('users', (t) {
                t.id();
                t.string('email').unique();
              });
          try {
            await up();
          } on StateError {
            server.endsAfter = null;
            await up();
          }
          expect(
            server.statements.where((s) => s.contains('users_email_unique')),
            hasLength(1),
            reason: 'ended after $end',
          );
        }
      });
    });
  }
}

/// A server that keeps the statements it gets, knows the table once it was
/// made, and is gone [endsAfter] that many statements.
final class _Server implements QueryExecutor {
  _Server(this.dialect);

  final statements = <String>[];
  int? endsAfter;

  @override
  final SqlDialect dialect;

  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const [],
  ]) async => [
    if (statements.any((s) => s.startsWith('CREATE TABLE'))) {'name': 'users'},
  ];

  @override
  Future<int> execute(String sql, [List<Object?> bindings = const []]) async {
    if (statements.length == endsAfter) {
      throw StateError('gone');
    }
    statements.add(sql);
    return 0;
  }

  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const [],
  ]) => throw UnimplementedError();
}
