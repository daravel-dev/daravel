import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
// How PHP writes a number, which the library does not export.
// ignore: implementation_imports
import 'package:daravel/src/validation/php_compare.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';

enum _Role { admin, editor }

/// The generated client checks `in` and `not_in` before it sends: it must
/// say what the server says, for a switch that is on (`in:1`), for a number
/// with a point and for the elements of a list. `enum` is the server's: the
/// client refuses nothing for it.
void main() {
  // What stands after `in:` and `not_in:`.
  const lists = [
    'admin,editor', '1,0', '0', 'true', '1000,2', '"",x', '" ",null', //
    '0.1,0.2,0.3', '1.5,-0,1e3', '1.0E+25,1.0E-5,1.0E+15', '1e+25,100000',
    '9007199254740993', '[admin]',
  ];
  // A rule for each field, and what of it the client leaves to the server.
  final rules = <(Object, String?)>[
    for (final list in lists) ...[
      ('in:$list', null),
      ('not_in:$list', null),
      ('array|in:$list', null),
      ('array:a|in:$list', 'array'),
      ('array|not_in:$list', null),
      ('nullable|in:$list', null),
      ('boolean|in:$list', null),
      ('required|numeric|in:$list', null),
    ],
    (
      [
        Rules.inList(const [1, 0.5, true, null]),
      ],
      null,
    ),
    (
      [
        Rules.notIn(const [1, 0.5, true, null]),
      ],
      null,
    ),
    ([Rules.enumValues(_Role.values)], null),
    ([Rules.enum_(_Role.values)], 'enum'),
    (['array', Rules.enum_(_Role.values)], 'enum'),
    // A size beside one of these is told for items, whatever was sent, and
    // beside a rule of numbers for a number.
    ('array|max:0', null),
    ('array|size:3', null),
    ('list|min:3', null),
    ('array|numeric|between:7,8', null),
    ('numeric|max:-1', null),
  ];
  // As the server reads them: from JSON.
  final values = jsonDecode(
    jsonEncode(<Object?>[
      null, true, false, //
      0, 1, 2, -1, 1000, 9007199254740992, 9007199254740993,
      0.0, -0.0, 0.5, 1.0, 1.5, 2.0, 1e3, 0.1 + 0.2, 1e-5, 1e15, 1e25,
      0.30000000000000016, 9007199254740992.0,
      '', ' ', '\t\r\n', //
      '0', '1', '-0', '00', '01', '+1', '1.0', '1.', '1.50', '1e3',
      ' 1', '1\f', '\u00a01', '0x1', 'NaN', '0.30000000000000004',
      '9007199254740992', 'null', 'true', 'false', 'x', 'admin',
      'Admin', ' admin',
      <Object?>[], ['admin'], ['admin', 'editor'], ['admin', 'x'], //
      [true], [1.0], [1, 0], ['00'], [0.1 + 0.2], [null], [''], [' '],
      [
        ['admin'],
      ],
      ['admin', <Object?>[]],
      [<String, Object?>{}],
      <String, Object?>{}, {'a': 'admin'}, {'a': 1.0}, //
      {'a': 'admin', 'b': 'x'},
      {
        'a': ['admin'],
      },
    ]),
  ) as List<Object?>;

  late GeneratedClient client;
  late Directory dir;
  setUpAll(() {
    final router = Router()
      ..post(
        '/checks',
        (_) => 'done',
      ).rules({for (final (n, (rule, _)) in rules.indexed) 'f$n': rule});
    client = generateClient(
      router.routes,
      packageName: 'app_client',
      baseUrl: 'http://127.0.0.1:8000',
    );
    dir = Directory.systemTemp.createTempSync('client_in');
    // The checks measure an `http.MultipartFile`: a stand-in.
    File(p.join(dir.path, 'http.dart'))
        .writeAsStringSync('class MultipartFile { int get length => 0; }\n');
  });
  tearDownAll(() => deleteTempDirectory(dir));

  /// What [print] gives in a program with the checks of the client.
  Future<List<Object?>> run(String print, {String declared = ''}) async {
    final runtime = client.files['lib/src/runtime.dart']!;
    final start = runtime.indexOf('/// One server validation rule');
    expect(start, greaterThan(0));
    final script = File(p.join(dir.path, 'main.dart'))
      ..writeAsStringSync('''
import 'dart:convert';

import 'http.dart' as http;

${runtime.substring(start)}

$declared

void main() => print(jsonEncode($print));
''');
    final result = await Process.run(
      Platform.resolvedExecutable,
      [script.path],
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    );
    expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
    return jsonDecode('${result.stdout}') as List<Object?>;
  }

  test(
    'in and not_in of the client, and a size beside array or numeric, say what '
    'those of the server say',
    () async {
      final inputs = client.files['lib/src/inputs.dart']!;
      final ofClient = await run('''
[
  for (final MapEntry(key: field, value: checks) in Input.rules.entries)
    for (final value in jsonDecode(${_literal(jsonEncode(values))}) as List)
      checks.run({field: value}, field),
]''', declared: _checksIn(inputs));
      expect(ofClient, hasLength(rules.length * values.length));
      // All of them at once: a difference seldom comes alone.
      final differences = <String>[];
      var at = 0;
      for (final (n, (rule, ofServer)) in rules.indexed) {
        final field = 'f$n';
        if (ofServer != null) {
          expect(inputs, contains('`$field`: $ofServer'));
        }
        for (final value in values) {
          final errors = await Validator({field: value}, {field: rule}).run();
          final said = [
            for (final message in errors[field] ?? const <String>[])
              if (ofServer == null ||
                  message !=
                      ValidationMessages.resolve(
                        ofServer,
                        locale: 'en',
                        attribute: field,
                      ))
                message,
          ];
          final told = ofClient[at++];
          if ('$told' != '$said') {
            differences.add(
              '$rule with ${jsonEncode(value)}: client $told, server $said',
            );
          }
        }
      }
      expect(differences, isEmpty);
    },
  );

  // An application has these two before its rules, as Laravel has them.
  test(
    'white space alone is nothing for the client, as for a server',
    () async {
      const fields = {'may': 'nullable|email', 'must': 'required|email'};
      // The last two are not white space.
      const texts = [
        '',
        ' ',
        '\t\r\n',
        '\f',
        '\u00a0',
        '\u2003',
        '\u200b',
        'x',
      ];
      final app = Application.configure()
          .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
          .withMiddleware(
            (middleware) => middleware.use(const <Middleware>[
              TrimStringsMiddleware(),
              ConvertEmptyStringsToNullMiddleware(),
            ]),
          )
          .withRouting(
            api: (router) =>
                router.post('/check', (_) => const {'ok': true}).rules(fields),
          )
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      final ofServer = <Object?>[];
      for (final text in texts) {
        final answer = await app.handle(
          Request.fake(
            method: 'POST',
            path: '/api/check',
            json: {for (final field in fields.keys) field: text},
          ),
        );
        final body =
            jsonDecode(await answer.bodyText()) as Map<String, Object?>;
        ofServer.add(body['errors'] ?? const <String, Object?>{});
      }
      final inputs = generateClient(
        routesUnder(app.router.routes, '/api'),
        packageName: 'app_client',
        baseUrl: 'http://127.0.0.1:8000',
      ).files['lib/src/inputs.dart']!;
      final ofClient = await run('''
[
  for (final text in jsonDecode(${_literal(jsonEncode(texts))}) as List)
    validateAll(Input.rules, {for (final field in Input.rules.keys) field: text}),
]''', declared: _checksIn(inputs));
      expect(ofClient, ofServer);
    },
  );

  test('a field with array and in takes a list, not a text', () {
    String field(String rule) {
      final n = rules.indexWhere((entry) => entry.$1 == rule);
      return RegExp('  final (.*) f$n;')
          .firstMatch(client.files['lib/src/inputs.dart']!)![1]!;
    }

    expect(field('in:admin,editor'), 'String?');
    expect(field('array|in:admin,editor'), 'Object?');
    expect(field('array:a|in:admin,editor'), 'Object?');
  });

  test('a number has the text that the server gives it', () async {
    final random = Random(14);
    int bits() => random.nextInt(1 << 32);
    final numbers = [
      0.0, -0.0, 0.1 + 0.2, 1.1 * 1.1, 1 / 3, 1e-4, 1e-5, 1e14, 1e15, 1e21, //
      99999999999999.9, 0.000099999999999999999, double.minPositive,
      double.maxFinite,
      // What a form sums up.
      for (var i = 0; i < 500; i++)
        random.nextInt(1000) / 10 + random.nextInt(1000) / 100,
      // Half of the last digit that is kept, before the point and after it.
      for (var i = 0; i < 500; i++) ...[
        10000000000000.5 + bits() * 1000,
        100000000000005.0 + bits() * 10,
      ],
      for (var i = 0; i < 1000; i++)
        (ByteData(8)
              ..setUint32(0, bits())
              ..setUint32(4, bits()))
            .getFloat64(0),
    ].where((number) => number.isFinite).toList();
    final ofClient = await run('''
[
  for (final number in jsonDecode('${jsonEncode(numbers)}') as List)
    _plain(number),
]''');
    expect(ofClient, [for (final number in numbers) phpNumberString(number)]);
  });
}

/// The checks of the first input class of [inputs], as those of an `Input`.
String _checksIn(String inputs) {
  final checks = RegExp(
    r'static const Map<String, FieldChecks> rules = \{\n[^]*?\n  \};',
  ).firstMatch(inputs)![0]!;
  return 'abstract final class Input {\n  $checks\n}';
}

String _literal(String text) =>
    "'${text.replaceAll(r'\', r'\\').replaceAll("'", r"\'").replaceAll(r'$', r'\$')}'";
