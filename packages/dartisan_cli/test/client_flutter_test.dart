import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';

/// The server rules of `POST /api/signup`; [taken] is the server-only part.
final Rule taken = ClosureRule(
  (c) => c.value == 'taken@daravel.dev' ? 'The email is taken.' : null,
  name: 'available',
);

Map<String, Object> signupRules({bool serverOnly = true}) => {
  'name': 'required|string|min:2|max:20',
  'email': ['required', 'email', if (serverOnly) taken],
  'age': 'nullable|integer|between:18,99',
  'role': 'required|in:admin,editor',
  'code': 'sometimes|digits:4',
  'slug': 'required|alpha_dash|lowercase|starts_with:a,b',
  'website': 'nullable|url',
  'password': [
    Rules.required(),
    Rules.password(min: 8, mixedCase: true, numbers: true),
    Rules.confirmed(),
  ],
  'tags.*': 'string',
};

/// The rules of `POST /api/avatar`: a file field and a text field.
const Map<String, Object> avatarRules = {
  'avatar': 'required|file|max:100',
  'caption': 'nullable|string',
};

/// The rules of `POST /api/documents`: optional files with size rules.
const Map<String, Object> documentRules = {
  'title': 'required|string',
  'scan': 'sometimes|file|size:2',
  'doc': 'nullable|file|between:1,3',
  'thumb': 'nullable|file|min:1',
};

/// The rules of `POST /api/invoices`: a field only some requests need.
const Map<String, Object> invoiceRules = {
  'kind': 'required|string',
  'vat': 'exclude_unless:kind,company|required|string',
  'company': 'exclude_unless:kind,company|array',
  'company.name': 'required|string',
};

/// Fields that have to be sent, also as null: in a JSON body, in the query
/// and next to a file.
const Map<String, Object> noteRules = {
  'title': 'required|string',
  'note': 'present|nullable|string',
  'stars': 'present|nullable|integer',
  'extra': 'nullable|string',
};
const Map<String, Object> scanRules = {
  ...noteRules,
  'scan': 'required|file',
  'back': 'present|nullable|file',
};

const Map<String, String> signupAttributes = {'email': 'email address'};
const Map<String, String> signupMessages = {'name.min': 'Name is too short.'};

final class SignupRequest extends FormRequest {
  const SignupRequest();
  @override
  Map<String, Object> rules(Request request) => signupRules();
  @override
  Map<String, String> attributes() => signupAttributes;
  @override
  Map<String, String> messages() => signupMessages;
}

const Map<String, Object?> accountSchema = {
  'type': 'object',
  'required': ['id', 'name', 'role'],
  'properties': {
    'id': {'type': 'integer'},
    'name': {'type': 'string'},
    'role': {'type': 'string'},
    'score': {'type': 'number'},
    'created_at': {
      'type': ['string', 'null'],
      'format': 'date-time',
    },
    'address': {
      'type': 'object',
      'properties': {
        'city': {'type': 'string'},
      },
    },
    'labels': {
      'type': 'array',
      'items': {'type': 'string'},
    },
  },
};

Map<String, Object?> account(int id) => {
  'id': id,
  'name': 'Account $id',
  'role': 'admin',
  'score': 1.5,
  'created_at': '2026-10-26T08:00:00.000Z',
  'address': {'city': 'Singaraja'},
  'labels': ['a', 'b'],
};

