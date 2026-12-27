import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';

final class _NumberResource extends JsonResource<int> {
  _NumberResource(super.resource);

  @override
  Map<String, Object?> toArray(Request? request) => {'n': resource};
}

/// The generated client reads the rows of an answer where the server writes
/// them, whatever `ResourceWrapping` says.
void main() {
  tearDown(() => ResourceWrapping.wrap('data'));

  const number = <String, Object?>{
    'type': 'object',
    'required': ['n'],
    'properties': {
      'n': {'type': 'integer'},
    },
  };
  ResourceCollection<int> rows(Object items) =>
      JsonResource.collection(items, _NumberResource.new);
  final answers = <ResponseShape, Responsable Function()>{
    .item: () => _NumberResource(1),
    .collection: () => rows([1, 2]),
    .paginated: () => rows(
      LengthAwarePaginator<int>(
        items: [1, 2],
        total: 3,
        perPage: 2,
        currentPage: 1,
      ),
    ),
    .simplePaginated: () => rows(
      SimplePaginator<int>(
        items: [1, 2],
        perPage: 2,
        currentPage: 1,
        hasMorePages: true,
      ),
    ),
    .cursorPaginated: () => rows(
      CursorPaginator<int>(
        items: [1, 2],
        perPage: 2,
        nextCursor: null,
        previousCursor: null,
      ),
    ),
  };

  test('the rows are read where the server writes them', () async {
    final names = <String>[];
    final functions = StringBuffer();
    final calls = StringBuffer();
    late GeneratedClient client;
    for (final wrapper in ['data', 'items', r"it's $1", null]) {
      wrapper == null
          ? ResourceWrapping.disable()
          : ResourceWrapping.wrap(wrapper);
      final app = Application.configure()
          .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
          .withRouting(
            api: (router) {
              for (final MapEntry(key: shape, value: answer)
                  in answers.entries) {
                router
                    .get('/${shape.name}', (_) => answer())
                    .name(shape.name)
                    .returns(number, name: 'Number', shape: shape);
              }
            },
          )
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      client = generateClient(
        routesUnder(app.router.routes, '/api'),
        packageName: 'app_client',
        baseUrl: 'http://127.0.0.1:8000',
      );
      final api = client.files['lib/src/api.dart']!;
      for (final shape in answers.keys) {
        final name = shape.name;
        // What the method makes of the decoded body.
        final convert = RegExp(
          '> $name\\([^]*?final json = [^;]*;\\s*return ([^;]*);',
        ).firstMatch(api)![1]!;
        final answer = await app.handle(Request.fake(path: '/api/$name'));
        final body = await answer.bodyText();
        functions.write(
          'Object? f${names.length}(Object? json) => $convert;\n',
        );
        calls.write(
          '    numbers(f${names.length}(jsonDecode(${_literal(body)}))),\n',
        );
        names.add('$name under $wrapper');
      }
    }

    final runtime = client.files['lib/src/runtime.dart']!;
    final models = client.files['lib/src/models.dart']!;
    final dir = Directory.systemTemp.createTempSync('client_wrapping');
    addTearDown(() => deleteTempDirectory(dir));
    final script = File(p.join(dir.path, 'main.dart'))
      ..writeAsStringSync('''
import 'dart:convert';

${runtime.substring(runtime.indexOf("/// A page from Laravel's `paginate()`"), runtime.indexOf('/// When and how often a request is sent again'))}
${models.replaceAll(RegExp(r"^import .*;$", multiLine: true), '')}
$functions
List<int> numbers(Object? answer) => switch (answer) {
  Number(:final n) => [n],
  List<Number>() => [for (final each in answer) each.n],
  ApiPage<Number>(:final items) ||
  SimplePage<Number>(:final items) ||
  CursorPage<Number>(:final items) => [for (final each in items) each.n],
  _ => throw StateError('\$answer'),
};

void main() {
  print(jsonEncode([
$calls  ]));
}
''');
    final result = await Process.run(Platform.resolvedExecutable, [
      script.path,
    ]);
    expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
    expect(
      Map.fromIterables(names, jsonDecode('${result.stdout}'.trim()) as List),
      {
        for (final name in names) name: name.startsWith('item ') ? [1] : [1, 2],
      },
    );
  });
}

String _literal(String text) =>
    "'${text.replaceAll(r'\', r'\\').replaceAll("'", r"\'").replaceAll(r'$', r'\$')}'";
