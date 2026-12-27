import 'dart:convert';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../support/growth.dart';

/// The names of the input are the client's, and one may be as long as all the
/// values below it together.
void main() {
  Request post(String json) => Request.fake(
    method: 'POST',
    path: '/',
    body: json,
    headers: const {'content-type': 'application/json'},
  );

  Future<Map<String, Object?>> through(
    List<Middleware> steps,
    String json,
  ) async {
    final request = post(json);
    for (final step in steps) {
      await step.handle(request, (_) async => Response.text('ok'));
    }
    return request.all();
  }

  const template = <Middleware>[
    TrimStringsMiddleware(),
    ConvertEmptyStringsToNullMiddleware(),
  ];

  group('the middlewares of a new application', () {
    // Half of the body is names, half is values.
    final bodies = <String, String Function(int size)>{
      'texts below one long name': (n) =>
          '{"${'k' * (n ~/ 2)}":[${List.filled(n ~/ 8, '"x"').join(',')}]}',
      'numbers below one long name': (n) =>
          '{"${'k' * (n ~/ 2)}":[${List.filled(n ~/ 4, '1').join(',')}]}',
      'empty maps below one long name': (n) =>
          '{"${'k' * (n ~/ 2)}":[${List.filled(n ~/ 6, '{}').join(',')}]}',
      'maps below a chain of long names': (n) {
        final name = 'k' * (n ~/ 64);
        final row = List.filled(n ~/ 32, '{"a":"x"}').join(',');
        return '${'{"$name":' * 32}[$row]${'}' * 32}';
      },
    };
    for (final MapEntry(key: what, value: body) in bodies.entries) {
      test(
        '$what: takes time in proportion to the body',
        () => expectLinear(256 * 1024, (size) {
          final json = body(size);
          return () => through(template, json);
        }),
      );
    }

    test('change the values below a long name too', () async {
      final name = 'k' * 5000;
      expect(await through(template, '{"$name":[" a ","  ",1,{"b":" c "}]}'), {
        name: [
          'a',
          null,
          1,
          {'b': 'c'},
        ],
      });
      // What is directly below it is not at the top.
      expect(await through(template, '{"$name":{"password":" a "}}'), {
        name: {'password': 'a'},
      });
    });

    test('leave a password as sent, and only at the top', () async {
      expect(
        await through(
          template,
          '{"password":" a ","passwords":" b ","Password":" c ",'
          '"current_password":" d ","password_confirmation":" e ",'
          '"password_confirmation2":" f ","user":{"password":" g "}}',
        ),
        {
          'password': ' a ',
          'passwords': 'b',
          'Password': 'c',
          'current_password': ' d ',
          'password_confirmation': ' e ',
          'password_confirmation2': 'f',
          'user': {'password': 'g'},
        },
      );
    });

    test('leave the names of their own as sent, at any depth', () async {
      final long = 'n' * 400;
      expect(
        await through(
          [
            TrimStringsMiddleware(except: {long, 'user.pin', 'codes.1'}),
          ],
          '{"user":{"pin":" 1 ","pins":" 2 ","pin2":{"pin":" 3 "}},'
          '"codes":[" a "," b "," c "],"pin":" 4 ","$long":" 5 ",'
          '"${long}n":" 6 ","user.pin":" 7 "}',
        ),
        {
          'user': {
            'pin': ' 1 ',
            'pins': '2',
            'pin2': {'pin': '3'},
          },
          'codes': ['a', ' b ', 'c'],
          'pin': '4',
          long: ' 5 ',
          '${long}n': '6',
          'user.pin': ' 7 ',
        },
      );
    });
  });

  group("a transformer of the application's own", () {
    Future<List<String>> keysOf(
      String json, {
      List<Middleware> steps = const [],
    }) async {
      final keys = <String>[];
      final request = post(json);
      for (final step in steps) {
        await step.handle(request, (_) async => Response.text('ok'));
      }
      request.addInputTransformer((key, value) {
        keys.add(key);
        return value;
      });
      await request.all();
      return keys;
    }

    test('is given the whole key, also beside the others', () async {
      final name = 'k' * 5000;
      for (final steps in [const <Middleware>[], template]) {
        expect(await keysOf('{"$name":[1,{"b":2}],"c":3}', steps: steps), [
          '$name.0',
          '$name.1.b',
          'c',
        ]);
      }
    });

    test('is given every key, however many there are', () async {
      // Together they are longer than what long ones may be.
      final names = List.filled(1000000, '1').join(',');
      final keys = await keysOf('{"order_lines":[$names]}');
      expect(keys, hasLength(1000000));
      expect(keys.last, 'order_lines.999999');
    });

    test('is not given a name of thousands of characters for thousands of '
        'values: 413, as in Laravel', () async {
      final name = 'k' * 8000;
      final json = jsonEncode({name: List<Object?>.filled(8000, 1)});
      await expectLater(
        () => keysOf(json),
        throwsA(
          isA<PayloadTooLargeHttpException>().having(
            (error) => error.message,
            'message',
            'The cumulative size of the input keys is too large.',
          ),
        ),
      );
    });
  });
}