void routes(Router r) {
  r
      .post('/signup', (request) async {
        final data = request.validated().toMap();
        return Response.json({
          'data': {...account(1), 'name': data['name']},
        }, status: 201);
      })
      .name('accounts.signup')
      .validates(const SignupRequest())
      .returns(accountSchema, name: 'Account');
  r
      .get('/accounts', (request) async {
        final page = int.parse(request.query['page'] ?? '1');
        return Response.json({
          'data': [account(page * 10), account(page * 10 + 1)],
          'links': {
            'first': '/api/accounts?page=1',
            'last': '/api/accounts?page=3',
            'prev': null,
            'next': '/api/accounts?page=${page + 1}',
          },
          'meta': {
            'current_page': page,
            'from': 1,
            'last_page': 3,
            'path': '/api/accounts',
            'per_page': 2,
            'to': 2,
            'total': 6,
            'search': request.query['search'],
          },
        });
      })
      .name('accounts.index')
      .rules({'search': 'nullable|string|max:10'})
      .returns(accountSchema, name: 'Account', shape: .paginated);
  r
      .get(
        '/accounts/{id}',
        (request) async =>
            Response.json({'data': account(request.param<int>('id'))}),
      )
      .name('accounts.show')
      .whereNumber('id')
      .returns(accountSchema, name: 'Account');
  r
      .post('/avatar', (request) async {
        final file = await request.file('avatar');
        return Response.json({
          'size': file?.size,
          'caption': await request.input<String>('caption'),
        });
      })
      .name('accounts.avatar')
      .rules(avatarRules)
      .idempotent();
  r
      .post('/documents', (request) async {
        return Response.json({
          for (final key in ['scan', 'doc', 'thumb'])
            key: (await request.file(key))?.size,
        });
      })
      .name('documents.store')
      .rules(documentRules);
  r
      .post(
        '/invoices',
        (request) => Response.json(request.validated().toMap()),
      )
      .name('invoices.store')
      .rules(invoiceRules);
  Response echo(Request request) => Response.json({
    for (final MapEntry(:key, :value) in request.validated().toMap().entries)
      key: value is UploadedFile ? value.size : value,
  });
  r.post('/notes', echo).name('notes.store').rules(noteRules);
  r.get('/notes', echo).name('notes.index').rules(noteRules);
  r.post('/scans', echo).name('scans.store').rules(scanRules);
  r
      .get(
        '/tags',
        (_) async => Response.json({
          'data': [
            {'name': 'dart'},
            {'name': 'laravel'},
          ],
        }),
      )
      .name('tags')
      .returns({
        'type': 'object',
        'properties': {
          'name': {'type': 'string'},
        },
      }, shape: .collection);
  r.get(
    '/events',
    (_) => Response.sse(
      Stream<Object?>.fromIterable([
        {'n': 1},
        const SseEvent('two', event: 'status', id: '2'),
      ]),
      heartbeat: null,
    ),
  );
  r.ws('/rooms/{room}', (socket, request) {
    socket.add('joined ${request.param<String>('room')}');
  });
  r
      .get('/class', (_) async => Response.json({'ok': true}))
      .name('class.default');
  r
      .delete('/accounts/{id}', (_) async => Response.noContent())
      .name('accounts.destroy')
      .whereNumber('id')
      .returns(const <String, Object?>{}, status: 204);
  // A titled schema inside another response is the same model class.
  r
      .get(
        '/session',
        (_) async => Response.json({'account': account(5), 'token': 't'}),
      )
      .name('session')
      .returns(const {
        'title': 'Session',
        'type': 'object',
        'required': ['account', 'token'],
        'properties': {
          'account': {...accountSchema, 'title': 'Account'},
          'token': {'type': 'string'},
        },
      }, shape: .raw);
  // Files: declared with returnsFile, or inferred from a binary schema.
  const xlsx =
      'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet';
  r
      .get(
        '/reports/{id}',
        (request) async => Response.bytes(
          [1, 2, 3, request.param<int>('id')],
          contentType: xlsx,
          headers: {
            'content-disposition': contentDisposition('laporan é.xlsx'),
          },
        ),
      )
      .name('reports.download')
      .whereNumber('id')
      .returnsFile(contentType: xlsx);
  r
      .get(
        '/template',
        (_) async =>
            Response.bytes([9], contentType: 'application/octet-stream'),
      )
      .name('reports.template')
      .returns(RouteResponse.binarySchema, shape: .raw);
  // Nullable titled objects: `oneOf [X, null]` and `type: [object, null]`.
  r
      .get(
        '/sign-in',
        (_) async => Response.json({
          'token': 't',
          'session': {'access_token': 'a'},
          'tenant': null,
        }),
      )
      .name('signIn')
      .returns(const {
        'title': 'SignIn',
        'type': 'object',
        'required': ['token', 'session', 'tenant'],
        'properties': {
          'token': {'type': 'string'},
          'session': {
            'oneOf': [
              {
                'title': 'MembershipSession',
                'type': 'object',
                'required': ['access_token'],
                'properties': {
                  'access_token': {'type': 'string'},
                },
              },
              {'type': 'null'},
            ],
          },
          'tenant': {
            'title': 'Tenant',
            'type': ['object', 'null'],
            'properties': {
              'name': {'type': 'string'},
            },
          },
        },
      }, shape: .raw);
}

Application buildApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'APP_NAME': 'Client Test',
        })
        .withRouting(
          web: (r) => r.get('/home', (_) => Response.text('hi')),
          api: routes,
        )
        .create();

