import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';

/// A query and a form have texts alone. The generated client writes lists and
/// maps there as PHP's `http_build_query` does, so the server has them as the
/// app gave them: here against a server.
void main() {
  // The method called, and what the server has then.
  const calls = <String, Object?>{
    "api.search(ids: [1, 2], sizes: [4, null, 6], active: true, "
        "words: ['a b', 'c&d=[e]', 'ü'], filter: {'by': {'n': [7, 8]}, "
        "'open': false, 'no': null})": {
      'ids': ['1', '2'],
      'sizes': ['4', null, '6'],
      'active': '1',
      'words': ['a b', 'c&d=[e]', 'ü'],
      'filter': {
        'by': {
          'n': ['7', '8'],
        },
        'open': '0',
      },
    },
    'api.search(ids: [3], active: true, sizes: [])': {
      'ids': ['3'],
      'active': '1',
    },
    // Without metadata: a map of the app.
    "api.any(query: {'ids': {1, 2}, 'filter[by]': 'n', 'page': 2, 'no': null})":
        {
          'ids': ['1', '2'],
          'filter': {'by': 'n'},
          'page': '2',
        },
    // A whole double has no point, as in PHP, so `in:1,2` finds it. An item of
    // a list that has nothing to send still has its place.
    "api.any(query: {'n': 2.0, 'half': -0.5, 'notes': [{'by': null}, "
        "{'by': 'x', 'at': null}], 'sets': [[], {}, [1]], 'none': [], "
        "'nothing': {}})": {
      'n': '2',
      'half': '-0.5',
      'notes': [
        {'by': ''},
        {'by': 'x'},
      ],
      'sets': [
        '',
        '',
        ['1'],
      ],
    },
    // But an empty list is a null there, so it has one only where it must:
    // before an item that is sent, and where nothing else is beside it.
    "api.any(query: {'sets': [[1], [], [[], {}]], 'none': [[], {'tags': []}], "
        "'notes': [{'by': null, 'tags': []}, {'tags': [], 'of': [[]]}, "
        "{'by': 'x', 'tags': []}, {'tags': []}], 'sizes': [4, null]})": {
      'sets': [
        ['1'],
      ],
      'notes': [
        {'by': ''},
        {'tags': '', 'of': ''},
        {'by': 'x'},
      ],
      'sizes': ['4', ''],
    },
    "api.scans(scan: http.MultipartFile.fromBytes('scan', [1], "
        "filename: 'a.txt'), tags: ['x', 'y'], public: false, "
        "places: {'home': [1.5, 2]})": {
      'tags': ['x', 'y'],
      'public': '0',
      'places': {
        'home': ['1.5', '2'],
      },
    },
  };

  test('lists and maps arrive as the app gave them', () async {
    final app = Application.configure()
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withMiddleware(
          (middleware) => middleware.use(const <Middleware>[
            TrimStringsMiddleware(),
            ConvertEmptyStringsToNullMiddleware(),
          ]),
        )
        .withRouting(
          api: (router) {
            router
                .get('/search', (request) => request.validated())
                .name('search')
                .rules(const {
                  'ids': 'required|array',
                  'ids.*': 'integer',
                  'sizes': 'array',
                  'sizes.*': 'nullable|integer',
                  'active': 'required|boolean|in:1',
                  'words': 'array',
                  'words.*': 'string',
                  'filter': 'array',
                });
            router.get('/any', (request) => request.queryInput).name('any');
            router
                .post(
                  '/scans',
                  (request) => request.validated().except(const ['scan']),
                )
                .name('scans')
                .rules(const {
                  'scan': 'required|file',
                  'tags': 'required|array',
                  'tags.*': 'string',
                  'public': 'boolean',
                  'places': 'array',
                });
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    final engine = ServerEngine(
      app,
      const ServeOptions(host: '127.0.0.1', port: 0, handleSignals: false),
      kernel: app.kernel,
      logger: Logger(minimumLevel: LogLevel.emergency),
    );
    await engine.start();
    addTearDown(engine.stop);

    final dir = Directory.systemTemp.createTempSync('client_query');
    addTearDown(() => deleteTempDirectory(dir));
    final client = generateClient(
      routesUnder(app.router.routes, '/api'),
      packageName: 'app_client',
      baseUrl: 'http://127.0.0.1:${engine.port}',
    );
    await writeClient(client, dir.path);
    final program = File(p.join(dir.path, 'bin', 'call.dart'));
    await program.create(recursive: true);
    await program.writeAsString('''
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../lib/app_client.dart';

Future<Object?> told(Future<Object?> answer) async {
  try {
    return await answer;
  } catch (error) {
    return '\$error';
  }
}

Future<void> main() async {
  final api = AppClient(baseUrl: 'http://127.0.0.1:${engine.port}');
  print(jsonEncode([
${calls.keys.map((call) => '    await told($call),\n').join()}  ]));
}
''');
    // This workspace has `http`, all that the client needs: no `pub get`.
    final result = await Process.run(
      Platform.resolvedExecutable,
      ['--packages=${Isolate.packageConfigSync!.toFilePath()}', program.path],
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    );
    expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
    expect(jsonDecode('${result.stdout}'), calls.values.toList());
  });
}
