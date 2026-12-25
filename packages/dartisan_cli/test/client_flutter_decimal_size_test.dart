import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:test/test.dart';

/// Beside `decimal` a size rule measures the number. The generated client
/// cannot tell that a text is one, so it leaves that size to the server and
/// does not refuse `7.50` under `min:5` for its four characters.
void main() {
  test('a size beside decimal is left to the server', () async {
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withRouting(
          api: (r) {
            r
                .post('/pay', (_) async => Response.json(const {}))
                .name('pay')
                .rules({
                  'amount': 'required|decimal:2|min:5',
                  'both': 'numeric|decimal:2|min:6',
                  'name': 'string|min:7',
                });
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    final inputs = generateClient(
      routesUnder(app.router.routes, '/api'),
      packageName: 'app_client',
      baseUrl: 'http://127.0.0.1:8000',
    ).files['lib/src/inputs.dart']!;
    expect(inputs, contains('a: 6'));
    expect(inputs, contains('a: 7'));
    expect(inputs, isNot(contains('a: 5')));
    expect(inputs, contains('`amount`: decimal, min'));
  });
}
