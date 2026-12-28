import 'dart:convert';
import 'dart:io';

import 'package:dartisan_cli/src/upgrade_command.dart';
import 'package:test/test.dart';

/// `PUB_HOSTED_URL`, from which `dart pub upgrade` takes the packages: what
/// `dartisan upgrade` asks for versions as well.
void main() {
  late HttpServer mirror;
  late List<String> asked;
  late Map<String, String> environment;

  setUp(() async {
    asked = [];
    mirror = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    mirror.listen((request) {
      asked.add(request.uri.path);
      final response = request.response;
      if (request.uri.path.endsWith('/packages/daravel')) {
        response.write(
          jsonEncode({
            'latest': {'version': '1.77.0'},
          }),
        );
      } else if (!request.uri.path.endsWith('/versions/1.77.0')) {
        response.statusCode = 404;
      }
      response.close().ignore();
    });
    environment = {'PUB_HOSTED_URL': 'http://127.0.0.1:${mirror.port}'};
  });
  tearDown(() => mirror.close(force: true));

  test('the latest version is that of the mirror', () async {
    expect(await pubDevLatest(environment: environment), '1.77.0');
    expect(asked, ['/api/packages/daravel']);
  });

  test('a version is looked for on the mirror', () async {
    for (final (version, there) in [('1.77.0', true), ('1.78.0', false)]) {
      expect(
        await pubDevHasVersion(
          'daravel_mcp',
          version,
          environment: environment,
        ),
        there,
      );
    }
    expect(asked, [
      '/api/packages/daravel_mcp/versions/1.77.0',
      '/api/packages/daravel_mcp/versions/1.78.0',
    ]);
  });

  test(
    'a mirror in a directory, with and without a slash at its end',
    () async {
      for (final end in ['', '/']) {
        asked.clear();
        await pubDevLatest(
          environment: {
            'PUB_HOSTED_URL': '${environment['PUB_HOSTED_URL']}/pub$end',
          },
        );
        expect(asked, ['/pub/api/packages/daravel']);
      }
    },
  );

  test('pub.dev without the variable, or with an empty one', () {
    expect(pubHost(const {}), Uri.parse('https://pub.dev/'));
    expect(
      pubHost(const {'PUB_HOSTED_URL': ''}),
      Uri.parse('https://pub.dev/'),
    );
  });

  test('what is not a http(s) URL is refused, not replaced by pub.dev', () {
    for (final url in ['mirror.example', 'ftp://mirror.example', 'http://']) {
      expect(
        () => pubHost({'PUB_HOSTED_URL': url}),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('PUB_HOSTED_URL'),
          ),
        ),
        reason: url,
      );
    }
  });
}
