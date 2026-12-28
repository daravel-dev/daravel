import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// What `.returns()` and the rules say about a field is what the generated
/// client has: a `null` inside a list, an answer that may be `null`, two
/// models that share a title, a schema named by `$ref`, and fields whose names
/// a Dart class cannot have as they are.
void main() {
  const integerOrNull = {
    'type': ['integer', 'null'],
  };
  const tag = {
    'type': 'object',
    'title': 'Tag',
    'properties': {
      'name': {'type': 'string'},
    },
    'required': ['name'],
  };
  const report = {
    'type': 'object',
    'properties': {
      'scores': {'type': 'array', 'items': integerOrNull},
      'grid': {
        'type': 'array',
        'items': {'type': 'array', 'items': integerOrNull},
      },
      'days': {
        'type': ['array', 'null'],
        'items': {
          'type': ['string', 'null'],
          'format': 'date-time',
        },
      },
      'tags': {
        'type': 'array',
        'items': {
          'anyOf': [
            tag,
            {'type': 'null'},
          ],
        },
      },
      'parent': {
        'anyOf': [
          {r'$ref': '#/components/schemas/Report'},
          {'type': 'null'},
        ],
      },
      'owner': {r'$ref': '#/components/schemas/Nobody'},
      'first_name': {'type': 'string'},
      'firstName': {'type': 'string'},
      'to_json': {'type': 'string'},
      'to_string': {'type': 'string'},
      'hash_code': {'type': 'string'},
      'runtime_type': {'type': 'string'},
    },
    'required': ['scores', 'grid', 'tags', 'first_name', 'to_json'],
  };

  late GeneratedClient client;
  late String models, inputs, api;

  setUpAll(() async {
    Future<Response> nothing(Request _) async => Response.json(const {});
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withRouting(
          api: (r) {
            r
                .get('/report', nothing)
                .name('reports.show')
                .returns(report, name: 'Report');
            r.get('/latest', nothing).name('reports.latest').returns({
              ...report,
              'type': ['object', 'null'],
            }, name: 'Report');
            r
                .get('/scores', nothing)
                .name('reports.scores')
                .returns(integerOrNull, name: 'Score', shape: .collection);
            r.get('/tag', nothing).name('tags.show').returns(const {
              'type': 'object',
              'title': 'Tag',
              'properties': {
                'name': {'type': 'string', 'description': 'As it is shown.'},
                'uses': {'type': 'integer'},
              },
              'required': ['name', 'uses'],
            });
            r.get('/tag/plain', nothing).name('tags.plain').returns({
              ...tag,
              'description': 'The same class.',
            });
            r.post('/reports', nothing).name('reports.store').rules({
              'scores': 'required|array',
              'scores.*': 'nullable|integer',
              'rules': 'required|string',
              'files': 'required|string',
              'avatar': 'required|file',
            });
            r.post('/notes', nothing).name('notes.store').rules({
              'files': 'required|string',
            });
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    client = generateClient(
      routesUnder(app.router.routes, '/api'),
      packageName: 'types_client',
      baseUrl: 'http://127.0.0.1:8000',
      states: clientStates.toSet(),
    );
    String file(String end) => client.files.entries
        .firstWhere((entry) => entry.key.endsWith(end))
        .value;
    models = file('models.dart');
    inputs = file('inputs.dart');
    api = file('api.dart');
  });

  test('a list whose elements may be null', () {
    expect(models, contains('final List<int?> scores;'));
    expect(models, contains('final List<List<int?>> grid;'));
    expect(models, contains('final List<DateTime?>? days;'));
    expect(models, contains('final List<Tag?> tags;'));
    expect(inputs, contains('final List<int?> scores;'));
    expect(api, contains('Future<List<int?>> scores('));
  });

  test('an answer that may be null', () {
    expect(api, contains('Future<Report?> latest('));
    expect(api, contains('Future<Report> show('));
  });

  test('two models of one title are two classes, the same one is one', () {
    expect('final class Tag {'.allMatches(models), hasLength(1));
    expect('final class Tag2 {'.allMatches(models), hasLength(1));
    expect(models, isNot(contains('class Tag3')));
    expect(models, contains('final int uses;'));
    expect(api, contains('Future<Tag> plain('));
    expect(api, contains('Future<Tag2> show('));
    expect(client.notes, contains(contains('Tag2')));
  });

  test(r'a $ref is the model of that name, or what is not known', () {
    expect(models, contains('final Report? parent;'));
    expect(models, contains('final Object? owner;'));
  });

  test('names that a class cannot have', () {
    for (final name in [
      ...['firstName', 'firstName2', 'toJsonValue', 'toStringValue'],
      ...['hashCodeValue', 'runtimeTypeValue'],
    ]) {
      expect(models, matches(RegExp('final String\\?? $name;')), reason: name);
    }
    expect(inputs, contains('final String rulesValue;'));
    expect(inputs, contains('final String filesValue;'));
    expect(inputs, contains("'rules': rulesValue"));
    // Where nothing is in its way it stays.
    expect(inputs, contains('final String files;'));
  });

  test('it analyzes clean, and reads and writes such JSON', () async {
    final dir = await Directory.systemTemp.createTemp('client_types_');
    addTearDown(() async {
      try {
        await dir.delete(recursive: true);
      } on FileSystemException {
        // Windows may still hold a file.
      }
    });
    await writeClient(client, dir.path);
    final program = File(p.join(dir.path, 'bin', 'read.dart'));
    await program.create(recursive: true);
    await program.writeAsString(r'''
import 'dart:convert';

import 'package:types_client/types_client.dart';

void main(List<String> args) {
  final report = Report.fromJson(jsonDecode(args.single));
  print(jsonEncode(report.toJson()));
}
''');
    Future<String> dart(List<String> args) async {
      final result = await Process.run(
        Platform.resolvedExecutable,
        args,
        workingDirectory: dir.path,
      );
      expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
      return '${result.stdout}';
    }

    await dart(['pub', 'get']);
    await dart(['analyze', '--fatal-infos']);
    final json = {
      'scores': [1, null, 3],
      'grid': [
        [null, 2],
        <int>[],
      ],
      'days': [null, '2026-12-28T00:00:00.000Z'],
      'tags': [
        null,
        {'name': 'a'},
      ],
      'parent': {
        'scores': [null],
        'grid': <Object?>[],
        'days': null,
        'tags': <Object?>[],
        'parent': null,
        'owner': null,
        'first_name': 'P',
        'firstName': null,
        'to_json': '',
        'to_string': null,
        'hash_code': null,
        'runtime_type': null,
      },
      'owner': {'any': 'thing'},
      'first_name': 'A',
      'firstName': 'B',
      'to_json': 'c',
      'to_string': 'd',
      'hash_code': 'e',
      'runtime_type': 'f',
    };
    final out = await dart(['run', 'bin/read.dart', jsonEncode(json)]);
    expect(jsonDecode(const LineSplitter().convert(out).last), json);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a schema that names itself', () async {
    Future<Response> nothing(Request _) async => Response.json(const {});
    const user = {r'$ref': '#/components/schemas/User'};
    const other = {r'$ref': '#/components/schemas/Other'};
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withRouting(
          api: (r) {
            // Before the route that says what a User is.
            r.get('/me', nothing).name('me').returns(user, name: 'User');
            r.get('/user', nothing).name('users.show').returns(const {
              'type': 'object',
              'properties': {
                'id': {'type': 'integer'},
                'friends': {'type': 'array', 'items': user},
              },
              'required': ['id', 'friends'],
            }, name: 'User');
            r.get('/tree', nothing).name('tree').returns(const {
              'type': 'array',
              'items': {r'$ref': '#/components/schemas/Tree'},
            }, name: 'Tree');
            r.get('/one', nothing).name('one').returns(other, name: 'One');
            r.get('/other', nothing).name('other').returns(const {
              r'$ref': '#/components/schemas/One',
            }, name: 'Other');
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    final files = generateClient(
      routesUnder(app.router.routes, '/api'),
      packageName: 'names_client',
      baseUrl: 'http://127.0.0.1:8000',
    ).files.values.join('\n');
    expect(files, contains('Future<User> me('));
    expect(files, contains('Future<User> show('));
    expect(files, contains('final List<User> friends;'));
    expect(files, isNot(contains('class User2')));
    expect(files, matches(RegExp(r'Future<List<.*Object\?>+ tree\(')));
    expect(files, contains('Future<Object?> one('));
  });

  /// The client of routes that return [schemas], one each; a schema with a
  /// name beside it is returned under that `name:`.
  Future<(String, List<String>)> clientOf(
    List<(Map<String, Object?>, String?)> schemas,
  ) async {
    Future<Response> nothing(Request _) async => Response.json(const {});
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withRouting(
          api: (r) {
            for (final (i, (schema, name)) in schemas.indexed) {
              r.get('/r$i', nothing).name('r$i').returns(schema, name: name);
            }
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    final client = generateClient(
      routesUnder(app.router.routes, '/api'),
      packageName: 'some_client',
      baseUrl: 'http://127.0.0.1:8000',
    );
    return (
      '${client.files['lib/src/models.dart']}\n'
          '${client.files['lib/src/api.dart']}',
      client.notes,
    );
  }

  group(r'a $ref to a model known by its title', () {
    const ref = {r'$ref': '#/components/schemas/User'};
    const team = {
      'type': 'object',
      'properties': {
        'owner': ref,
        'members': {'type': 'array', 'items': ref},
      },
      'required': ['owner', 'members'],
    };
    const user = {
      'type': 'object',
      'title': 'User',
      'properties': {
        'id': {'type': 'integer'},
        'boss': {
          'anyOf': [
            ref,
            {'type': 'null'},
          ],
        },
      },
      'required': ['id', 'boss'],
    };

    test('is that class, before and after the route that has it', () async {
      for (final schemas in [
        [(user, null), (team, 'Team')],
        [(team, 'Team'), (user, null)],
      ]) {
        final (files, notes) = await clientOf(schemas);
        expect(files, contains('final User owner;'));
        expect(files, contains('final List<User> members;'));
        expect(files, contains('final User? boss;'));
        expect('final class User {'.allMatches(files), hasLength(1));
        expect(files, isNot(contains('class User2')));
        expect(notes, isEmpty);
      }
    });

    test('is that class where the schema is inside another one', () async {
      final (files, notes) = await clientOf([
        (team, 'Team'),
        (
          const {
            'type': 'object',
            'properties': {
              'users': {
                'type': 'array',
                'items': {
                  'oneOf': [
                    user,
                    {'type': 'null'},
                  ],
                },
              },
            },
          },
          'Page',
        ),
      ]);
      expect(files, contains('final User owner;'));
      expect(files, contains('final List<User?>? users;'));
      expect(notes, isEmpty);
    });

    test('is the model of that name first', () async {
      final (files, _) = await clientOf([
        (user, null),
        (team, 'Team'),
        (
          const {
            'type': 'object',
            'title': 'Account',
            'properties': {
              'iban': {'type': 'string'},
            },
          },
          'User',
        ),
      ]);
      expect(files, contains('final Account owner;'));
    });

    test('is not known without one, and one note says so', () async {
      final (files, notes) = await clientOf([
        (team, 'Team'),
        // No class is made of these.
        (const {'type': 'object', 'title': 'User'}, null),
        (const {'type': 'string', 'title': 'User'}, null),
      ]);
      expect(files, contains('final Object? owner;'));
      expect(files, contains('final List<Object?> members;'));
      expect(notes, [
        r'User: a `$ref` names it, but no route returns a model with that '
            '`name:` or `title`; it is `Object?`',
      ]);
    });
  });

  group('two objects of one title', () {
    Map<String, Object?> tag(
      Map<String, Object?> properties, {
      List<String> required = const [],
    }) => {
      'type': 'object',
      'title': 'Tag',
      'properties': properties,
      'required': required,
    };
    const text = {'type': 'string'};
    const user = {r'$ref': '#/components/schemas/User'};
    Map<String, Object?> userWith(Map<String, Object?> more) => {
      'type': 'object',
      'title': 'User',
      'properties': {
        'name': {...text, ...more},
        'friends': {'type': 'array', 'items': user},
      },
    };

    Future<int> classes(Map<String, Object?> a, Map<String, Object?> b) async {
      final (files, notes) = await clientOf([(a, null), (b, null)]);
      final count = RegExp(
        r'^final class Tag\d* \{',
        multiLine: true,
      ).allMatches(files).length;
      expect(notes, hasLength(count - 1));
      return count;
    }

    test('are one class where Dart sees no difference', () async {
      for (final (why, a, b) in [
        (
          'what describes or limits a member',
          tag({'email': text}, required: ['email']),
          tag(
            {
              'email': {
                ...text,
                'format': 'email',
                'maxLength': 9,
                'description': 'Where to write to.',
                'example': 'a@b.c',
                'title': 'Email',
              },
            },
            required: ['email', 'gone'],
          ),
        ),
        (
          'a day or a moment, both DateTime',
          tag({
            'at': {...text, 'format': 'date'},
          }),
          tag({
            'at': {...text, 'format': 'date-time'},
          }),
        ),
        (
          'how it is said that a member may be null',
          tag(
            {
              'a': {
                'type': ['string', 'null'],
              },
            },
            required: ['a'],
          ),
          tag(
            {
              'a': {
                'anyOf': [
                  {'type': 'null'},
                  text,
                ],
              },
            },
            required: ['a'],
          ),
        ),
        (
          'inside lists and objects',
          tag({
            'list': {
              'type': 'array',
              'items': {
                'type': 'object',
                'properties': {'a': text},
              },
            },
          }),
          tag({
            'list': {
              'type': 'array',
              'maxItems': 3,
              'items': {
                'type': 'object',
                'description': 'One of them.',
                'properties': {
                  'a': {...text, 'format': 'uuid'},
                },
              },
            },
          }),
        ),
        (
          'a model by its name or written out, one that names itself',
          tag({'by': user}),
          tag({
            'by': userWith({'format': 'email'}),
          }),
        ),
      ]) {
        expect(await classes(a, b), 1, reason: why);
        expect(await classes(b, a), 1, reason: why);
      }
    });

    test('are two where it does', () async {
      for (final (why, a, b) in [
        (
          'a member may be missing',
          tag({'email': text}, required: ['email']),
          tag({'email': text}),
        ),
        (
          'a member may be null',
          tag({'a': text}, required: ['a']),
          tag(
            {
              'a': {
                'type': ['string', 'null'],
              },
            },
            required: ['a'],
          ),
        ),
        ('another member', tag({'a': text}), tag({'a': text, 'b': text})),
        (
          'a DateTime',
          tag({'a': text}),
          tag({
            'a': {...text, 'format': 'date-time'},
          }),
        ),
        (
          'null inside a list',
          tag({
            'a': {'type': 'array', 'items': text},
          }),
          tag({
            'a': {
              'type': 'array',
              'items': {
                'type': ['string', 'null'],
              },
            },
          }),
        ),
        (
          'a member of a member',
          tag({
            'a': {
              'type': 'object',
              'properties': {'b': text},
            },
          }),
          tag({
            'a': {
              'type': 'object',
              'properties': {'c': text},
            },
          }),
        ),
        (
          'the class of a member',
          tag({
            'a': {
              'type': 'object',
              'title': 'One',
              'properties': {'b': text},
            },
          }),
          tag({
            'a': {
              'type': 'object',
              'title': 'Other',
              'properties': {'b': text},
            },
          }),
        ),
        (
          'which key has which name',
          tag({'first_name': text, 'firstName': text}),
          tag({'firstName': text, 'first_name': text}),
        ),
      ]) {
        expect(await classes(a, b), 2, reason: why);
      }
    });
  });
}
