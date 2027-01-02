import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../database/support/test_databases.dart';

final class Member extends Model with AuthenticatableModel {
  static final ModelDefinition<Member> definition = ModelDefinition<Member>(
    table: 'members',
    factory: Member.new,
  );

  @override
  ModelDefinition<Member> get modelDefinition => Member.definition;
}

/// A driver of [dialect] that keeps what it is asked and finds nothing.
final class _Asked implements DatabaseDriver {
  _Asked(this.dialect);

  final List<String> sql = [];

  @override
  final SqlDialect dialect;
  @override
  String get name => dialect.name;
  @override
  bool get isConnected => true;
  @override
  Future<void> connect() async {}
  @override
  Future<void> close() async {}

  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const [],
  ]) async {
    this.sql.add(sql);
    return const [];
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// The row of a token is asked for on every request, by a statement that
/// `TokenGuard` keeps. What it finds is the row as it is at that moment.
void main() {
  forEachDatabase((open) {
    late DatabaseManager db;
    late TokenGuard<Member> guard;

    setUp(() async {
      db = open();
      await freshSchema(db, const ['personal_access_tokens']);
      await const CreatePersonalAccessTokensTable().up(
        SchemaBuilder(await db.executor()),
      );
      guard = TokenGuard<Member>(
        name: 'token',
        provider: ModelUserProvider<Member>(Member.definition),
        db: db,
      );
    });

    Future<String> issue(int id, String name) async =>
        (await guard.issue(Member()..setAttr('id', id), name)).plainTextToken;

    test('each token finds its own row', () async {
      final tokens = [for (var i = 1; i <= 3; i++) await issue(i, 'token $i')];
      for (var turn = 0; turn < 2; turn++) {
        for (final (index, token) in tokens.indexed) {
          final found = (await guard.findToken(token))!;
          expect(found.name, 'token ${index + 1}');
          expect('${found.tokenableId}', '${index + 1}');
        }
        // The id of one with the secret of another is neither.
        final [first, second, _] = tokens;
        expect(
          await guard.findToken(
            '${first.split('|').first}|${second.split('|').last}',
          ),
          isNull,
        );
      }
    });

    test('a token changed, revoked or expired is so at once', () async {
      final token = await issue(1, 'phone');
      final row = db
          .table('personal_access_tokens')
          .where('id', int.parse(token.split('|').first));
      expect((await guard.findToken(token))!.abilities, ['*']);

      await row.clone().update({'abilities': '["read"]'});
      expect((await guard.findToken(token))!.abilities, ['read']);

      await row.clone().update({'expires_at': DateTime.utc(2020)});
      expect((await guard.findToken(token))!.isExpired(), isTrue);

      await row.clone().delete();
      expect(await guard.findToken(token), isNull);
    });

    test('a transaction finds the token it has written', () async {
      final kept = await issue(1, 'kept');
      expect(await guard.findToken(kept), isNotNull);
      late String undone;
      final rollback = StateError('rolled back');
      await expectLater(
        db.transaction(() async {
          undone = await issue(2, 'undone');
          expect((await guard.findToken(undone))!.name, 'undone');
          await db
              .table('personal_access_tokens')
              .where('name', 'kept')
              .delete();
          expect(await guard.findToken(kept), isNull);
          throw rollback;
        }),
        throwsA(same(rollback)),
      );
      expect(await guard.findToken(undone), isNull);
      expect(await guard.findToken(kept), isNotNull);
    });

    test('its id has as many digits as the column takes', () async {
      final [id, secret] = (await issue(1, 'the last')).split('|');
      const last = 9223372036854775807;
      await db
          .table('personal_access_tokens')
          .where('id', int.parse(id))
          .update({'id': last});
      expect((await guard.findToken('$last|$secret'))!.name, 'the last');
    });

    test('it is asked for by its key alone', () async {
      final token = await issue(1, 'phone');
      final asked = <QueryExecuted>[];
      db.listen(asked.add);
      for (var i = 0; i < 3; i++) {
        await guard.findToken(token);
      }
      expect(asked, hasLength(3));
      for (final query in asked) {
        // A bound limit has SQLite plan the statement twice, each time.
        expect(query.sql.toLowerCase(), isNot(contains('limit')));
        expect(query.bindings, [int.parse(token.split('|').first)]);
      }
    });
  });

  test('a guard whose application changes the connection asks each in its own '
      'SQL', () async {
    final mysql = _Asked(SqlDialect.mysql);
    final postgres = _Asked(SqlDialect.postgres);
    final guard = TokenGuard<Member>(
      name: 'token',
      provider: ModelUserProvider<Member>(Member.definition),
    );
    for (final driver in [mysql, postgres, mysql, postgres]) {
      final db = DatabaseManager(
        DatabaseConfig(
          defaultConnection: 'main',
          connections: {
            'main': ConnectionConfig(driver: driver.name, database: 'x'),
          },
        ),
        drivers: {driver.name: (name, connection) => driver},
      );
      final container = Container()..instance<DatabaseManager>(db);
      await container.runScoped('request', (_) => guard.findToken('7|secret'));
    }
    expect(mysql.sql, hasLength(2));
    expect(mysql.sql.toSet().single, contains('`personal_access_tokens`'));
    expect(postgres.sql, hasLength(2));
    expect(postgres.sql.toSet().single, contains('"personal_access_tokens"'));
  });
}
