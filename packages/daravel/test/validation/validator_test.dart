import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

Future<Map<String, List<String>>> errorsOf(
  Map<String, Object?> data,
  Map<String, Object> rules, {
  String locale = 'en',
  Map<String, String> messages = const {},
  Map<String, String> attributes = const {},
}) => Validator(
  data,
  rules,
  locale: locale,
  messages: messages,
  attributes: attributes,
).run();

void main() {
  numericSizeTests();
  group('accepted and declined', () {
    test('accepted takes what Laravel takes, strictly', () async {
      for (final value in <Object?>['yes', 'on', '1', 1, true, 'true']) {
        expect(await errorsOf({'tos': value}, {'tos': 'accepted'}), isEmpty);
      }
      for (final value in <Object?>[
        'no',
        'Yes',
        '0',
        0,
        2,
        1.0,
        false,
        '',
        null,
        <Object?>[],
      ]) {
        expect(await errorsOf({'tos': value}, {'tos': 'accepted'}), {
          'tos': ['The tos field must be accepted.'],
        }, reason: '$value');
      }
    });

    test('declined takes what Laravel takes, strictly', () async {
      for (final value in <Object?>['no', 'off', '0', 0, false, 'false']) {
        expect(await errorsOf({'ads': value}, {'ads': 'declined'}), isEmpty);
      }
      for (final value in <Object?>['yes', 1, true, 0.0, '']) {
        expect(await errorsOf({'ads': value}, {'ads': 'declined'}), {
          'ads': ['The ads field must be declined.'],
        }, reason: '$value');
      }
    });

    test('a missing attribute fails, and stops its other rules', () async {
      expect(await errorsOf({}, {'tos': 'accepted|string'}), {
        'tos': ['The tos field must be accepted.'],
      });
    });

    test('the conditional rules apply only for the listed values', () async {
      const rules = {'tos': 'accepted_if:user_type,admin,owner'};
      expect(await errorsOf({'user_type': 'guest'}, rules), isEmpty);
      expect(await errorsOf({}, rules), isEmpty);
      expect(
        await errorsOf({'user_type': 'owner', 'tos': 'yes'}, rules),
        isEmpty,
      );
      // :value is the input, not the first listed value.
      expect(await errorsOf({'user_type': 'owner'}, rules), {
        'tos': ['The tos field must be accepted when user type is owner.'],
      });
      expect(
        await errorsOf(
          {'paid': true, 'refund': 'yes'},
          {'refund': 'declined_if:paid,true'},
        ),
        {
          'refund': ['The refund field must be declined when paid is true.'],
        },
      );
      expect(await errorsOf({'tos': 'no'}, {'tos': 'accepted_if:other,null'}), {
        'tos': ['The tos field must be accepted when other is empty.'],
      });
    });

    test('a boolean other compares as a boolean', () async {
      const rules = {'paid': 'boolean', 'tos': 'accepted_if:paid,true'};
      for (final paid in <Object?>[true, 1, '1', 'true']) {
        expect(await errorsOf({'paid': paid}, rules), {
          'tos': ['The tos field must be accepted when paid is $paid.'],
        }, reason: '$paid');
      }
      for (final paid in <Object?>[false, 0, '0', 'false']) {
        expect(await errorsOf({'paid': paid}, rules), isEmpty);
      }
      expect(
        await errorsOf({'paid': '1'}, {'tos': 'accepted_if:paid,true'}),
        isEmpty,
        reason: 'no boolean rule: the strings differ',
      );
    });

    test(':other uses the custom attribute name', () async {
      expect(
        await errorsOf(
          {'user_type': 'owner'},
          {'tos': 'accepted_if:user_type,owner'},
          attributes: {'user_type': 'account kind'},
        ),
        {
          'tos': ['The tos field must be accepted when account kind is owner.'],
        },
      );
    });

    test('Rules factories and the Indonesian messages', () async {
      expect(
        await errorsOf(
          {'a': 'no'},
          {
            'a': [Rules.accepted()],
          },
          locale: 'id',
        ),
        {
          'a': ['Kolom a harus diterima.'],
        },
      );
      expect(
        await errorsOf(
          {'a': 'yes', 'b': 'x'},
          {
            'a': [
              Rules.declinedIf('b', ['x']),
            ],
          },
          locale: 'id',
        ),
        {
          'a': ['Kolom a harus ditolak bila b bernilai x.'],
        },
      );
    });
  });

  group('presence semantics', () {
    test('required, nullable, sometimes, bail and empty strings', () async {
      final errors = await errorsOf(
        {
          'a': '',
          'b': null,
          'c': ' ',
          'd': [],
          'f': 'x',
          'g': null,
          'h': 'abc',
        },
        {
          'a': 'required',
          'b': 'required',
          'c': 'required',
          'd': 'required',
          'e': 'required',
          'f': 'sometimes|email',
          'missing': 'sometimes|required',
          'g': 'nullable|email',
          'h': 'bail|email|min:10',
          'i': 'email', // absent → not validated
          'j': 'string', // absent
        },
      );
      expect(errors.keys, unorderedEquals(['a', 'b', 'c', 'd', 'e', 'f', 'h']));
      expect(errors['a'], ['The a field is required.']);
      expect(errors['h'], ['The h field must be a valid email address.']);
    });

    test(
      'empty strings skip non-implicit rules, null without nullable fails',
      () async {
        final errors = await errorsOf(
          {'email': '', 'name': null},
          {'email': 'email', 'name': 'string'},
        );
        expect(errors.keys, ['name']);
      },
    );

    test('a failed implicit rule ends the attribute, as Laravel stops '
        '(Validator::shouldStopValidating)', () async {
      final errors = await errorsOf(
        {'code': null, 'qty': null, 'nick': '', 'x': 5, 'p': 'v'},
        {
          'code': 'required|string',
          'qty': 'required|numeric|min:1',
          'nick': 'filled|email',
          // A rule that is not implicit does not stop the others.
          'x': 'required|string|email',
          // `prohibited` is not in Laravel's $implicitRules.
          'p': 'prohibited|integer',
        },
      );
      expect(errors['code'], ['The code field is required.']);
      expect(errors['qty'], ['The qty field is required.']);
      expect(errors['nick'], ['The nick field must have a value.']);
      expect(errors['x'], [
        'The x field must be a string.',
        'The x field must be a valid email address.',
      ]);
      expect(errors['p'], hasLength(2));
    });
  });

  group('rule catalog', () {
    test('types and formats', () async {
      final errors = await errorsOf(
        {
          'int': '12',
          'bad_int': '1.5',
          'num': '3.14',
          'bool': 'true',
          'bad_bool': 'yes',
          'list': [1],
          'map': {'a': 1},
          'email': 'a@b.co',
          'bad_email': 'nope@',
          'url': 'https://x.test/p',
          'uuid': '123e4567-e89b-42d3-a456-426614174000',
          'ip': '10.0.0.1',
          'ipv6': '::1',
          'json': '{"a":1}',
          'alpha': 'Déjà',
          'alpha_dash': 'a-b_c1',
          'lower': 'abc',
          'ascii': 'héllo',
        },
        {
          'int': 'integer',
          'bad_int': 'integer',
          'num': 'numeric',
          'bool': 'boolean',
          'bad_bool': 'boolean',
          'list': 'array',
          'map': 'map',
          'email': 'email',
          'bad_email': 'email',
          'url': 'url',
          'uuid': 'uuid',
          'ip': 'ipv4',
          'ipv6': 'ipv6',
          'json': 'json',
          'alpha': 'alpha',
          'alpha_dash': 'alpha_dash',
          'lower': 'lowercase',
          'ascii': 'ascii',
        },
      );
      expect(
        errors.keys,
        unorderedEquals(['bad_int', 'bad_bool', 'bad_email', 'ascii']),
      );
    });

    test(
      'array accepts a list or a map, as a PHP array; list only a list',
      () async {
        final errors = await errorsOf(
          {
            'from_list': [1, 2],
            'from_map': {'text': 'x'},
            'scalar': 'x',
            'keys_ok': {'name': 'Ana'},
            'keys_bad': {'name': 'Ana', 'admin': true},
            'keys_list': ['a'],
            'keys_index': ['a', 'b'],
            'list_ok': [1],
            'list_map': {'a': 1},
            'map_list': [1],
            'sized': {'a': 1, 'b': 2, 'c': 3},
          },
          {
            'from_list': 'required|array',
            'from_map': 'required|array',
            'scalar': 'array',
            'keys_ok': 'array:name,email',
            'keys_bad': 'array:name,email',
            'keys_list': 'array:name',
            'keys_index': 'array:0,1',
            'list_ok': 'list',
            'list_map': 'list',
            'map_list': 'map',
            'sized': 'array|max:2',
          },
        );
        expect(
          errors.keys,
          unorderedEquals([
            'scalar',
            'keys_bad',
            'keys_list',
            'list_map',
            'map_list',
            'sized',
          ]),
        );
        expect(errors['scalar'], ['The scalar field must be an array.']);
        expect(errors['keys_bad'], ['The keys bad field must be an array.']);
        expect(errors['list_map'], ['The list map field must be a list.']);
        expect(errors['sized'], [
          'The sized field must not have more than 2 items.',
        ]);
        expect(
          await errorsOf(
            {
              'x': {'a': 1},
            },
            {
              'x': [Rules.list()],
              'y': [Rules.array(), Rules.required()],
            },
          ),
          {
            'x': ['The x field must be a list.'],
            'y': ['The y field is required.'],
          },
        );
        expect(
          await errorsOf(
            {
              'x': {'a': 1},
            },
            {
              'x': Rules.array(['a']),
            },
          ),
          isEmpty,
        );
      },
    );

    test('sizes depend on the value type', () async {
      final errors = await errorsOf(
        {
          'n': 5,
          's': 'héllo',
          'l': [1, 2, 3],
          'between': 11,
          'size': 'abc',
          'digits': '1234',
        },
        {
          'n': 'min:6',
          's': 'max:4',
          'l': 'between:1,2',
          'between': 'between:1,10',
          'size': 'size:3',
          'digits': 'digits:4|digits_between:1,3',
        },
      );
      expect(errors['n'], ['The n field must be at least 6.']);
      expect(errors['s'], [
        'The s field must not be greater than 4 characters.',
      ]);
      expect(errors['l'], ['The l field must have between 1 and 2 items.']);
      expect(errors['between'], [
        'The between field must be between 1 and 10.',
      ]);
      expect(errors.containsKey('size'), isFalse);
      expect(errors['digits'], [
        'The digits field must be between 1 and 3 digits.',
      ]);
    });

    test('comparisons, sets, confirmation and dates', () async {
      final errors = await errorsOf(
        {
          'role': 'admin',
          'color': 'pink',
          'password': 'secret12',
          'password_confirmation': 'secret13',
          'a': 1,
          'b': 1,
          'start': '2026-01-01',
          'end': '2025-12-31',
          'prefix': 'xyz',
          'tags': ['a', 'b', 'a'],
        },
        {
          'role': 'in:admin,user',
          'color': 'in:red,blue',
          'password': 'confirmed',
          'a': 'same:b',
          'b': 'different:a',
          'start': 'date',
          'end': 'date|after:start',
          'prefix': 'starts_with:ab,cd',
          'tags.*': 'distinct',
        },
      );
      expect(
        errors.keys,
        unorderedEquals([
          'color',
          'password',
          'b',
          'end',
          'prefix',
          'tags.0',
          'tags.2',
        ]),
      );
      expect(errors['password'], [
        'The password field confirmation does not match.',
      ]);
      expect(errors['end'], ['The end field must be a date after start.']);
    });

    test('a password is as long as the rule asks, 8 unless told', () async {
      for (final (rule, length) in [('password', 8), ('password:12', 12)]) {
        for (final (given, passes) in [(length - 1, false), (length, true)]) {
          final errors = await errorsOf({'p': 'x' * given}, {'p': rule});
          expect(errors.isEmpty, passes, reason: '$rule, $given');
        }
      }
    });

    test('conditional requirements', () async {
      final errors = await errorsOf(
        {'type': 'company', 'other': 'x'},
        {
          'vat': 'required_if:type,company',
          'name': 'required_unless:type,person',
          'phone': 'required_with:other',
          'fax': 'required_without:nothing',
          'ok': 'required_without:other',
        },
      );
      expect(errors.keys, unorderedEquals(['vat', 'name', 'phone', 'fax']));
      expect(errors['vat'], [
        'The vat field is required when type is company.',
      ]);
    });

    test('password rule', () async {
      final errors = await errorsOf(
        {'p1': 'short', 'p2': 'longenough', 'p3': 'Long3nough!'},
        {
          'p1': [Rules.password()],
          'p2': [Rules.password(mixedCase: true, numbers: true, symbols: true)],
          'p3': [Rules.password(mixedCase: true, numbers: true, symbols: true)],
        },
      );
      expect(errors.keys, unorderedEquals(['p1', 'p2']));
      expect(errors['p2']!.first, contains('uppercase and one lowercase'));
    });
  });

  group('nested wildcards and validated data', () {
    test('expands items.*.id and reports concrete paths', () async {
      final data = {
        'items': [
          {'id': 1, 'qty': 2},
          {'id': 'x', 'qty': 0},
          {'qty': 1},
        ],
        'meta': {
          'tags': ['a', ''],
        },
        'ignored': true,
      };
      final validator = Validator(data, {
        'items': 'required|array|min:1',
        'items.*.id': 'required|integer',
        'items.*.qty': 'required|integer|min:1',
        'meta.tags.*': 'required|string',
      });
      final errors = await validator.run();
      expect(
        errors.keys,
        unorderedEquals([
          'items.1.id',
          'items.1.qty',
          'items.2.id',
          'meta.tags.1',
        ]),
      );
      expect(errors['items.2.id'], ['The items.2.id field is required.']);

      final validated = await Validator(
        {
          'items': [
            {'id': 1, 'qty': 2, 'extra': 'no'},
          ],
          'meta': {
            'tags': ['a'],
            'other': 1,
          },
          'ignored': true,
        },
        {
          'items': 'array',
          'items.*.id': 'integer',
          'items.*.qty': 'integer',
          'meta.tags.*': 'string',
        },
      ).validate();
      expect(validated.toMap(), {
        'items': [
          {'id': 1, 'qty': 2},
        ],
        'meta': {
          'tags': ['a'],
        },
      });
    });

    test('ValidatedData typed accessors', () async {
      final data = await Validator(
        {
          'age': '42',
          'price': '9.5',
          'active': '1',
          'born': '2000-02-03',
          'tags': ['a'],
          'addr': {'city': 'Denpasar'},
        },
        {
          'age': 'integer',
          'price': 'numeric',
          'active': 'boolean',
          'born': 'date',
          'tags': 'array',
          'addr': 'map',
          'addr.city': 'string',
        },
      ).validate();
      expect(data.integer('age'), 42);
      expect(data.number('price'), 9.5);
      expect(data.boolean('active'), isTrue);
      expect(data.dateTime('born').year, 2000);
      expect(data.list<String>('tags'), ['a']);
      expect(data.nested('addr').string('city'), 'Denpasar');
      expect(data.maybeString('missing'), isNull);
      expect(() => data.string('missing'), throwsStateError);
      expect(data.only(['age']), {'age': '42'});
    });
  });

  group('messages, locales and DSL', () {
    test('custom messages, attribute names and Indonesian locale', () async {
      final en = await errorsOf(
        {'email': 'bad'},
        {'email': 'email', 'name': 'required'},
        messages: {
          'email.email': 'Please provide a real :attribute.',
          'required': ':attribute wajib.',
        },
        attributes: {'email': 'email address'},
      );
      expect(en['email'], ['Please provide a real email address.']);
      expect(en['name'], ['name wajib.']);

      final id = await errorsOf(
        {'nama_lengkap': ''},
        {'nama_lengkap': 'required'},
        locale: 'id',
      );
      expect(id['nama_lengkap'], ['Kolom nama lengkap wajib diisi.']);
    });

    test('DSL parsing is strict and supports regex with flags', () {
      expect(() => RuleParser.parse('required|nope'), throwsArgumentError);
      final rules = RuleParser.parse(
        r'required|regex:/^[a-z]+$/i|in:a,b|max:3',
      );
      expect(rules.map((r) => r.name), ['required', 'regex', 'in', 'max']);
      expect((rules[1] as RegexRule).pattern.hasMatch('ABC'), isTrue);
      expect(RuleParser.parseValue([Rules.required(), 'email']).length, 2);
    });

    test('a | in the pattern of a regex in a list is the pattern\'s', () async {
      for (final (rule, value, passes) in [
        (r'regex:/^(foo|bar)$/', 'foo', true),
        (r'regex:/^(foo|bar)$/', 'baz', false),
        (r' not_regex:/^(FOO|BAR)$/i ', 'bar', false),
        (r'not_regex:/^(foo|bar)$/', 'baz', true),
        (r'regex:/^a\/(b|c)$/', 'a/c', true),
      ]) {
        final errors = await errorsOf(
          {'a': value},
          {
            'a': ['required', rule],
          },
        );
        expect(errors.isEmpty, passes, reason: '$rule of $value');
      }
      // Rules after the end of the pattern stay rules.
      expect(
        RuleParser.parseValue([
          r'regex:/^[a-z]+$/|max:3',
          'not_regex:/x/|regex:/y/',
        ]).map((rule) => rule.name),
        ['regex', 'max', 'not_regex', 'regex'],
      );
    });

    test('a message an attribute has already is not said again', () async {
      expect(await errorsOf({'a': 'x'}, {'a': 'integer|numeric|integer'}), {
        'a': [
          'The a field must be an integer.',
          'The a field must be a number.',
        ],
      });
      final validator = Validator({'a': 1, 'b': 1}, {'a': 'string'})
        ..after((v) {
          v
            ..addError('a', 'The a field must be a string.')
            ..addError('b', 'The a field must be a string.');
        });
      expect(await validator.run(), {
        'a': ['The a field must be a string.'],
        'b': ['The a field must be a string.'],
      });
    });

    test('ValidationException summarizes like Laravel 12', () {
      final one = ValidationException({
        'a': ['The a field is required.'],
      });
      expect(one.message, 'The a field is required.');
      final many = ValidationException.withMessages({
        'a': 'A bad',
        'b': ['B bad', 'B worse'],
      });
      expect(many.message, 'A bad (and 2 more errors)');
      expect(many.status, 422);
      expect(many.toJson()['errors'], {
        'a': ['A bad'],
        'b': ['B bad', 'B worse'],
      });
    });
  });

  group('integration with Request, FormRequest and the database', () {
    late Application app;

    setUp(() async {
      app = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
          .withRouting(
            api: (r) {
              r.post('/users', (req) async {
                final data = await req.validate({
                  'email': 'required|email|unique:users,email',
                  'name': 'required|string|max:5',
                });
                return Response.created(data.toMap());
              });
              r.post(
                '/form',
                (req) async =>
                    (await FormRequest.run(_StoreForm(), req)).toMap(),
              );
            },
          )
          .create();
      await app.boot();
      await app.run(() async {
        await DB.statement(
          'CREATE TABLE users ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "email" TEXT, "name" TEXT)',
        );
        await DB.statement(
          'INSERT INTO users ("email", "name") VALUES (?, ?)',
          ['taken@x.test', 'T'],
        );
      });
    });

    tearDown(() => app.shutdown());

    test('unique and exists are not queried after another rule failed '
        '(hasNotFailedPreviousRuleIfPresenceRule)', () async {
      final taken = await app.run(
        () => Validator(
          {'email': 'taken@x.test'},
          {'email': 'required|unique:users,email'},
          container: Container.current,
        ).run(),
      );
      expect(taken['email'], ['The email has already been taken.']);
      final tooLong = await app.run(
        () => Validator(
          {'email': 'taken@x.test'},
          {'email': 'required|max:5|unique:users,email'},
          container: Container.current,
        ).run(),
      );
      expect(tooLong['email'], [
        'The email field must not be greater than 5 characters.',
      ]);
    });

    test('request.validate renders 422 with Laravel JSON and unique hits the database', () async {
      final response = await app.handle(
        Request.fake(
          method: 'POST',
          path: '/api/users',
          json: {'email': 'taken@x.test', 'name': 'toolong'},
        ),
      );
      expect(response.status, 422);
      expect(await response.bodyText(), contains('"errors"'));
      expect(
        await response.bodyText(),
        contains('The email has already been taken.'),
      );
      expect(await response.bodyText(), contains('(and 1 more error)'));

      final ok = await app.handle(
        Request.fake(
          method: 'POST',
          path: '/api/users',
          json: {'email': 'new@x.test', 'name': 'Ana', 'extra': 1},
        ),
      );
      expect(ok.status, 201);
      expect(await ok.bodyText(), '{"email":"new@x.test","name":"Ana"}');
    });

    test('request.validate gives what its rules saw, not a change made while '
        'the answer is waited for', () async {
      final data = await app.run(() async {
        final request = Request.fake(
          method: 'POST',
          path: '/',
          json: {
            'user': {'name': 'Ana'},
          },
        );
        final input = await request.all();
        final answer = request.validate({'user.name': 'required|string'});
        (input['user']! as Map<String, Object?>)['name'] = 5;
        return answer;
      });
      expect(data.toMap(), {
        'user': {'name': 'Ana'},
      });
    });

    test('FormRequest authorizes, prepares and validates', () async {
      final forbidden = await app.handle(
        Request.fake(method: 'POST', path: '/api/form', json: {'deny': true}),
      );
      expect(forbidden.status, 403);

      final invalid = await app.handle(
        Request.fake(method: 'POST', path: '/api/form', json: {'title': ''}),
      );
      expect(invalid.status, 422);
      expect(await invalid.bodyText(), contains('Judul wajib diisi.'));

      final ok = await app.handle(
        Request.fake(
          method: 'POST',
          path: '/api/form',
          json: {'title': '  hello '},
        ),
      );
      expect(await ok.bodyText(), '{"title":"HELLO"}');
    });
  });
}