void main() {
  late Application app;
  late GeneratedClient client;

  setUpAll(() async {
    app = buildApp();
    await app.boot();
    client = generateClient(
      routesUnder(app.router.routes, '/api'),
      packageName: 'app_client',
      baseUrl: 'http://127.0.0.1:8000',
      title: 'Client Test',
      states: clientStates.toSet(),
    );
  });

  tearDownAll(() => app.shutdown());

  String file(String path) => client.files[path]!;

  test('only API routes, grouped by route name', () {
    final api = file('lib/src/api.dart');
    expect(api, isNot(contains('/home')));
    expect(api, contains('final class AppClient extends DaravelClient'));
    expect(api, contains('late final AccountsApi accounts'));
    // `class.default`: reserved words get a suffix.
    expect(api, contains('late final ClassValueApi classValue'));
    expect(api, contains('defaultValue('));
    // A one-segment name is a method on the client itself.
    expect(api, contains('Future<List<TagsItem>> tags('));
    expect(client.operations, 18);
  });

  test('typed signatures from rules, path constraints and responses', () {
    final api = file('lib/src/api.dart');
    expect(
      api,
      contains(
        'Future<Account> signup({required String name, required String email, '
        'int? age, required String role, String? code, required String slug, '
        'String? website, required String password, '
        'required String passwordConfirmation, List<String>? tags})',
      ),
    );
    expect(
      api,
      contains('Future<ApiPage<Account>> index({String? search, int? page})'),
    );
    expect(api, contains('Future<Account> show(int id, '));
    expect(
      api,
      contains("'/api/accounts/\${Uri.encodeComponent(id.toString())}'"),
    );
    // Files go as multipart parts.
    expect(
      api,
      contains(
        'avatar({required http.MultipartFile avatar, String? caption, '
        'String? idempotencyKey, RetryPolicy? retry})',
      ),
    );
    expect(api, contains('files: input.files'));
  });

  test('WebSocket routes become URLs, SSE routes plain calls', () {
    final api = file('lib/src/api.dart');
    expect(
      api,
      contains(
        'Uri socketRoomsByRoom(String room) => '
        "webSocketUri('/api/rooms/\${Uri.encodeComponent(room.toString())}');",
      ),
    );
    expect(api, contains('getEvents('));
  });

  test('models decode dates, nested objects and lists', () {
    final models = file('lib/src/models.dart');
    expect(models, contains('final class Account {'));
    expect(models, contains('final DateTime? createdAt;'));
    expect(
      models,
      contains("map['created_at'] == null ? null : DateTime.parse("),
    );
    expect(models, contains('final AccountAddress? address;'));
    expect(models, contains('final List<String>? labels;'));
    expect(models, contains("'created_at': createdAt?.toIso8601String()"));
    expect(models, contains('final class TagsItem {'));
    // `title`: one Account class, reused inside Session.
    expect('final class Account {'.allMatches(models), hasLength(1));
    expect(models, contains('final Account account;'));
    expect(models, isNot(contains('SessionAccount')));
  });

  test('nullable titled objects are their model, nullable', () {
    final models = file('lib/src/models.dart');
    expect(models, contains('final class MembershipSession {'));
    expect(models, contains('final MembershipSession? session;'));
    expect(
      models,
      contains("map['session'] == null ? null : MembershipSession.fromJson("),
    );
    expect(models, contains("'session': session?.toJson()"));
    // An already decoded value passes through, so code that still wraps
    // the field in `fromJson` (it was `Object?`) keeps working.
    expect(
      models,
      contains(
        '    if (json is MembershipSession) {\n'
        '      return json;\n'
        '    }\n',
      ),
    );
    expect(models, contains('final class Tenant {'));
    expect(models, contains('final Tenant? tenant;'));
    expect(file('lib/src/api.dart'), contains('Future<SignIn> signIn('));
  });

  test('file responses return ApiFile through download()', () {
    final api = file('lib/src/api.dart');
    expect(api, contains('Future<ApiFile> download(int id, '));
    expect(api, contains('Future<ApiFile> template('));
    expect(
      api,
      contains(
        "return _client.download('GET', "
        "'/api/reports/\${Uri.encodeComponent(id.toString())}'",
      ),
    );
    expect(api, isNot(contains('Future<Object?> template(')));
  });

  test('pages are ApiPage, so Flutter apps need no `hide Page`', () {
    final runtime = file('lib/src/runtime.dart');
    expect(runtime, contains('final class ApiPage<T> {'));
    // Nor under its old name, which 1.31 removed (#843).
    expect(runtime, isNot(matches(RegExp(r'\b(class|typedef) Page\b'))));
  });

  test('204 responses are Future<void>', () {
    final api = file('lib/src/api.dart');
    expect(api, contains('Future<void> destroy(int id, '));
    expect(api, contains("await _client.send('DELETE', "));
  });

  test('validators carry the server messages and name server-only rules', () {
    final inputs = file('lib/src/inputs.dart');
    expect(inputs, contains('final class AccountsSignupInput {'));
    // The FormRequest's attribute name and custom message.
    expect(inputs, contains("'The email address field is required.'"));
    expect(inputs, contains("'Name is too short.'"));
    expect(inputs, contains('static String? validateEmail(Object? value'));
    expect(
      inputs,
      contains('Checked by the server only: `email`: available; `tags.*`.'),
    );
    expect(client.notes, contains(contains('server-only rules')));
  });

  test('a file field is validated as the file, its size in kilobytes', () {
    final inputs = file('lib/src/inputs.dart');
    final avatar = inputs.substring(
      inputs.indexOf('/// Input of `POST /api/avatar`'),
    );
    // validate() sees the file, which toJson() (the body) leaves out.
    expect(
      avatar,
      contains(
        'validate() => validateAll(rules, {\n'
        '        ...toJson(),\n'
        "        'avatar': avatar,\n"
        '      });',
      ),
    );
    // `max:100` on a file: the server's kilobytes message.
    expect(
      avatar,
      contains(
        "'file': 'The avatar field must not be greater than 100 kilobytes.'",
      ),
    );
    expect(avatar, contains('Checked by the server only: `avatar`: file.'));
    // Optional files: left out when null, in code Dart 3.6 compiles (no
    // null-aware elements), in the parts and in what validate() checks.
    final documents = inputs.substring(
      inputs.indexOf('/// Input of `POST /api/documents`'),
    );
    expect(documents, contains('        if (doc case final doc?) doc,\n'));
    expect(documents, contains("        if (doc != null) 'doc': doc,\n"));
    expect(documents, isNot(contains('?doc')));
    expect(
      documents,
      allOf(
        contains("'file': 'The scan field must be 2 kilobytes.'"),
        contains("'file': 'The doc field must be between 1 and 3 kilobytes.'"),
        contains("'file': 'The thumb field must be at least 1 kilobytes.'"),
      ),
    );
    // Fields without a file keep their messages as they were.
    expect(
      inputs.substring(0, inputs.indexOf(avatar)),
      isNot(contains("'file':")),
    );
  });

  test('a field that can be excluded: optional, checked by the server', () {
    final inputs = file('lib/src/inputs.dart');
    final invoice = inputs.substring(
      inputs.indexOf('/// Input of `POST /api/invoices`'),
      inputs.indexOf('final class InvoicesStoreInput'),
    );
    expect(
      file('lib/src/api.dart'),
      contains(
        'store({required String kind, String? vat, '
        'Map<String, Object?>? company})',
      ),
    );
    expect(
      invoice,
      contains(
        'Checked by the server only: `vat`: exclude_unless, required, string; '
        '`company`: exclude_unless, array; `company.name`: required, string.',
      ),
    );
  });

  test('present|nullable is sent, also when it is null', () {
    final inputs = file('lib/src/inputs.dart');
    String body(String name) {
      final input = inputs.substring(inputs.indexOf('final class $name {'));
      return input.substring(
        input.indexOf('toJson() => {'),
        input.indexOf('};'),
      );
    }

    expect(body('NotesStoreInput'), contains("        'note': note,\n"));
    // The query and a multipart body have no null: an empty text is one.
    expect(body('NotesIndexInput'), contains("        'note': note ?? '',\n"));
    expect(body('ScansStoreInput'), contains("        'note': note ?? '',\n"));
    expect(
      body('ScansStoreInput'),
      contains("        if (back == null) 'back': '',\n"),
    );
    for (final name in [
      'NotesStoreInput',
      'NotesIndexInput',
      'ScansStoreInput',
    ]) {
      expect(
        body(name),
        contains("        if (extra != null) 'extra': extra,"),
      );
    }
  });

  test('state adapters: providers, cubits, blocs and their dependencies', () {
    expect(
      file('pubspec.yaml'),
      allOf(contains('bloc: ^9.0.0'), contains('riverpod: ^3.0.0')),
    );
    expect(
      file('lib/app_client.dart'),
      allOf(
        contains("export 'src/providers.dart';"),
        contains("export 'src/cubits.dart';"),
        contains("export 'src/blocs.dart';"),
        contains("export 'src/remote_state.dart';"),
      ),
    );
    final providers = file('lib/src/providers.dart');
    expect(
      providers,
      contains('final appClientProvider = Provider<AppClient>'),
    );
    // GETs only; several parameters make a record argument.
    expect(
      providers,
      contains(
        'final accountsIndexProvider = FutureProvider.autoDispose\n'
        '    .family<ApiPage<Account>, ({String? search, int? page})>(',
      ),
    );
    expect(providers, contains('.family<Account, int>('));
    expect(providers, isNot(contains('signupProvider')));
    final cubits = file('lib/src/cubits.dart');
    expect(
      cubits,
      contains(
        'final class AccountsSignupCubit extends Cubit<RemoteState<Account>>',
      ),
    );
    expect(cubits, contains('Future<void> submit({'));
    expect(cubits, contains('Future<void> load(int id) =>'));
    // A 204 is a RemoteState<void>.
    expect(cubits, contains('Cubit<RemoteState<void>>'));
    final blocs = file('lib/src/blocs.dart');
    expect(blocs, contains('final class AccountsShowRequested {'));
    expect(
      blocs,
      contains(
        'final class AccountsShowBloc extends '
        'Bloc<AccountsShowRequested, RemoteState<Account>> {',
      ),
    );
  });

  test('no adapters: no adapter files or dependencies', () {
    final plain = generateClient(
      routesUnder(app.router.routes, '/api'),
      packageName: 'app_client',
      baseUrl: 'x',
    );
    expect(plain.files.keys, isNot(contains('lib/src/providers.dart')));
    expect(plain.files['pubspec.yaml'], isNot(contains('riverpod')));
  });

  test('watch regenerates on a saved source, not on other files', () async {
    final root = await Directory.systemTemp.createTemp('client_watch_');
    addTearDown(() => deleteTempDirectory(root));
    for (final dir in ['routes', 'lib', 'out']) {
      Directory(p.join(root.path, dir)).createSync();
    }
    final runs = StreamController<void>.broadcast();
    addTearDown(runs.close);
    var count = 0;
    final watcher = ClientWatcher(
      root: root.path,
      exclude: p.join(root.path, 'out'),
      debounce: const Duration(milliseconds: 50),
      out: StringBuffer(),
      regenerate: () async {
        count++;
        runs.add(null);
        return 0;
      },
    );
    await watcher.start();
    addTearDown(watcher.stop);
    final next = runs.stream.first.timeout(const Duration(seconds: 10));
    File(p.join(root.path, 'routes', 'api.dart')).writeAsStringSync('// x');
    await next;
    expect(count, 1);
    // macOS (FSEvents) can deliver one save in two batches about a second
    // apart, which is a second run; let them settle before the baseline.
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    final settled = count;
    // Not Dart, or inside the generated package: ignored.
    File(p.join(root.path, 'lib', 'notes.txt')).writeAsStringSync('x');
    Directory(p.join(root.path, 'lib', 'out')).createSync();
    File(p.join(root.path, 'out', 'api.dart')).writeAsStringSync('// y');
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    expect(count, settled);
  });

  group(
    'generated package (pub get, analyze, run against a server)',
    () {
      late ServerEngine engine;
      late Directory dir;

      setUpAll(() async {
        engine = ServerEngine(
          app,
          const ServeOptions(host: '127.0.0.1', port: 0, handleSignals: false),
          kernel: app.kernel,
          logger: Logger(minimumLevel: LogLevel.critical),
        );
        await engine.start();
        dir = await Directory.systemTemp.createTemp('client_flutter_');
        await writeClient(client, dir.path);
        await File(p.join(dir.path, 'bin', 'parity.dart'))
            .create(recursive: true);
        await File(p.join(dir.path, 'bin', 'parity.dart')).writeAsString(
          '$_program\n'
          'const List<List<int?>> documentCases = '
          '${jsonEncode(_documentCases)};\n',
        );
      });

      tearDownAll(() async {
        await engine.stop();
        try {
          await dir.delete(recursive: true);
        } on FileSystemException {
          // Windows may still hold a file; the temp folder is cleaned later.
        }
      });

      Future<ProcessResult> dart(List<String> args) => Process.run(
        Platform.resolvedExecutable,
        args,
        workingDirectory: dir.path,
      );

      test('a client without paginators or uploads analyzes clean', () async {
        // Like a new project's auth routes: the adapters use no runtime type.
        final small = Application.configure(basePath: Directory.systemTemp.path)
            .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
            .withRouting(
              api: (r) {
                r
                    .post('/login', (_) async => Response.json(const {}))
                    .name('auth.login')
                    .rules({'email': 'required|email'})
                    .returns(accountSchema, name: 'Account', shape: .raw);
                r
                    .get('/me', (_) async => Response.json(const {}))
                    .name('auth.me')
                    .returns(accountSchema, name: 'Account');
              },
            )
            .create();
        await small.boot();
        addTearDown(small.shutdown);
        final out = await Directory.systemTemp.createTemp('client_small_');
        addTearDown(() async {
          try {
            await out.delete(recursive: true);
          } on FileSystemException {
            // Windows may still hold a file.
          }
        });
        await writeClient(
          generateClient(
            routesUnder(small.router.routes, '/api'),
            packageName: 'app_client',
            baseUrl: 'http://127.0.0.1:8000',
            states: clientStates.toSet(),
          ),
          out.path,
        );
        Future<ProcessResult> run(List<String> args) => Process.run(
          Platform.resolvedExecutable,
          args,
          workingDirectory: out.path,
        );
        final get = await run(['pub', 'get']);
        expect(get.exitCode, 0, reason: '${get.stdout}${get.stderr}');
        final analyze = await run(['analyze', '--fatal-infos']);
        expect(analyze.exitCode, 0, reason: '${analyze.stdout}');
      }, timeout: const Timeout(Duration(minutes: 2)));

      test('analyzes clean and matches the server', () async {
        final get = await dart(['pub', 'get']);
        expect(get.exitCode, 0, reason: '${get.stdout}${get.stderr}');
        final analyze = await dart(['analyze', '--fatal-infos']);
        expect(analyze.exitCode, 0, reason: '${analyze.stdout}');

        final cases = _cases();
        final casesFile = File(p.join(dir.path, 'cases.json'));
        await casesFile.writeAsString(jsonEncode(cases));
        final run = await dart([
          'run',
          'bin/parity.dart',
          casesFile.path,
          'http://127.0.0.1:${engine.port}',
        ]);
        expect(run.exitCode, 0, reason: '${run.stdout}${run.stderr}');
        final out = jsonDecode(
          const LineSplitter().convert('${run.stdout}').last,
        ) as Map<String, Object?>;

        // Client-side validation == the server's Validator, message for
        // message (the server-only rule left out on both sides).
        final client = (out['validate']! as List<Object?>);
        for (var i = 0; i < cases.length; i++) {
          final server = await Validator(
            cases[i],
            signupRules(serverOnly: false),
            attributes: signupAttributes,
            messages: signupMessages,
          ).run();
          expect(client[i], server, reason: 'case $i: ${jsonEncode(cases[i])}');
        }
        // Not vacuous: the invalid case fails on every checkable field.
        expect(
          (client[2]! as Map).keys,
          unorderedEquals([
            'name',
            'email',
            'age',
            'role',
            'code',
            'slug',
            'website',
            'password',
          ]),
        );
        expect(((client[2]! as Map)['slug'] as List).length, 3);
        printOnFailure(const JsonEncoder.withIndent('  ').convert(client[2]));
        expect(out['field'], 'Name is too short.');
        expect(out['confirmed'], [
          'The password field confirmation does not match.',
        ]);

        // Against the running server.
        expect(out['created'], containsPair('name', 'Teo'));
        expect(out['createdAt'], '2026-10-26T08:00:00.000Z');
        expect((out['errors422']! as Map)['email'], ['The email is taken.']);
        expect(out['page'], [2, 3, 6, true, 20, 'Singaraja']);
        expect(out['show'], 7);
        expect(out['tags'], ['dart', 'laravel']);
        expect(out['events'], [
          ['update', '{"n":1}'],
          ['status', 'two', '2'],
        ]);
        expect(out['ws'], 'joined lobby');
        expect(out['avatar'], {'size': 3, 'caption': 'hi'});
        // A file input validates against the file, as the server does.
        final avatars = out['avatarValidate']! as List<Object?>;
        final avatarCases = <Map<String, Object?>>[
          {
            'avatar': UploadedFile.fake.withContent('a.png', [1, 2, 3]),
          },
          {'avatar': UploadedFile.fake.create('a.png', kilobytes: 100)},
          {
            'avatar': UploadedFile.fake.withContent(
              'a.png',
              List.filled(100 * 1024 + 1, 0),
            ),
          },
          {'caption': 'hi'},
        ];
        for (var i = 0; i < avatarCases.length; i++) {
          final server = await Validator(avatarCases[i], avatarRules).run();
          expect(avatars[i], server, reason: 'avatar case $i');
        }
        expect(avatars.take(2), everyElement(isEmpty));
        expect(avatars[2], {
          'avatar': [
            'The avatar field must not be greater than 100 kilobytes.',
          ],
        });
        expect(avatars[3], {
          'avatar': ['The avatar field is required.'],
        });
        expect(out['avatarField'], [
          'The avatar field is required.',
          null,
          'The avatar field must not be greater than 100 kilobytes.',
        ]);
        // The server refuses the request without these fields.
        for (final (rules, name) in [
          (noteRules, 'note'),
          (noteRules, 'noteQuery'),
          (scanRules, 'scan'),
        ]) {
          final without = await Validator({
            'title': 't',
            'scan': UploadedFile.fake.withContent('a.pdf', [1]),
          }, rules).run();
          expect(without.keys, containsAll(['note', 'stars']));
          expect(out[name], containsPair('note', isIn([null, ''])));
        }
        expect(out['noteValidate'], [isEmpty, isEmpty]);
        expect(out['noteSet'], {'title': 't', 'note': 'n', 'stars': 2});
        // What the server ignores is not asked for on the device.
        expect(out['invoiceValidate'], isEmpty);
        expect(out['invoice'], {'kind': 'private'});
        expect(out['invoice422'], ['vat', 'company.name']);
        // Optional files: absent ones are skipped, min, between and size
        // count kilobytes; the same messages as the server.
        final documents = out['documentsValidate']! as List<Object?>;
        expect(documents, hasLength(_documentCases.length));
        for (var i = 0; i < _documentCases.length; i++) {
          final server = await Validator({
            'title': 't',
            for (final (j, key) in ['scan', 'doc', 'thumb'].indexed)
              if (_documentCases[i][j] case final length?)
                key: UploadedFile.fake.withContent(
                  '$key.pdf',
                  List.filled(length, 0),
                ),
          }, documentRules).run();
          expect(documents[i], server, reason: 'document case $i');
        }
        expect(documents.take(2), everyElement(isEmpty));
        expect(documents[2], {
          'scan': ['The scan field must be 2 kilobytes.'],
          'doc': ['The doc field must be between 1 and 3 kilobytes.'],
          'thumb': ['The thumb field must be at least 1 kilobytes.'],
        });
        expect(out['documents'], {'scan': null, 'doc': 1024, 'thumb': null});
        expect(out['report'], [
          [1, 2, 3, 4],
          'laporan é.xlsx',
          'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
        ]);
        expect(out['template'], [
          [9],
          null,
        ]);
        expect(out['disposition'], [
          null,
          null,
          'a.xlsx',
          'a "b"; c.csv',
          'x',
          'y',
        ]);
        expect(out['session'], 5);
        expect(out['signIn'], 'a');
        expect(out['cubit'], 7);
        expect(out['cubit422'], 'The email is taken.');
        expect(out['bloc'], 8);
        expect(out['riverpod'], 9);
        expect(out['riverpodPage'], 3);
        expect(out['unauthenticated'], isNull);
      }, timeout: const Timeout(Duration(minutes: 3)));
    },
    skip: Platform.environment['DARAVEL_E2E'] == '1'
        ? false
        : 'set DARAVEL_E2E=1 to run (pub get + analyze + run, ~40 s)',
  );
}

