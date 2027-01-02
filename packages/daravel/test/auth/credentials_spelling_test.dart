import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final class Clerk extends Model with AuthenticatableModel {
  static final ModelDefinition<Clerk> definition = ModelDefinition<Clerk>(
    table: 'clerks',
    factory: Clerk.new,
    timestamps: false,
    fillable: ['email', 'phone', 'active', 'password'],
  );

  @override
  ModelDefinition<Clerk> get modelDefinition => Clerk.definition;
}

/// A member of a company, who is read together with it.
final class Member extends Model with AuthenticatableModel {
  static final ModelDefinition<Member> definition = ModelDefinition<Member>(
    table: 'members',
    factory: Member.new,
    timestamps: false,
    globalScopes: [
      (query) => query
          .join('companies', 'companies.id', '=', 'members.company_id')
          .select([
            'members.*',
            'members.nick as name',
            'companies.code as place',
          ])
          .orderBy('place'),
    ],
  );

  @override
  ModelDefinition<Member> get modelDefinition => Member.definition;
}

/// Whose rows give another column the name that is asked for.
final class Renamed extends Model with AuthenticatableModel {
  static final ModelDefinition<Renamed> definition = ModelDefinition<Renamed>(
    table: 'members',
    factory: Renamed.new,
    timestamps: false,
    globalScopes: [
      (query) => query.select(['members.*', 'members.nick as name']),
    ],
  );

  @override
  ModelDefinition<Renamed> get modelDefinition => Renamed.definition;
}

/// Whose rows give the number that is asked for the text of another column.
final class Mistaken extends Model with AuthenticatableModel {
  static final ModelDefinition<Mistaken> definition = ModelDefinition<Mistaken>(
    table: 'members',
    factory: Mistaken.new,
    timestamps: false,
    globalScopes: [
      (query) => query.select(['members.id', 'members.nick as company_id']),
    ],
  );

  @override
  ModelDefinition<Mistaken> get modelDefinition => Mistaken.definition;
}

/// As [Mistaken], in a way of writing it that only the database reads.
final class Unseen extends Model with AuthenticatableModel {
  static final ModelDefinition<Unseen> definition = ModelDefinition<Unseen>(
    table: 'members',
    factory: Unseen.new,
    timestamps: false,
    globalScopes: [
      (query) =>
          query.select(['members.*']).selectRaw("members.nick 'company_id'"),
    ],
  );

  @override
  ModelDefinition<Unseen> get modelDefinition => Unseen.definition;
}

