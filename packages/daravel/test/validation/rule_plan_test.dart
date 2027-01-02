import 'dart:collection';
import 'dart:convert';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/validation/rule_plan.dart';
import 'package:test/test.dart';

import 'support/validator_before_133.dart' as before;

/// `Request.validate` with rules that are known texts goes a short way
/// (`rule_plan.dart`). It answers as the validator of 1.32 did, and leaves the
/// input of the request as it was.
void main() {
  Request post(Object? json, {String path = '/'}) => Request.fake(
    method: 'POST',
    path: path,
    body: json is String ? json : jsonEncode(json),
    headers: {'content-type': 'application/json'},
  );
  const rules = {'text': 'required|string|max:5', 'id': 'required|integer'};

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

  test('any known text answers as the validator of 1.32', () async {
    const parts = [
      'required', 'nullable', 'sometimes', 'bail', 'present', 'filled', //
      'prohibited', 'missing', 'exclude', 'string', 'integer', 'numeric',
      'boolean', 'boolean:strict', 'list', 'array', 'array:a,b', 'map', 'uuid',
      'json', 'alpha', 'alpha_num', 'lowercase', 'date', 'min:2', 'max:3',
      'max:2.5', 'between:1,3', 'size:2', 'digits:1', 'digits_between:1,2',
      'max_bytes:3', 'decimal:0,1', 'gt:b', 'gte:2', 'lt:c', 'lte:b',
      'confirmed', 'in:a,1,true', 'not_in:b,2', 'starts_with:a', 'ends_with:b',
      'required_with:b', 'required_if:c,1', 'same:b', 'email',
    ];
    const keys = ['a', 'b', 'c', 'a_confirmation', '', '0', 'a.b', 'c.*'];
    final values = [
      null,
      '',
      ' ',
      '\u00a0',
      '\u0085',
      '\u007f',
      'a',
      'ab',
      ' a ',
      '1',
      '2', //
      '2.50', '😀😀😀', 'true', 0, 1, 2, 3, -1, 2.0, 2.5, 1e300, true, false,
      <Object?>[], [1, 2], ['a'], <String, Object?>{}, {'a': 1}, {'0': 1},
      '10', '-5', '2026-01-02', '[1]', 'aB', 9007199254740993,
    ];
    final random = Random(133);
    T one<T>(List<T> list) => list[random.nextInt(list.length)];
    var planned = 0;
    var passed = 0;
    for (var round = 0; round < 1500; round++) {
      final rules = {
        for (var i = random.nextInt(4); i >= 0; i--)
          one(keys): [for (var j = random.nextInt(4); j > 0; j--) one(parts)]
              .join('|'),
      };
      await known(rules);
      if (RulePlan.of(rules) != null) {
        planned++;
      }
      for (var i = 0; i < 8; i++) {
        final input = {
          for (final key in keys.take(6))
            if (random.nextInt(4) > 0) key: one(values),
        };
        Future<Object?> outcome(
          Future<ValidatedData> Function() validate,
        ) async {
          try {
            final data = (await validate()).toMap();
            passed++;
            return [data, data.keys.toList(), data.runtimeType];
          } on ValidationException catch (error) {
            return [error.errors, error.errors.keys.toList()];
          }
        }

        final body = jsonEncode(input);
        expect(
          await outcome(() => post(body).validate(rules)),
          await outcome(
            () => before.Validator(
              jsonDecode(body) as Map<String, Object?>,
              rules,
            ).validate(),
          ),
          reason: '$rules of $body',
        );
      }
    }
    // Not of rules that are never short, nor of what never passes.
    expect(planned, greaterThan(300));
    expect(passed, greaterThan(2000));
  });

  test('which maps of rules have a plan', () async {
    Future<bool> has(Map<String, Object> rules) async {
      await known(rules);
      return RulePlan.of(rules) != null;
    }

    expect(await has(rules), isTrue);
    expect(await has({'a': 'nullable|in:x,y', 'b': 'array'}), isTrue);
    expect(await has({'a': 'required|email|unique:users'}), isTrue);
    for (final no in <Map<String, Object>>[
      {},
      {'a.b': 'string'},
      {'*': 'string'},
      {'a': 'string', 'b*': 'string'},
      {'a': 'exclude'},
      {'a': 'exclude|string'},
      {'a': 'required_if:b,1'},
      {'a': 'string', 'b': Rules.string()},
      {
        'a': ['string'],
      },
      {'a': 'in:${'x' * 600}'},
      {'x' * 200: 'string'},
      {for (var i = 0; i < 65; i++) 'k$i': 'string'},
    ]) {
      expect(await has(no), isFalse, reason: '$no');
    }
  });

  test('a map of rules is known by all it says, in order', () async {
    final many = [
      for (final last in ['string', 'integer', 'boolean', 'numeric', 'list'])
        for (final key in ['b', 'c']) {'a': 'required', key: last},
      {'c': 'string', 'a': 'required'},
      {'a': 'required'},
      {'a': 'required', 'b': 'string', 'c': 'string'},
      // Alike in the first and the last.
      for (final middle in ['string', 'integer', 'boolean', 'numeric', 'list'])
        {'a': 'required', 'b': middle, 'c': 'boolean'},
    ];
    for (var round = 0; round < 3; round++) {
      for (final rules in many) {
        final request = post({'a': 1, 'b': 'text', 'c': true});
        final wrong = {
          for (final MapEntry(:key, :value) in rules.entries)
            if (value != 'required' &&
                !(key == 'b' && value == 'string') &&
                !(key == 'c' && value == 'boolean'))
              key,
        };
        try {
          final data = (await request.validate(rules)).toMap();
          expect(data.keys, rules.keys);
          expect(wrong, isEmpty, reason: '$rules');
        } on ValidationException catch (error) {
          expect(error.errors.keys.toSet(), wrong, reason: '$rules');
        }
      }
    }
    // The map may be the same one with something else in it.
    final changed = {'a': 'required', 'b': 'string'};
    await known(changed);
    expect(await post({'a': 1, 'b': 'x'}).validate(changed), isNotNull);
    changed['b'] = 'integer';
    await expectLater(
      post({'a': 1, 'b': 'x'}).validate(changed),
      throwsA(isA<ValidationException>()),
    );
    // Nor is one with a rule that is no text, in the place of that text.
    final mixed = <String, Object>{'a': 'required', 'b': 'string'};
    await known(mixed);
    expect(RulePlan.of(mixed), isNotNull);
    mixed['b'] = Rules.integer();
    expect(RulePlan.of(mixed), isNull);
    await expectLater(
      post({'a': 1, 'b': 'x'}).validate(mixed),
      throwsA(isA<ValidationException>()),
    );
  });

  test('any map of an application is read by what its entries say', () async {
    const own = {'a': 'required|integer', 'b': 'string'};
    await known(own);
    final plan = RulePlan.of(own);
    expect(plan, isNotNull);
    for (final rules in <Map<String, Object>>[
      UnmodifiableMapView(own),
      _Lower(const {'a': 'REQUIRED|INTEGER', 'b': 'STRING'}),
    ]) {
      expect(RulePlan.of(rules), same(plan));
      expect((await post({'a': 1, 'b': 'x', 'c': 2}).validate(rules)).toMap(), {
        'a': 1,
        'b': 'x',
      });
      await expectLater(
        post({'a': 'no', 'b': 'x'}).validate(rules),
        throwsA(isA<ValidationException>()),
      );
    }
  });

  group('a rule that has its answer at once', () {
    test('is not waited for', () async {
      const rules = {'a': 'required|email', 'b': 'nullable|email'};
      await known(rules);
      final plan = RulePlan.of(rules)!;
      for (final (input, refused) in [
        ({'a': 'a@x.io', 'b': 'b@x.io'}, null),
        ({'a': 'a@x.io', 'b': null}, null),
        ({'a': 'none', 'b': 'none'}, ['a', 'b']),
        ({'a': 'a@x.io', 'b': 'none'}, ['b']),
      ]) {
        final run = plan.run(input, plan.validated(input)!, null);
        expect(run.next(), isNull, reason: '$input');
        expect(run.refusals?.keys, refused, reason: '$input');
      }
    });

    test('and one behind it that throws ends the validation', () async {
      const rules = {'a': 'required|email|exists:users', 'b': 'email'};
      await known(rules);
      for (final mail in ['a@x.io', 'none']) {
        final answer = post({'a': 'a@x.io', 'b': mail}).validate(rules);
        await expectLater(answer, throwsStateError);
      }
    });

    test('a bail after it is kept', () async {
      const rules = {'a': 'bail|required|email|email:strict', 'b': 'email'};
      await known(rules);
      final input = {'a': 'none', 'b': 'none'};
      try {
        await post(input).validate(rules);
        fail('Neither is an address.');
      } on ValidationException catch (error) {
        expect(error.errors, {
          'a': [isA<String>()],
          'b': [isA<String>()],
        });
      }
    });
  });

  test('messages and names of the caller are in the errors', () async {
    await known(rules);
    try {
      await post({'text': 'too long', 'id': 1}).validate(
        rules,
        messages: {'text.max': 'No :attribute above :max'},
        attributes: {'text': 'words'},
      );
      fail('It passed.');
    } on ValidationException catch (error) {
      expect(error.errors, {
        'text': ['No words above 5'],
      });
    }
  });

  group('the input of the request', () {
    setUp(() => known(rules));

    test('is not the validated data', () async {
      final request = post({'text': 'a', 'id': 1, 'more': true});
      final data = await request.validate(rules);
      expect(data.toMap(), {'text': 'a', 'id': 1});
      (data as Map<String, Object?>)['text'] = 'b';
      expect(await request.all(), {'text': 'a', 'id': 1, 'more': true});
      expect(await request.body(), {'text': 'a', 'id': 1, 'more': true});
    });

    test('is not body(), whichever is asked for first', () async {
      final request = post({'text': 'a', 'id': 1});
      await request.validate(rules);
      final body = await request.body() as Map<String, Object?>;
      body['text'] = 'changed';
      expect(await request.all(), {'text': 'a', 'id': 1});
      expect(request.inputSync<String>('text'), 'a');
      expect((await request.validate(rules)).toMap(), {'text': 'a', 'id': 1});
      expect(identical(await request.body(), body), isTrue);

      final other = post({'text': 'a', 'id': 1});
      final first = await other.body() as Map<String, Object?>;
      first['text'] = 'b';
      expect((await other.validate(rules)).toMap(), {'text': 'b', 'id': 1});
      first['text'] = 'c';
      expect(await other.all(), {'text': 'b', 'id': 1});
    });

    test('is not all()', () async {
      final request = post({'text': 'a', 'id': 1});
      await request.validate(rules);
      (await request.all())['text'] = 'changed';
      expect(await request.all(), {'text': 'a', 'id': 1});
      expect(await request.body(), {'text': 'a', 'id': 1});
    });

    test('has the query, and what a transformer makes of it', () async {
      final request = post({'text': ' a '}, path: '/?id=7&text=q');
      expect((await request.validate(rules)).toMap(), {
        'text': ' a ',
        'id': '7',
      });
      expect(await request.body(), {'text': ' a '});
      request.addInputTransformer((_, value) => value is String ? 'x' : value);
      await expectLater(
        request.validate(rules),
        throwsA(isA<ValidationException>()),
      );
      expect(await request.all(), {'text': 'x', 'id': 'x'});
      expect(await request.body(), {'text': ' a '});
      await request.merge({'id': 5});
      expect((await request.validate(rules)).toMap(), {'text': 'x', 'id': 5});
      request.replace({'text': 'new', 'id': 6});
      expect((await request.validate(rules)).toMap(), {'text': 'new', 'id': 6});
      expect(await request.all(), {'text': 'new', 'id': 6});
    });

    test('is what a transformer made of the body alone too', () async {
      final request = post({'text': ' a ', 'id': 1})
        ..addInputTransformer((_, v) => v is String ? v.trim() : v);
      expect((await request.validate(rules)).toMap(), {'text': 'a', 'id': 1});
      expect(await request.body(), {'text': ' a ', 'id': 1});
    });

    test('of a body that is refused is refused', () async {
      await expectLater(
        post('{"text":').validate(rules),
        throwsA(isA<BadRequestHttpException>()),
      );
      final large = post({'text': 'a', 'id': 1})..maxBodyBytes = 3;
      await expectLater(
        large.validate(rules),
        throwsA(isA<PayloadTooLargeHttpException>()),
      );
    });
  });

  test('a locale that is none ends what passes as well', () async {
    await known(rules);
    final request = post({'text': 'a', 'id': 1})..attributes['locale'] = 7;
    await expectLater(request.validate(rules), throwsA(isA<TypeError>()));
  });

  test('a singleton may not see the locale of its scope', () async {
    await known(rules);
    final container = Container()
      ..singleton<Future<_Settings>>((_) async {
        await post({'text': 'a', 'id': 1}).validate(rules);
        return _Settings();
      });
    await container.runScoped('request', (_) async {
      setCurrentLocale('id');
      await expectLater(
        container.make<Future<_Settings>>(),
        throwsA(isA<ScopeRequiredException>()),
      );
    });
  });

  test('a form request goes the same way', () async {
    const form = _Form();
    for (var i = 0; i < 3; i++) {
      final data = await form.validateRequest(post({'text': 'a', 'id': '1'}));
      expect(data.toMap(), {'text': 'a', 'id': '1', 'passed': true});
      await expectLater(
        form.validateRequest(post({'text': 'too long', 'id': 1})),
        throwsA(
          isA<ValidationException>().having((e) => e.errors, 'errors', {
            'text': ['Short words'],
          }),
        ),
      );
    }
  });
}

final class _Settings {}

final class _Form extends FormRequest {
  const _Form();
  @override
  Map<String, Object> rules(Request request) => {
    'text': 'required|string|max:5',
    'id': 'required|integer',
  };
  @override
  Map<String, String> messages() => const {'text.max': 'Short words'};
  @override
  ValidatedData passed(Request request, ValidatedData data) =>
      ValidatedData({...data.toMap(), 'passed': true});
}

/// Rules in capitals, given in small letters by all that [MapBase] makes.
final class _Lower extends MapBase<String, Object> {
  _Lower(this._texts);

  final Map<String, String> _texts;

  @override
  Iterable<String> get keys => _texts.keys;
  @override
  Object? operator [](Object? key) => _texts[key]?.toLowerCase();
  @override
  void operator []=(String key, Object value) => throw UnsupportedError('');
  @override
  Object? remove(Object? key) => throw UnsupportedError('');
  @override
  void clear() => throw UnsupportedError('');
}