/// File lengths in bytes of `scan`, `doc` and `thumb` (`null`: absent),
/// at and around their kilobyte bounds.
const List<List<int?>> _documentCases = [
  [null, null, null],
  [2048, 1024, 1024],
  [2049, 3 * 1024 + 1, 1023],
  [2047, 3 * 1024, 5000],
];

/// Inputs covering each client-checkable rule, valid and invalid.
List<Map<String, Object?>> _cases() => [
  {},
  {
    'name': 'Teo',
    'email': 'teo@daravel.dev',
    'role': 'admin',
    'slug': 'abc',
    'password': 'Secret123',
    'password_confirmation': 'Secret123',
  },
  {
    'name': 'T',
    'email': 'not-an-email',
    'age': 12,
    'role': 'owner',
    'code': '12',
    'slug': 'Zed!',
    'website': 'ftp://x',
    'password': 'short',
    'password_confirmation': 'other',
  },
  {
    'name': 'x' * 21,
    'email': '  ',
    'age': '42',
    'role': 'editor',
    'code': 'abcd',
    'slug': 'b-ok_1',
    'website': 'https://daravel.dev',
    'password': 'alllowercase1',
    'password_confirmation': 'alllowercase1',
  },
  {
    'name': 42,
    'email': 'a@b.co',
    'age': null,
    'role': 'admin',
    'slug': 'cat',
    'website': null,
    'password': 'NoDigitsHere',
    'password_confirmation': 'NoDigitsHere',
  },
  {
    'name': ['a', 'b', 'c'],
    'email': 'a@b.co',
    'age': 100.0,
    'role': 'admin',
    'code': 1234,
    'slug': 'b',
    'password': 12345678,
  },
];