/// A database finds a user by more texts than the one that is stored. A
/// limiter counts by the text that came, in its plain spelling: a user is
/// found by the spellings that count as one, and by no others.
void main() {
  late Application app;
  final provider = ModelUserProvider<Clerk>(Clerk.definition);

  setUp(() async {
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.emergency)
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    await app.run(() async {
      await DB.statement(
        'CREATE TABLE clerks (id INTEGER PRIMARY KEY, '
        'email TEXT COLLATE NOCASE, phone INTEGER, active INTEGER, '
        'password TEXT)',
      );
      await Clerk.definition.query().create({
        'email': 'ana@x.io',
        'phone': 812345,
        'active': 1,
        'password': 'x',
      });
    });
  });

  Future<bool> finds(Map<String, Object?> credentials) => app.run(
    () async => await provider.retrieveByCredentials(credentials) != null,
  );

  test('by a text in another case', () async {
    expect(await finds({'email': 'ana@x.io'}), isTrue);
    expect(await finds({'email': 'ANA@X.io'}), isTrue);
    expect(await finds({'email': 'bo@x.io'}), isFalse);
    expect(await finds({'clerks.email': 'Ana@x.io'}), isTrue);
    expect(
      await finds({
        'email': ['bo@x.io', 'Ana@x.io'],
      }),
      isTrue,
    );
  });

  test('by a number, and its text with the zeros or the plus that a number '
      'does not keep', () async {
    for (final phone in <Object>[
      812345,
      812345.0,
      '812345',
      '0812345',
      '000812345',
      '+812345',
      '+0812345',
      ' 812345 ',
    ]) {
      expect(await finds({'phone': phone}), isTrue, reason: '$phone');
      if (phone is String) {
        expect(
          RateLimiter.storeKey('login:$phone|::1'),
          RateLimiter.storeKey('login:812345|::1'),
          reason: phone,
        );
      }
    }
  });

  test('by no other text that is the same number to the database', () async {
    for (final phone in ['812345.0', '8.12345e5']) {
      expect(
        await app.run(() => DB.table('clerks').where('phone', phone).count()),
        1,
        reason: '$phone: what the database says',
      );
      expect(await finds({'phone': phone}), isFalse, reason: phone);
    }
  });

  group('with a column that the row of the user does not show', () {
    final members = ModelUserProvider<Member>(Member.definition);

    setUp(
      () => app.run(() async {
        await DB.statement(
          'CREATE TABLE companies (id INTEGER PRIMARY KEY, '
          'name TEXT COLLATE NOCASE, code TEXT COLLATE NOCASE, size INTEGER)',
        );
        await DB.statement(
          'CREATE TABLE members (id INTEGER PRIMARY KEY, company_id INTEGER, '
          'name TEXT COLLATE NOCASE, nick TEXT, meta TEXT, password TEXT)',
        );
        await DB.table('companies').insert([
          {'id': 7, 'name': 'Acme', 'code': 'AC', 'size': 40},
          {'id': 8, 'name': 'Other', 'code': 'OT', 'size': 50},
        ]);
        await DB.table('members').insert({
          'id': 1,
          'company_id': 7,
          'name': 'Ana',
          'nick': 'Annie',
          'meta': '{"phone": 812, "pin": "a1"}',
          'password': 'x',
        });
      }),
    );

    Future<bool> found(Map<String, Object?> credentials) => app.run(
      () async => await members.retrieveByCredentials(credentials) != null,
    );

    test('one of a joined table, whether the user has one of that name or '
        'not', () async {
      for (final name in ['Acme', 'acme', ' ACME']) {
        expect(
          await found({'members.name': 'ana', 'companies.name': name}),
          name != ' ACME',
          reason: name,
        );
      }
      expect(await found({'companies.id': 7}), isTrue);
      expect(await found({'companies.id': '07'}), isTrue);
      expect(await found({'companies.code': 'ac'}), isTrue);
      expect(await found({'companies.name': 'other'}), isFalse);
      expect(
        await found({
          'companies.name': ['Other', 'Acme'],
        }),
        isTrue,
      );
    });

    test('one that the query selects under another name', () async {
      expect(await found({'members.name': 'Ana'}), isTrue);
      expect(await found({'members.name': 'Annie'}), isFalse);
      final renamed = ModelUserProvider<Renamed>(Renamed.definition);
      await app.run(() async {
        expect(await renamed.retrieveByCredentials({'name': 'ana'}), isNotNull);
        expect(await renamed.retrieveByCredentials({'name': 'Annie'}), isNull);
      });
    });

    test('one whose name the rows have for another, which holds just what was '
        'typed', () async {
      final mistaken = ModelUserProvider<Mistaken>(Mistaken.definition);
      await app.run(() async {
        await DB.table('members').update({'nick': '7.0'});
        expect(
          await mistaken.retrieveByCredentials({'company_id': 7}),
          isNotNull,
        );
        expect(
          await mistaken.retrieveByCredentials({'company_id': '7.0'}),
          isNull,
        );
        final unseen = ModelUserProvider<Unseen>(Unseen.definition);
        expect(
          await unseen.retrieveByCredentials({'company_id': 7}),
          isNotNull,
        );
        expect(
          await unseen.retrieveByCredentials({'company_id': '7.0'}),
          isNull,
        );
      });
    });

    test('a value inside of a JSON column', () async {
      expect(await found({'meta->pin': 'a1'}), isTrue);
      expect(await found({'meta->phone': 812}), isTrue);
      expect(await found({'meta->pin': 'a2'}), isFalse);
    });

    test('and by no other text there that the database takes for it', () async {
      for (final (column, value, same) in const [
        ('id', '07', '7.0'),
        ('size', '040', '40.0'),
      ]) {
        expect(
          await app.run(
            () => DB.table('companies').where(column, same).count(),
          ),
          1,
          reason: 'what the database says',
        );
        expect(await found({'companies.$column': value}), isTrue);
        expect(await found({'companies.$column': same}), isFalse);
      }
    });
  });

  test('a user is asked for once, and twice only when the row does not '
      'show the credential', () async {
    final statements = <String>[];
    Future<int> count(Map<String, Object?> credentials) => app.run(() async {
      statements.clear();
      final stop = DB.listen((query) => statements.add(query.sql));
      await provider.retrieveByCredentials(credentials);
      stop();
      return statements.length;
    });
    expect(await count({'email': 'ANA@x.io', 'active': true}), 1);
    expect(await count({'clerks.email': 'ana@x.io', 'phone': '0812345'}), 1);
    expect(await count({'email': 'bo@x.io'}), 1);
    expect(await count({'phone': '812345.0'}), 2);
  });

  test('with a value that is no text, as the database compares it', () async {
    expect(await finds({'email': 'ana@x.io', 'active': true}), isTrue);
    expect(await finds({'email': 'ana@x.io', 'active': '1'}), isTrue);
    expect(await finds({'email': 'ana@x.io', 'active': false}), isFalse);
  });
}