final class _StoreForm extends FormRequest {
  @override
  Future<bool> authorize(Request request) async =>
      await request.input<bool>('deny') != true;

  @override
  Map<String, Object> rules(Request request) => {
    'title': 'required|string|max:10',
  };

  @override
  Map<String, String> messages() => {'title.required': 'Judul wajib diisi.'};

  @override
  Map<String, Object?> prepare(Request request, Map<String, Object?> input) => {
    ...input,
    if (input['title'] case final String title) 'title': title.trim(),
  };

  @override
  ValidatedData passed(Request request, ValidatedData data) =>
      ValidatedData({'title': data.string('title').toUpperCase()});
}

void numericSizeTests() {
  test('integer takes a text as PHP writes a whole number', () async {
    for (final value in <Object?>[
      0, -7, 1.0, -0.0, '0', '-0', '+7', ' 7 ', '\t7\n', '\v7', //
      '9223372036854775807', '-9223372036854775808',
    ]) {
      expect(await errorsOf({'n': value}, {'n': 'integer'}), isEmpty);
    }
    for (final value in <Object?>[
      '00', '007', '-007', '+01', '0x1A', '1.0', '1e3', '+ 1', '--1', '+', //
      '\f7', '\u00a07', '٧', '9223372036854775808', '7' * 100000,
      1.5, 1e20, double.infinity, double.negativeInfinity, double.nan,
    ]) {
      expect(await errorsOf({'n': value}, {'n': 'integer'}), {
        'n': ['The n field must be an integer.'],
      });
    }
    // Another rule may let the zeros in; the value is read all the same.
    final code = Validator({'n': '007'}, {'n': 'digits:3'});
    expect((await code.validate()).integer('n'), 7);
  });

  test('a size rule beside numeric or integer speaks of a number, whatever was '
      'sent', () async {
    for (final value in <Object?>[
      'abc',
      true,
      null,
      <Object?>[1],
    ]) {
      expect(
        (await errorsOf({'age': value}, {'age': 'integer|min:18'}))['age'],
        [
          'The age field must be an integer.',
          'The age field must be at least 18.',
        ],
        reason: '$value',
      );
    }
    expect(
      (await errorsOf({'age': 'x'}, {'age': 'numeric|gt:3'}))['age']!.last,
      'The age field must be greater than 3.',
    );
    expect((await errorsOf({'age': 'x'}, {'age': 'min:18'}))['age'], [
      'The age field must be at least 18 characters.',
    ]);
  });

  test('in beside array is about each element', () async {
    const rules = {'tags': 'array|in:php,dart,1'};
    for (final tags in <Object?>[
      ['php', 'dart', 'php'],
      [1],
      {'a': 'php'},
      <Object?>[],
    ]) {
      expect(await errorsOf({'tags': tags}, rules), isEmpty, reason: '$tags');
      expect(
        (await Request.fake(
          method: 'POST',
          path: '/',
          body: jsonEncode({'tags': tags}),
          headers: {'content-type': 'application/json'},
        ).validate(rules)).toMap(),
        {'tags': tags},
      );
    }
    for (final tags in <Object?>[
      ['php', 'go'],
      [
        ['php'],
      ],
    ]) {
      expect(await errorsOf({'tags': tags}, rules), {
        'tags': ['The selected tags is invalid.'],
      });
    }
    // Without `array` a list is no value of the list.
    expect(
      await errorsOf(
        {
          'tags': ['php'],
        },
        {'tags': 'in:php'},
      ),
      isNotEmpty,
    );
  });

  test('in compares the text PHP writes for a value', () async {
    // `in_array((string) $value, $parameters, true)`, and `array_diff` for
    // the elements beside `array`.
    Future<bool> passes(Object? value, String rules) async =>
        (await errorsOf({'a': value}, {'a': rules})).isEmpty;

    for (final (value, rules, isListed) in <(Object?, String, bool)>[
      (true, 'boolean|in:1,0', true),
      (true, 'in:1', true),
      (true, 'in:0', false),
      // `(string) false` is empty, so `0` does not list it.
      (false, 'boolean|in:1,0', false),
      (false, 'in:"",1', true),
      (1.0, 'in:1', true),
      (1e3, 'in:1000', true),
      (-0.0, 'in:-0', true),
      (0.5, 'in:0.5', true),
      (1.5, 'in:1', false),
      ('1.0', 'in:1', false),
      ('true', 'in:1', false),
      ([true, 1.0, '1'], 'array|in:1', true),
      ([true, false], 'array|in:1', false),
    ]) {
      expect(await passes(value, rules), isListed, reason: '$rules: $value');
    }
    // As before, and more than Laravel takes.
    expect(await passes(true, 'boolean|in:true'), isTrue);
    expect(await passes(false, 'boolean|in:true,false'), isTrue);
  });

  test('a URL has nothing in it that has to be escaped', () async {
    for (final value in [
      'http://example.com', 'https://example.com/a?b=c&d[]=1#e', //
      'http://münchen.de/é', 'http://[::1]:80/', "http://example.com/a'b",
      'http://example.com/%C3%A9',
    ]) {
      expect(await errorsOf({'u': value}, {'u': 'url'}), isEmpty);
    }
    for (final value in [
      ' http://example.com', 'http://example.com ', 'http://ex ample.com', //
      'http://example.com/a b', 'http://example.com/a\tb',
      'http://example.com/a\nb', 'http://example.com/\u0000',
      'http://example.com/<b>', 'http://example.com/"a"',
      r'http://example.com\a', 'http://example.com/{a|b}',
      'http://example.com/%zz', 'http://example.com/%', //
      'http://example.com/%4', 'http://example.com/%g1',
      'http://example.com/a\u00a0b', 'http://example.com/a\u0085',
    ]) {
      expect(await errorsOf({'u': value}, {'u': 'url'}), {
        'u': ['The u field must be a valid URL.'],
      });
    }
  });

  test('numeric and integer rules measure a string by its value', () async {
    // Every form and query input is a string: `numeric|max:100` must bound
    // "500" by 500, not by its three characters (Laravel's getSize).
    final errors = await Validator(
      {'age': '500', 'score': '7', 'short': '55', 'word': 'abc'},
      {
        'age': 'numeric|max:100',
        'score': 'integer|min:5|max:10',
        'short': 'min:2',
        'word': 'numeric|max:1',
      },
    ).run();
    expect(errors.keys, unorderedEquals(['age', 'word']));
    expect(errors['age']!.single, contains('100'));
    // Not a number at all: numeric fails, and the size rule falls back to
    // the string's length rather than passing silently.
    expect(errors['word'], hasLength(2));
  });

  test(
    'failed() names the failed rules by attribute, never the input',
    () async {
      final validator = Validator(
        {'title': 's3cret', 'stars': 'x'},
        {
          'title': 'required|string|max:3',
          'stars': 'nullable|integer|min:2',
          'name': 'required|string',
        },
      )..after((v) => v.addError('extra', 'From a hook.'));
      await validator.run();
      expect(validator.failed(), {
        'title': ['max'],
        'stars': ['integer', 'min'],
        // required is implicit: the rules after it are not run.
        'name': ['required'],
      });
      expect(validator.errors.keys, contains('extra'));
      expect('${validator.failed()}', isNot(contains('s3cret')));
    },
  );

  test('numeric takes the texts that PHP calls numeric', () async {
    Future<bool> passes(Object? value, String rules) async =>
        (await Validator({'a': value}, {'a': rules}).run()).isEmpty;

    for (final text in [
      '1',
      ' 1.5 ',
      '.5',
      '1.',
      '-1e3',
      '+7',
      '007',
      '1e999',
    ]) {
      expect(await passes(text, 'numeric'), isTrue, reason: text);
      final data = await Validator({'a': text}, {'a': 'numeric'}).validate();
      expect(data.number('a'), num.parse(text == '1.' ? '1' : text));
    }
    for (final text in [
      'NaN', '-NaN', 'Infinity', '-Infinity', '0x1A', '-0x1A', '1 2', 'e3', //
      '.', '1e', '\u00a05',
    ]) {
      expect(await passes(text, 'numeric'), isFalse, reason: text);
      // A size rule does not measure such a text as a number either.
      expect(
        await passes(text, 'numeric|between:-99999,99999'),
        isFalse,
        reason: text,
      );
      final data = ValidatedData({'a': text});
      expect(() => data.number('a'), throwsStateError, reason: text);
      expect(data.maybeInteger('a'), isNull, reason: text);
    }
  });

  test('the spaces of Unicode are text for the rules', () async {
    Future<bool> passes(Object? value, String rules) async {
      final known = await Validator({'a': value, 'b': 'x'}, {'a': rules}).run();
      for (var i = 0; i < 2; i++) {
        // The second time by the short way of rules that are known texts.
        final request = Request.fake(
          method: 'POST',
          path: '/',
          body: jsonEncode({'a': value, 'b': 'x'}),
          headers: {'content-type': 'application/json'},
        );
        if (known.isEmpty) {
          await request.validate({'a': rules});
        } else {
          await expectLater(
            request.validate({'a': rules}),
            throwsA(isA<ValidationException>()),
          );
        }
      }
      return known.isEmpty;
    }

    for (final text in ['\u00a0', '\ufeff', '\u3000 ', '\u2003', '\u0085']) {
      for (final rules in [
        'integer', 'email', 'in:a,b', 'min:3', 'nullable|boolean', //
        'prohibited', 'prohibited_if:b,x', 'prohibits:b',
        // An invisible text is still no answer to `required`.
        'required', 'filled',
      ]) {
        final reason = '$rules of ${text.codeUnits}';
        expect(await passes(text, rules), isFalse, reason: reason);
      }
      expect(await passes(text, 'string|max:3'), isTrue);
    }
    for (final text in ['', ' ', '\t\n', '\r\v ']) {
      for (final rules in ['integer', 'email', 'prohibited', 'prohibits:b']) {
        expect(await passes(text, rules), isTrue, reason: rules);
      }
      expect(await passes(text, 'required'), isFalse);
    }
  });

  test('decimal makes a size rule measure the number', () async {
    Future<bool> passes(Object? value, String rules) async =>
        (await Validator({'a': value}, {'a': rules}).run()).isEmpty;

    for (final rules in [
      'decimal:2|max:1000', 'max:1000|decimal:0,2', //
      'decimal:2|between:1,1000', 'decimal:2|lte:1000',
    ]) {
      expect(await passes('5000.00', rules), isFalse, reason: rules);
      expect(await passes('999.00', rules), isTrue, reason: rules);
    }
    expect(await passes('0.00', 'decimal:2|min:1'), isFalse);
    expect(await passes('7.50', 'decimal:2|size:7.5'), isTrue);
    // By the short way of rules that are known texts too.
    for (var i = 0; i < 3; i++) {
      Future<ValidatedData> validate(String amount) => Request.fake(
        method: 'POST',
        path: '/',
        body: jsonEncode({'a': amount}),
        headers: {'content-type': 'application/json'},
      ).validate({'a': 'required|decimal:2|max:1000'});

      await expectLater(
        validate('5000.00'),
        throwsA(
          isA<ValidationException>().having((e) => e.errors['a'], 'errors', [
            'The a field must not be greater than 1000.',
          ]),
        ),
      );
      await validate('999.00');
    }
  });

  test('not_in looks at each element, and at a number by its value', () async {
    Future<bool> passes(Object? value, String rules) async =>
        (await Validator({'a': value}, {'a': rules}).run()).isEmpty;

    for (final value in <Object?>[
      'admin', ['admin'], ['user', 'admin'], {'0': 'admin'}, //
    ]) {
      for (final rules in ['not_in:admin,root', 'array|not_in:admin']) {
        if (value is String && rules.startsWith('array')) continue;
        expect(await passes(value, rules), isFalse, reason: '$rules: $value');
      }
    }
    for (final value in <Object?>['0', '00', ' 0', '0.0', 0, 0.0, -0.0]) {
      expect(await passes(value, 'not_in:0'), isFalse, reason: '$value');
    }
    expect(await passes(true, 'not_in:1'), isFalse);
    for (final value in <Object?>[
      'user',
      ['user'],
      <Object?>[],
      ['', 1],
      [
        ['admin'],
      ],
      '0x0', //
    ]) {
      expect(await passes(value, 'not_in:admin,0'), isTrue, reason: '$value');
    }
  });
}