/// Runs inside the generated package: the validators on the cases, then
/// every kind of operation against the server.
const String _program = r'''
import 'dart:convert';
import 'dart:io';

import 'package:app_client/app_client.dart';
import 'package:http/http.dart' as http;
import 'package:riverpod/riverpod.dart';

Future<void> main(List<String> args) async {
  final cases = (jsonDecode(File(args[0]).readAsStringSync()) as List<Object?>)
      .cast<Map<String, Object?>>();
  http.MultipartFile? part(String key, int? length) => length == null
      ? null
      : http.MultipartFile.fromBytes(key, List.filled(length, 1), filename: '$key.pdf');
  final out = <String, Object?>{
    'validate': [
      for (final data in cases) validateAll(AccountsSignupInput.rules, data),
    ],
    'field': AccountsSignupInput.validateName('T'),
    'confirmed': const AccountsSignupInput(
      name: 'Teo',
      email: 'teo@daravel.dev',
      role: 'admin',
      slug: 'abc',
      password: 'Secret123',
      passwordConfirmation: 'Secret124',
    ).validate()['password'],
    'avatarValidate': [
      for (final length in [3, 100 * 1024, 100 * 1024 + 1])
        AccountsAvatarInput(
          avatar: http.MultipartFile.fromBytes(
            'avatar',
            List.filled(length, 1),
            filename: 'a.png',
          ),
          caption: 'hi',
        ).validate(),
      validateAll(AccountsAvatarInput.rules, {'caption': 'hi'}),
    ],
    'documentsValidate': [
      for (final [scan, doc, thumb] in documentCases)
        DocumentsStoreInput(
          title: 't',
          scan: part('scan', scan),
          doc: part('doc', doc),
          thumb: part('thumb', thumb),
        ).validate(),
    ],
    'avatarField': [
      for (final length in [null, 3, 100 * 1024 + 1])
        AccountsAvatarInput.validateAvatar(
          length == null
              ? null
              : http.MultipartFile.fromBytes(
                  'avatar',
                  List.filled(length, 1),
                  filename: 'a.png',
                ),
        ),
    ],
  };

  final api = AppClient(baseUrl: args[1]);
  final created = await api.accounts.signup(
    name: 'Teo',
    email: 'teo@daravel.dev',
    role: 'admin',
    slug: 'abc',
    password: 'Secret123',
    passwordConfirmation: 'Secret123',
  );
  out['created'] = created.toJson();
  out['createdAt'] = created.createdAt?.toIso8601String();
  try {
    await api.accounts.signup(
      name: 'Teo',
      email: 'taken@daravel.dev',
      role: 'admin',
      slug: 'abc',
      password: 'Secret123',
      passwordConfirmation: 'Secret123',
    );
  } on ValidationException catch (e) {
    out['errors422'] = e.errors;
  }
  final page = await api.accounts.index(search: 'te', page: 2);
  out['page'] = [
    page.currentPage,
    page.lastPage,
    page.total,
    page.hasMorePages,
    page.items.first.id,
    page.items.first.address?.city,
  ];
  out['show'] = (await api.accounts.show(7)).id;
  out['tags'] = [for (final tag in await api.tags()) tag.name];
  out['events'] = [
    await for (final e in api.events('/api/events'))
      [e.event, e.data, if (e.id != null) e.id],
  ];
  final socket = await WebSocket.connect(
    api.socketRoomsByRoom('lobby').toString(),
    headers: await api.requestHeaders(),
  );
  out['ws'] = await socket.first;
  await socket.close();
  out['avatar'] = await api.accounts.avatar(
    avatar: http.MultipartFile.fromBytes('avatar', [1, 2, 3], filename: 'a.png'),
    caption: 'hi',
  );
  out['documents'] = await api.documents.store(
    title: 't',
    doc: part('doc', 1024),
  );
  out['note'] = await api.notes.store(title: 't');
  out['noteSet'] = await api.notes.store(title: 't', note: 'n', stars: 2);
  out['noteQuery'] = await api.notes.index(title: 't');
  out['scan'] = await api.scans.store(title: 't', scan: part('scan', 3)!);
  out['noteValidate'] = [
    const NotesStoreInput(title: 't').validate(),
    ScansStoreInput(title: 't', scan: part('scan', 3)!).validate(),
  ];
  out['invoiceValidate'] = const InvoicesStoreInput(kind: 'private').validate();
  out['invoice'] = await api.invoices.store(kind: 'private');
  try {
    await api.invoices.store(kind: 'company');
  } on ValidationException catch (e) {
    out['invoice422'] = e.errors.keys.toList();
  }
  await api.accounts.destroy(3);
  final report = await api.reports.download(4);
  out['report'] = [report.bytes, report.filename, report.contentType];
  out['template'] = [(await api.reports.template()).bytes, (await api.reports.template()).filename];
  out['disposition'] = [
    dispositionFilename(null),
    dispositionFilename('attachment'),
    dispositionFilename('attachment; filename=a.xlsx'),
    dispositionFilename(r'attachment; filename="a \"b\"; c.csv"'),
    dispositionFilename("attachment; filename*=UTF-8''%E0%A4; filename=x"),
    dispositionFilename("attachment; filename*=UTF-8''%ZZ; filename=y"),
  ];
  out['session'] = (await api.session()).account.id;
  // Code written when `session` was `Object?` still decodes it.
  final signIn = await api.signIn();
  out['signIn'] = MembershipSession.fromJson(signIn.session).accessToken;
  out['unauthenticated'] = await api.tokens.read();

  final cubit = AccountsShowCubit(api);
  await cubit.load(7);
  out['cubit'] = (cubit.state as RemoteData<Account>).data.id;
  final signup = AccountsSignupCubit(api);
  await signup.submit(
    name: 'Teo',
    email: 'taken@daravel.dev',
    role: 'admin',
    slug: 'abc',
    password: 'Secret123',
    passwordConfirmation: 'Secret123',
  );
  out['cubit422'] = (signup.state as RemoteError<Account>).validation?.first(
    'email',
  );
  final bloc = AccountsShowBloc(api)..add(const AccountsShowRequested(8));
  final loaded = await bloc.stream.firstWhere((s) => s is RemoteData<Account>);
  out['bloc'] = (loaded as RemoteData<Account>).data.id;
  final container = ProviderContainer(
    overrides: [appClientProvider.overrideWithValue(api)],
  );
  final show = container.listen(accountsShowProvider(9).future, (_, __) {});
  out['riverpod'] = (await show.read()).id;
  final index = container.listen(
    accountsIndexProvider((search: 'x', page: 3)).future,
    (_, __) {},
  );
  out['riverpodPage'] = (await index.read()).currentPage;
  container.dispose();
  await cubit.close();
  await signup.close();
  await bloc.close();
  api.close();
  print(jsonEncode(out));
}
''';
