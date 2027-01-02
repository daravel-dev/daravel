import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/validation/rule_plan.dart';
import 'package:test/test.dart';

import 'support/validator_before_133.dart' as before;

/// A map of known texts with `exists`, `unique` or `email` in it goes the
/// short way of `rule_plan.dart` too: the other rules first, then these, in
/// their order. It answers, and asks the database, as the validator of 1.32
/// did: the same queries with the same values, each once.
void main() {
  late Directory base;
  late Application app;

  setUpAll(() async {
    base = Directory.systemTemp.createTempSync('daravel_plan_queries');
    app = Application.configure(basePath: base.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.critical)
        .create();
    await app.boot();
    await app.run(() async {
      for (final table in ['users', 'teams']) {
        await Schema.create(table, (blueprint) {
          blueprint
            ..id()
            ..string('email')
            ..integer('team').nullable();
        });
      }
      await DB.table('users').insert([
        {'id': 1, 'email': 'a@x.io', 'team': 1},
        {'id': 2, 'email': 'b@x.io', 'team': null},
      ]);
      await DB.table('teams').insert({'id': 1, 'email': 'a@x.io', 'team': 2});
    });
  });

  tearDownAll(() async {
    await app.shutdown();
    base.deleteSync(recursive: true);
  });

  Request post(String body) => Request.fake(
    method: 'POST',
    path: '/',
    body: body,
    headers: {'content-type': 'application/json'},
  );

  /// Validates until the texts of [rules] are known.
  Future<void> known(Map<String, Object> rules) async {
    for (var i = 0; i < 2; i++) {
      try {
        await Request.fake().validate(rules);
      } on ValidationException {
        // Only the texts count.
      }
    }
  }

  /// What [validate] gives or throws, and what it asked the database.
  Future<List<Object?>> outcome(
    Future<ValidatedData> Function() validate,
  ) async {
    final (answer, queries) = await App.make<DatabaseManager>().captureQueries(
      () async {
        try {
          final data = (await validate()).toMap();
          return [data, data.keys.toList()];
        } on ValidationException catch (error) {
          return [error.errors, error.errors.keys.toList()];
        }
      },
    );
    return [
      answer,
      for (final query in queries) [query.sql, query.bindings],
    ];
  }

  test(
    'answers and asks as the validator of 1.32',
    () => app.run(() async {
      const parts = [
        'required', 'nullable', 'sometimes', 'bail', 'string', 'integer', //
        'min:2', 'in:1,a@x.io', 'filled', 'email', 'email:strict',
        'exists:users,email', 'exists:users,id', 'unique:users,email',
        'unique:users,email,1', 'unique:users,email,[id]', 'exists:teams,id',
        'unique:users',
        'exists:users,email,team,NULL',
        'unique:teams,id,2,team',
        'exists:users,NULL',
      ];
      const keys = ['email', 'id', 'team'];
      final values = [
        null, '', ' ', 'a@x.io', 'b@x.io', 'c@x.io', 'no mail', '1', 1, 2, 3, //
        true,
        false,
        <Object?>[],
        [1, 2],
        ['a@x.io', 1],
        {'a': 2},
        [<Object?>[]],
      ];
      final random = Random(138);
      T one<T>(List<T> list) => list[random.nextInt(list.length)];
      var planned = 0;
      var passed = 0;
      var asked = 0;
      for (var round = 0; round < 700; round++) {
        final rules = {
          for (var i = random.nextInt(3); i >= 0; i--)
            one(keys): [for (var j = random.nextInt(5); j > 0; j--) one(parts)]
                .join('|'),
        };
        await known(rules);
        if (RulePlan.of(rules) != null) {
          planned++;
        }
        for (var i = 0; i < 6; i++) {
          final body = jsonEncode({
            for (final key in keys)
              if (random.nextInt(5) > 0) key: one(values),
          });
          final got = await outcome(() => post(body).validate(rules));
          expect(
            got,
            await outcome(
              () => before.Validator(
                jsonDecode(body) as Map<String, Object?>,
                rules,
                container: Container.current,
              ).validate(),
            ),
            reason: '$rules of $body',
          );
          asked += got.length - 1;
          if ((got.first! as List<Object?>).first is Map<String, Object?> &&
              (got.first! as List<Object?>).first
                  is! Map<String, List<String>>) {
            passed++;
          }
        }
      }
      expect(planned, greaterThan(600));
      expect(passed, greaterThan(700));
      expect(asked, greaterThan(700));
    }),
    timeout: const Timeout.factor(4),
  );

  test('nothing is asked before the other rules have passed', () {
    return app.run(() async {
      const rules = {
        'id': 'required|exists:users,id',
        'email': 'required|string|unique:users,email',
      };
      await known(rules);
      expect(RulePlan.of(rules), isNotNull);
      // The rules of `email` say no: the validator starts from the first
      // attribute, and asks for it as ever, once.
      expect(await outcome(() => post('{"id":1,"email":7}').validate(rules)), [
        [
          {
            'email': ['The email field must be a string.'],
          },
          ['email'],
        ],
        [
          'SELECT COUNT(*) AS "aggregate" FROM "users" WHERE "id" = ?',
          [1],
        ],
      ]);
      // Both are refused by the database, each asked once.
      final both = await outcome(
        () => post('{"id":9,"email":"a@x.io"}').validate(
          rules,
          messages: {'email.unique': 'No second :attribute'},
          attributes: {'email': 'address'},
        ),
      );
      expect(both.first, [
        {
          'id': ['The selected id is invalid.'],
          'email': ['No second address'],
        },
        ['id', 'email'],
      ]);
      expect(both, hasLength(3));
    });
  });

  test(
    'two requests never see each other\'s',
    () => app.run(() async {
      // The same key and nearly the same text, the locale, the connection.
      const one = {'email': 'required|unique:users,email,1'};
      const other = {'email': 'required|unique:users,email,2'};
      await known(one);
      await known(other);
      const body = '{"email":"a@x.io"}';
      final answers = await Future.wait([
        for (var i = 0; i < 6; i++)
          outcome(() async {
            final request = post(body);
            if (i > 3) {
              request.attributes['locale'] = 'id';
            }
            return request.validate(i.isEven ? one : other);
          }),
      ]);
      for (final (i, answer) in answers.indexed) {
        expect(
          (answer.first! as List<Object?>).first,
          i.isEven
              ? {'email': 'a@x.io'}
              : {
                  'email': [
                    if (i > 3)
                      'email sudah digunakan.'
                    else
                      'The email has already been taken.',
                  ],
                },
          reason: '$i',
        );
      }
      // The connection is that of the scope, not of the first request.
      final manager = Container.current.make<DatabaseManager>();
      final empty = manager.forConnection(
        'empty',
        manager.config.connections.values.first,
      );
      addTearDown(empty.closeAll);
      await empty.statement(
        'create table users (id integer primary key, email text)',
      );
      await Container.current.runScoped('request', (scope) async {
        scope.put<DatabaseManager>(empty);
        expect((await post(body).validate(other)).toMap(), {'email': 'a@x.io'});
      });
      await expectLater(
        post(body).validate(other),
        throwsA(isA<ValidationException>()),
      );
    }),
  );

  test(
    'a form request goes the same way',
    () => app.run(() async {
      const form = _Form();
      for (var i = 0; i < 3; i++) {
        final passed = await outcome(
          () => form.validateRequest(post('{"id":1,"email":"new@x.io"}')),
        );
        expect((passed.first! as List<Object?>).first, {
          'id': 1,
          'email': 'new@x.io',
        });
        expect(passed, hasLength(3));
        final refused = await outcome(
          () => form.validateRequest(post('{"id":9,"email":"b@x.io"}')),
        );
        expect((refused.first! as List<Object?>).first, {
          'id': ['The selected id is invalid.'],
          'email': ['No second address'],
        });
        expect(refused, hasLength(3));
      }
    }),
  );

  test('texts with a value of the request do not pile up', () {
    return app.run(() async {
      for (var id = 0; id < 5000; id++) {
        final rules = {'email': 'unique:users,email,$id'};
        await known(rules);
      }
      expect(RulePlan.kept, lessThanOrEqualTo(RulePlan.mostKept));
      const rules = {'email': 'unique:users,email,1'};
      await known(rules);
      expect(RulePlan.of(rules), isNotNull);
      expect((await post('{"email":"a@x.io"}').validate(rules)).toMap(), {
        'email': 'a@x.io',
      });
    });
  });

  test('what is changed while the database is asked is not in the data', () {
    return app.run(() async {
      const rules = {'id': 'required|exists:users,id', 'tags': 'array'};
      await known(rules);
      final request = post('{"id":1,"tags":[1]}');
      final waiting = request.validate(rules);
      await request.merge({'id': 9});
      expect((await waiting).toMap(), {
        'id': 1,
        'tags': [1],
      });
      await expectLater(
        request.validate(rules),
        throwsA(isA<ValidationException>()),
      );
    });
  });

  test(
    'an error of the database is that of the caller',
    () => app.run(() async {
      const rules = {'id': 'required|exists:nowhere,id'};
      for (var i = 0; i < 3; i++) {
        await expectLater(
          post('{"id":1}').validate(rules),
          throwsA(isA<QueryException>()),
        );
      }
      try {
        await post('{"id":1}').validate(rules);
        fail('There is no such table.');
      } on QueryException catch (_, stack) {
        expect('$stack', contains('rule_plan_queries_test.dart'));
      }
    }),
  );
}

final class _Form extends FormRequest {
  const _Form();
  @override
  Map<String, Object> rules(Request request) => {
    'id': 'required|exists:users,id',
    'email': 'required|email|unique:users',
  };
  @override
  Map<String, String> messages() => const {'unique': 'No second :attribute'};
  @override
  Map<String, String> attributes() => const {'email': 'address'};
}
