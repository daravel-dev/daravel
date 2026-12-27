import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:test/test.dart';

/// The generated client refuses nothing that the server takes: it only knows
/// URLs of `http` and `https`, and `url:ftp` is for others.
void main() {
  late String inputs;

  setUpAll(() async {
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withRouting(
          api: (r) {
            r
                .post('/links', (_) async => Response.json(const {}))
                .name('links.store')
                .rules({
                  'plain': 'url',
                  'secure': 'url:https',
                  'file': 'required|url:ftp,https',
                  'code': 'alpha:ascii',
                  'id': 'uuid:4',
                  r'meta\.key': 'required|string',
                  'again': r'confirmed:meta\.key',
                });
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    inputs = generateClient(
      routesUnder(app.router.routes, '/api'),
      packageName: 'app_client',
      baseUrl: 'http://127.0.0.1:8000',
    ).files['lib/src/inputs.dart']!;
  });

  String checks(String field) =>
      RegExp(
        "'$field': FieldChecks\\(\\[(.*?)\\]",
        dotAll: true,
      ).firstMatch(inputs)?[1] ??
      '';

  test('url with http and https is checked', () {
    expect(checks('plain'), contains('Check.url('));
    expect(checks('secure'), contains('Check.url('));
  });

  test('url with another scheme is left to the server', () {
    expect(checks('file'), contains('Check.required('));
    expect(checks('file'), isNot(contains('Check.url(')));
  });

  test('alpha:ascii and uuid:4 have the pattern of the server', () {
    expect(inputs, contains(r"Check.pattern('alpha', '^[a-zA-Z]+\$'"));
    expect(inputs, contains('-4[0-9a-fA-F]{3}-[89abAB]'));
  });

  test(
    'a key that holds a dot, and a field named so, are left to the server',
    () {
      // The client reads each dot of a name as a step into the data.
      expect(inputs, isNot(contains(r"meta\\.key': FieldChecks")));
      expect(inputs, isNot(contains('Check.confirmed(')));
    },
  );
}
