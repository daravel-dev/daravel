import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

import '../../daravel/test/support/temp_directory.dart';

/// The repository root, from where this package's library is rather than
/// the working directory: `dart test` runs the test files as isolates of
/// one process, so a working directory one of them moved would move this.
final String repoRoot = p.normalize(
  p.join(
    p.dirname(
      Isolate.resolvePackageUriSync(
        Uri.parse('package:dartisan_cli/dartisan_cli.dart'),
      )!.toFilePath(),
    ),
    '..',
    '..',
    '..',
  ),
);

void main() {
  late Directory root;
  late ProjectPaths paths;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('dartisan_s12_');
    await File(p.join(root.path, 'pubspec.yaml')).writeAsString('name: demo\n');
    await Directory(p.join(root.path, 'bootstrap')).create();
    paths = ProjectPaths.locate(root.path);
  });

  tearDown(() => deleteTempDirectory(root));

  group('stubs', () {
    test('renderStub fills known placeholders and keeps unknown ones', () {
      expect(
        renderStub('a {{ x }} {{y}} {{ z }}', {'x': '1', 'y': '2'}),
        'a 1 2 {{ z }}',
      );
    });

    test('every built-in stub renders without leftover placeholders', () {
      const values = {
        'class': 'Thing',
        'table': 'things',
        'softDeletes': '',
        'name': 'n',
        'model': 'Thing',
        'modelFile': 'thing',
        'modelImport': 'package:demo/app/models/thing.dart',
        // request.test (make:request --test)
        'file': 'thing_request',
        'function': 'thingFactory',
        'package': 'demo',
        'param': 'thing',
        'resource': 'things',
        'jobName': 'thing',
        'event': 'Happened',
        'eventFile': 'happened',
        'ruleName': 'thing',
        'signature': 'app:thing',
        'description': 'thing',
        'subject': 'Thing',
        'idType': 'int',
        'idParse': 'int.parse(raw)',
        // job.model (make:job --model)
        'imports': "import 'package:daravel/daravel.dart';",
        'params': 'required this.user',
        'fromJson': 'user: ModelRef<User>(() => User.definition, 1),',
        'fields': 'final ModelRef<User> user;',
        'tags': "'User:1'",
        'toJson': "'user': user.toJson(),",
        'dispatch': 'user: ModelRef.of(user)',
        'resolve': '// final user = await this.user.resolve();',
      };
      for (final entry in builtInStubs.entries) {
        expect(
          renderStub(entry.value, values),
          isNot(contains('{{')),
          reason: entry.key,
        );
      }
    });

    test('published stubs override the built-in templates', () {
      final gen = Generator(paths);
      final published = gen.publishStubs();
      expect(published.length, builtInStubs.length);
      expect(File(p.join(paths.stubs, 'model.stub')).existsSync(), isTrue);
      File(p.join(paths.stubs, 'event.stub'))
          .writeAsStringSync('// custom\nfinal class {{ class }} {}\n');
      gen.event('Shipped');
      expect(
        File(p.join(paths.events, 'shipped.dart')).readAsStringSync(),
        '// custom\nfinal class Shipped {}\n',
      );
      expect(Generator(paths).publishStubs().every((f) => f.skipped), isTrue);
    });
  });

  group('generators and registries', () {
    test('make:query-filter writes the filter and a map registry', () {
      final gen = Generator(paths)
        ..queryFilter('Post')
        ..queryFilter('ArticleQueryFilter');
      final filter = File(p.join(paths.queryFilters, 'post_query_filter.dart'))
          .readAsStringSync();
      expect(
        filter,
        contains('final class PostQueryFilter extends QueryFilter<Post> {'),
      );
      expect(filter, isNot(contains("import 'package:daravel/daravel.dart';")));
      expect(filter, contains("import 'package:demo/app/models/post.dart';"));
      final registry = File(paths.queryFiltersRegistry).readAsStringSync();
      expect(
        registry,
        contains("import 'package:daravel_teorion/daravel_teorion.dart';"),
      );
      expect(
        registry,
        contains(
          'final Map<Type, QueryFilter<Model> Function()> queryFilters = {',
        ),
      );
      expect(
        registry,
        contains(
          '  Post: PostQueryFilter.new,\n  Article: ArticleQueryFilter.new,\n  // </dartisan:entries>',
        ),
      );
      gen.queryFilter('AdminPost', model: 'Post');
      expect(
        File(p.join(paths.queryFilters, 'admin_post_query_filter.dart'))
            .existsSync(),
        isTrue,
      );
      final updatedRegistry = File(paths.queryFiltersRegistry)
          .readAsStringSync();
      expect('  Post: '.allMatches(updatedRegistry), hasLength(1));
      expect(updatedRegistry, isNot(contains('AdminPostQueryFilter')));
      expect(gen.warnings, hasLength(1));
      expect(gen.warnings.single, contains('already registers a query filter'));
    });

    test('make:query-filter --force knows its own entry when dart format has '
        'wrapped it', () {
      const model = 'ProfessionalContinuingEducationCertificate';
      Generator(paths).queryFilter(model);
      final registry = File(paths.queryFiltersRegistry);
      final wrapped = registry.readAsStringSync().replaceFirst(
        '  $model: ${model}QueryFilter.new,',
        '  $model:\n      ${model}QueryFilter.new,',
      );
      registry.writeAsStringSync(wrapped);
      final again = Generator(paths, force: true)..queryFilter(model);
      expect(again.warnings, isEmpty);
      expect(registry.readAsStringSync(), wrapped);
    });

    test('make:migration --force reuses an existing file of the same name', () {
      var tick = DateTime.utc(2026, 12, 25, 10, 0, 0);
      Generator(
        paths,
        clock: () => tick,
      ).migration('create_items_table', create: 'items');
      tick = tick.add(const Duration(seconds: 2));
      Generator(
        paths,
        force: true,
        clock: () => tick,
      ).migration('create_items_table', create: 'items');
      final files = Directory(paths.migrations)
          .listSync()
          .whereType<File>()
          .where((f) => f.path.contains('create_items_table'))
          .toList();
      expect(files, hasLength(1));
      final registry = File(paths.migrationsRegistry).readAsStringSync();
      expect('const CreateItemsTable(),'.allMatches(registry), hasLength(1));
    });

    test('make:factory names file and function from the argument name', () {
      Generator(paths).factory('AltPostFactory', model: 'Post');
      final file = File(p.join(paths.factories, 'alt_post_factory.dart'));
      expect(file.existsSync(), isTrue);
      final source = file.readAsStringSync();
      expect(source, contains('ModelFactory<Post> altPostFactory('));
      expect(source, contains('Post.definition'));
    });

    test('make:observer --help states --model is required', () {
      final cmd = extraMakeCommands().firstWhere(
        (c) => c.name == 'make:observer',
      );
      expect(cmd.argParser.options['model']!.help, contains('required'));
    });

    test('policy, listener and command patch function/list registries', () {
      final gen = Generator(paths)
        ..policy('Post', model: 'Post')
        ..policy('Comment', model: 'Comment')
        ..listener('SendNotice', event: 'OrderShipped')
        ..command('SendReports')
        ..command('Prune', signature: 'tokens:prune');
      final policies = File(paths.policiesRegistry).readAsStringSync();
      expect(
        policies,
        contains('void registerPolicies(AuthorizationGate gate) {'),
      );
      expect(policies, contains("import 'package:demo/app/models/post.dart';"));
      expect(
        policies,
        contains("import 'package:demo/app/policies/post_policy.dart';"),
      );
      expect(
        policies,
        contains(
          '  gate.policy<Post>(const PostPolicy());\n  gate.policy<Comment>(const CommentPolicy());\n  // </dartisan:entries>',
        ),
      );
      final listeners = File(paths.listenersRegistry).readAsStringSync();
      expect(
        listeners,
        contains('events.listen<OrderShipped>(const SendNotice().handle);'),
      );
      final commands = File(paths.commandsRegistry).readAsStringSync();
      expect(
        commands,
        contains("import 'package:dartisan_cli/dartisan_cli.dart';"),
      );
      expect(
        commands,
        contains('  SendReportsCommand.new,\n  PruneCommand.new,'),
      );
      expect(
        File(p.join(paths.commands, 'prune_command.dart')).readAsStringSync(),
        contains("String get name => 'tokens:prune';"),
      );
      expect(
        File(p.join(paths.commands, 'send_reports_command.dart'))
            .readAsStringSync(),
        contains("'app:send-reports'"),
      );
      expect(gen.hints, isEmpty);
    });

    test('resource picks the model stub when the model exists; hints are collected', () {
      final gen = Generator(paths)
        ..model('Post')
        ..resource('Post')
        ..resource('Stats')
        ..observer('Audit', model: 'Post')
        ..provider('Billing')
        ..rule('Uppercase')
        ..mail('OrderShipped')
        ..notification('InvoicePaid')
        ..test('PostApi')
        ..test('Math', unit: true);
      expect(
        File(p.join(paths.resources, 'post_resource.dart')).readAsStringSync(),
        contains('extends JsonResource<Post>'),
      );
      final mail = File(p.join(paths.mail, 'order_shipped.dart'))
          .readAsStringSync();
      expect(mail, contains('final class OrderShipped extends Mailable'));
      expect(mail, contains("Envelope(subject: 'Order Shipped')"));
      expect(
        File(p.join(paths.notifications, 'invoice_paid.dart'))
            .readAsStringSync(),
        contains('final class InvoicePaid extends Notification'),
      );
      expect(
        File(p.join(paths.resources, 'stats_resource.dart')).readAsStringSync(),
        contains('JsonResource<Map<String, Object?>>'),
      );
      expect(
        File(p.join(paths.observers, 'audit_observer.dart')).existsSync(),
        isTrue,
      );
      expect(
        File(p.join(paths.providers, 'billing_service_provider.dart'))
            .existsSync(),
        isTrue,
      );
      expect(
        File(p.join(paths.featureTests, 'post_api_test.dart')).existsSync(),
        isTrue,
      );
      expect(
        File(p.join(paths.unitTests, 'math_test.dart')).existsSync(),
        isTrue,
      );
      expect(gen.hints, hasLength(2));
    });

    test('registry patcher keeps the closing marker indentation', () {
      const source =
          'final x = [\n  // <dartisan:entries>\n  // </dartisan:entries>\n];\n// <dartisan:imports>\n// </dartisan:imports>\n';
      final patched = RegistryPatcher.patch(
        source,
        importLine: "import 'a.dart';",
        entryLine: '  a,',
      )!;
      expect(
        patched,
        contains('  // <dartisan:entries>\n  a,\n  // </dartisan:entries>'),
      );
    });
  });

  group('openapi', () {
    test('documents paths, params, security and error responses', () {
      final router = Router()
        ..get(
          '/api/users/{id}',
          (_) => null,
        ).name('users.show').whereNumber('id').middleware(['auth'])
        ..patch(
          '/api/posts/{post}',
          (_) => null,
        ).middleware(['auth:token', 'can:update,post', 'throttle:60,1'])
        ..get('/', (_) => null);
      final doc = buildOpenApi(
        router.routes,
        title: 'Demo',
        serverUrl: 'https://x.test',
      );
      expect(doc['openapi'], '3.1.0');
      final paths = doc['paths']! as Map<String, Object?>;
      final show =
          (paths['/api/users/{id}']! as Map)['get'] as Map<String, Object?>;
      expect(show['operationId'], 'users.show');
      expect(show['tags'], ['users']);
      expect(((show['parameters']! as List).single as Map)['schema'], {
        'type': 'integer',
      });
      expect(show['security'], [
        {'bearerAuth': <String>[]},
      ]);
      expect(
        (show['responses']! as Map).keys,
        containsAll(['200', '401', '404']),
      );
      final patch =
          (paths['/api/posts/{post}']! as Map)['patch'] as Map<String, Object?>;
      expect(
        (patch['responses']! as Map).keys,
        containsAll(['200', '401', '403', '404', '422', '429']),
      );
      expect(patch['operationId'], 'patchApiPostsPost');
      expect(((paths['/']! as Map)['get'] as Map)['operationId'], 'getRoot');
      expect(((doc['components']! as Map)['securitySchemes'] as Map).keys, [
        'bearerAuth',
      ]);
      expect(jsonEncode(doc), isNot(contains('"head"')));
    });

    test('file rules make a multipart request body', () {
      final router = Router()
        ..post('/api/avatar', (_) => null).rules(const {
          'avatar': 'required|image|max:2048',
          'caption': 'nullable|string',
        });
      final doc = buildOpenApi(router.routes);
      final content =
          ((((doc['paths']! as Map)['/api/avatar'] as Map)['post']
                      as Map)['requestBody']
                  as Map)['content']
              as Map;
      expect(content.keys, ['multipart/form-data']);
      final schema = (content['multipart/form-data'] as Map)['schema'] as Map;
      expect((schema['properties'] as Map)['avatar'], {
        'type': 'string',
        'format': 'binary',
        'description': 'File size: at most 2048 KB.',
      });
    });

    test('declared rules and responses become schemas', () {
      const post = {
        'type': 'object',
        'properties': {
          'id': {'type': 'integer'},
          'title': {'type': 'string'},
        },
      };
      final router = Router()
        ..post('/api/posts', (_) => null)
            .rules(const {'title': 'required|string|max:120'})
            .returns(post, name: 'Post')
            .action('PostController@store')
        ..get('/api/posts', (_) => null)
            .rules(const {'q': 'sometimes|string', 'page': 'integer|min:1'})
            .returns(post, name: 'Post', shape: ResponseShape.paginated);
      final doc = buildOpenApi(router.routes);
      final paths = (doc['paths']! as Map)['/api/posts'] as Map;

      final store = paths['post'] as Map<String, Object?>;
      final body =
          (((store['requestBody']! as Map)['content']
                      as Map)['application/json']
                  as Map)['schema']
              as Map;
      expect(body['required'], ['title']);
      expect((body['properties'] as Map)['title'], {
        'type': 'string',
        'maxLength': 120,
      });
      expect(store['x-daravel-action'], 'PostController@store');
      final created = (store['responses']! as Map)['201'] as Map;
      final createdSchema =
          ((created['content'] as Map)['application/json'] as Map)['schema']
              as Map;
      expect(createdSchema['properties'], {
        'data': {r'$ref': '#/components/schemas/Post'},
      });
      expect((store['responses']! as Map).keys, contains('422'));

      final index = paths['get'] as Map<String, Object?>;
      final query = [
        for (final p in index['parameters']! as List)
          if ((p as Map)['in'] == 'query') p['name'],
      ];
      expect(query, ['q', 'page']);
      final page =
          ((((index['responses']! as Map)['200'] as Map)['content']
                      as Map)['application/json']
                  as Map)['schema']
              as Map;
      expect((page['properties'] as Map).keys, ['data', 'links', 'meta']);
      expect(
        (((page['properties'] as Map)['meta'] as Map)['properties'] as Map)
            .keys,
        containsAll(['current_page', 'last_page', 'links', 'total']),
      );
      expect(((doc['components']! as Map)['schemas'] as Map).keys, ['Post']);
    });
  });

  group('model:sync', () {
    const source = '''
final class Post extends Model with AuthenticatableModel {
  static final ModelDefinition<Post> definition = ModelDefinition<Post>(
    table: 'posts',
    factory: Post.new,
    casts: {'published_at': Cast.dateTime, 'is_draft': Cast.boolean},
  );

  // <dartisan:accessors>
  int get id => getAttr('id');
  // </dartisan:accessors>

  String get custom => 'kept';
}
''';

    test('parses the model and maps column types with casts', () {
      final model = ModelSource.parse(source)!;
      expect(model.className, 'Post');
      expect(model.table, 'posts');
      expect(model.casts, {'published_at': 'dateTime', 'is_draft': 'boolean'});
      expect(model.authenticatable, isTrue);
      final plan = planAccessors(model, const [
        ColumnInfo(name: 'id', type: 'INTEGER', nullable: false, primary: true),
        ColumnInfo(name: 'title', type: 'VARCHAR', nullable: false),
        ColumnInfo(name: 'body', type: 'TEXT', nullable: true),
        ColumnInfo(name: 'views', type: 'BIGINT', nullable: false),
        ColumnInfo(name: 'score', type: 'REAL', nullable: true),
        ColumnInfo(name: 'published_at', type: 'TIMESTAMP', nullable: true),
        ColumnInfo(name: 'is_draft', type: 'BOOLEAN', nullable: false),
        ColumnInfo(name: 'archived', type: 'BOOLEAN', nullable: false),
        ColumnInfo(name: 'meta', type: 'JSON', nullable: true),
        ColumnInfo(name: 'remember_token', type: 'VARCHAR', nullable: true),
        ColumnInfo(name: 'created_at', type: 'TIMESTAMP', nullable: true),
      ]);
      expect(
        plan.lines,
        containsAll([
          "  int get id => getAttr('id');",
          "  String get title => getAttr('title');",
          "  set title(String value) => setAttr('title', value);",
          "  String? get body => getAttr('body');",
          "  int get views => getAttr('views');",
          "  double? get score => getAttr('score');",
          "  DateTime? get publishedAt => getAttr('published_at');",
          "  bool get isDraft => getAttr('is_draft');",
          "  Object? get archived => getAttr('archived');",
          "  Object? get meta => getAttr('meta');",
          "  DateTime? get createdAt => getAttr('created_at');",
        ]),
      );
      expect(plan.lines, isNot(contains(contains('set id('))));
      expect(plan.lines, isNot(contains(contains('set createdAt('))));
      // No accessor (it would clash with Authenticatable), but a column.
      expect(plan.lines, isNot(contains(contains('get rememberToken'))));
      expect(
        plan.lines,
        contains(
          "    rememberToken: ModelColumn<Post, String?>('remember_token'),",
        ),
      );
      expect(plan.lines, contains('  static const cols = ('));
      expect(
        plan.lines,
        contains(
          "    publishedAt: ModelColumn<Post, DateTime?>('published_at'),",
        ),
      );
      expect(
        plan.warnings.join('\n'),
        allOf(
          contains('remember_token'),
          contains('Cast.boolean'),
          contains('Cast.json'),
          isNot(contains('Cast.dateTime')),
        ),
      );
    });

    test('replaceAccessors only touches the marked region', () {
      final updated = replaceAccessors(source, [
        "  String get title => getAttr('title');",
      ])!;
      expect(
        updated,
        contains(
          "  // <dartisan:accessors>\n  String get title => getAttr('title');\n  // </dartisan:accessors>",
        ),
      );
      expect(updated, contains("String get custom => 'kept';"));
      expect(updated, isNot(contains("int get id")));
      expect(replaceAccessors('class X {}', const []), isNull);
    });

    test('warns about database defaults the model does not declare', () {
      final model = ModelSource.parse('''
final class Exam extends Model {
  static final ModelDefinition<Exam> definition = ModelDefinition<Exam>(
    table: 'exams',
    factory: Exam.new,
    attributes: const {'status': 'draft'},
  );
}
''')!;
      expect(model.defaults, {'status'});
      final plan = planAccessors(model, const [
        ColumnInfo(
          name: 'id',
          type: 'INTEGER',
          nullable: false,
          primary: true,
          autoIncrement: true,
        ),
        ColumnInfo(
          name: 'status',
          type: 'VARCHAR',
          nullable: false,
          defaultValue: "'draft'",
        ),
        ColumnInfo(
          name: 'duration_mode',
          type: 'VARCHAR',
          nullable: false,
          defaultValue: "'fixed'",
        ),
        ColumnInfo(
          name: 'note',
          type: 'VARCHAR',
          nullable: true,
          defaultValue: "'-'",
        ),
      ]);
      // Besides the no-fillable-column note (W9.13), one warning.
      final defaults = _withoutFillableNote(plan.warnings);
      expect(defaults, hasLength(1));
      expect(
        defaults.single,
        allOf(
          contains('[duration_mode]'),
          contains("attributes: {'duration_mode': ...}"),
        ),
      );
      expect(ModelSource.parse(source)!.defaults, isEmpty);
    });

    test('a decimal without a cast is Object? with a decimal:N hint', () {
      final model = ModelSource.parse('''
final class Score extends Model {
  static final ModelDefinition<Score> definition = ModelDefinition<Score>(
    table: 'scores',
    factory: Score.new,
    casts: {'total': Cast.decimalString(2)},
  );
}
''')!;
      expect(model.casts, {'total': 'decimalString'});
      for (final dialect in [SqlDialect.mysql, SqlDialect.sqlite]) {
        final plan = planAccessors(model, const [
          ColumnInfo(name: 'total', type: 'decimal(8,2)', nullable: false),
          ColumnInfo(name: 'weight', type: 'decimal(5,3)', nullable: false),
          ColumnInfo(name: 'bonus', type: 'NUMERIC(8, 2)', nullable: true),
        ], dialect: dialect);
        expect(
          plan.lines,
          containsAll([
            "  String get total => getAttr('total');",
            "  Object? get weight => getAttr('weight');",
            "  Object? get bonus => getAttr('bonus');",
          ]),
          reason: '$dialect',
        );
        expect(
          plan.warnings,
          containsAll([
            contains('[weight]: add Cast.decimalString(3)'),
            contains('[bonus]: add Cast.decimalString(2)'),
          ]),
        );
        expect(plan.warnings, isNot(contains(contains('[total]'))));
      }
    });

    test('fillStatics fills an empty statics region only', () {
      const empty =
          'final class Stimulus extends Model {\n'
          '  // <dartisan:statics>\n'
          '  // </dartisan:statics>\n'
          '}\n';
      final filled = fillStatics(empty, 'Stimulus');
      expect(
        filled,
        contains(
          '  // <dartisan:statics>\n'
          '  static ModelQuery<Stimulus> query() => definition.query();\n',
        ),
      );
      expect(filled, contains('static Future<Stimulus?> find(Object id)'));
      expect(filled, contains('  // </dartisan:statics>\n}'));
      // Idempotent, and a region the application wrote is kept.
      expect(fillStatics(filled, 'Stimulus'), filled);
      const custom =
          '  // <dartisan:statics>\n'
          '  static ModelQuery<X> query() => definition.query();\n'
          '  // </dartisan:statics>\n';
      expect(fillStatics(custom, 'X'), custom);
      expect(fillStatics('class X {}', 'X'), 'class X {}');
    });

    group('--typed-ids', () {
      final made = renderStub(builtInStubs['model']!, {
        'class': 'Lesson',
        'table': 'lessons',
        'softDeletes': '',
      });
      final model = ModelSource.parse(made)!;
      const columns = [
        ColumnInfo(
          name: 'id',
          type: 'INTEGER',
          nullable: false,
          primary: true,
          autoIncrement: true,
        ),
        ColumnInfo(name: 'title', type: 'VARCHAR', nullable: false),
      ];
      final idStub = builtInStubs['model.id']!;

      test('without the flag the output is what it was', () {
        final sync = syncModelSource(made, model, columns);
        final plan = planAccessors(model, columns);
        expect(
          sync.source,
          replaceAccessors(fillStatics(made, 'Lesson'), plan.lines),
        );
        expect(sync.source, isNot(contains('dartisan:ids')));
        expect(sync.source, contains('find(Object id)'));
        expect(sync.plan.lines, plan.lines);
        const empty =
            'final class Lesson extends Model {\n'
            '  // <dartisan:statics>\n'
            '  // </dartisan:statics>\n'
            '  // <dartisan:accessors>\n'
            '  // </dartisan:accessors>\n'
            '}\n';
        expect(
          syncModelSource(empty, model, columns).source,
          replaceAccessors(fillStatics(empty, 'Lesson'), plan.lines),
        );
      });

      test('writes the id region and types the key, find and findOrFail', () {
        final sync = syncModelSource(made, model, columns, idStub: idStub);
        final source = sync.source!;
        expect(_withoutFillableNote(sync.warnings), isEmpty);
        expect(
          source,
          allOf(
            contains(
              '// <dartisan:ids>\n'
              '/// The primary key of [Lesson]',
            ),
            contains(
              'extension type const LessonId(int value) implements int {',
            ),
            contains(
              'static LessonId parse(String raw) => LessonId(int.parse(raw));',
            ),
            endsWith('}\n// </dartisan:ids>\n'),
            contains('static Future<Lesson?> find(LessonId id) =>'),
          ),
        );
        expect(
          source,
          allOf(
            contains('static Future<Lesson> findOrFail(LessonId id) =>'),
            contains("  LessonId get id => getAttr('id');"),
            contains("  String get title => getAttr('title');"),
          ),
        );
        expect(source, isNot(contains('Object id')));
        // Idempotent: a second run rewrites the region in place.
        final again = syncModelSource(source, model, columns, idStub: idStub);
        expect(again.source, source);
        expect('dartisan:ids>'.allMatches(source), hasLength(2));
      });

      test('an empty statics region is filled typed', () {
        const empty =
            'final class Lesson extends Model {\n'
            '  // <dartisan:statics>\n'
            '  // </dartisan:statics>\n'
            '  // <dartisan:accessors>\n'
            '  // </dartisan:accessors>\n'
            '}\n';
        final source = syncModelSource(
          empty,
          model,
          columns,
          idStub: idStub,
        ).source!;
        expect(source, contains('find(LessonId id) => query().find(id);'));
        expect(source, contains('static ModelQuery<Lesson> where('));
      });

      test('a string key parses non-empty text; other keys warn', () {
        final source = syncModelSource(made, model, const [
          ColumnInfo(name: 'id', type: 'TEXT', nullable: false),
        ], idStub: idStub).source!;
        expect(
          source,
          contains(
            'extension type const LessonId(String value) implements String {',
          ),
        );
        expect(source, contains("raw.isEmpty ? throw const FormatException("));
        final blob = syncModelSource(made, model, const [
          ColumnInfo(name: 'id', type: 'BLOB', nullable: false),
        ], idStub: idStub);
        expect(
          _withoutFillableNote(blob.warnings).single,
          contains('no typed id'),
        );
        expect(blob.source, isNot(contains('dartisan:ids')));
        expect(blob.source, contains('find(Object id)'));
      });

      test('statics the application wrote keep their types', () {
        const custom =
            '  // <dartisan:statics>\n'
            '  static Future<X?> find(Object id) => query().find(id);\n'
            '  static Future<X?> byOwner(Object id) => query().find(id);\n'
            '  // </dartisan:statics>\n'
            'Future<X?> find(Object id) => X.find(id);\n';
        final typed = typeStatics(custom, 'XId');
        expect(typed, contains('find(XId id) => query()'));
        expect(typed, contains('byOwner(Object id)'));
        expect(typed, endsWith('Future<X?> find(Object id) => X.find(id);\n'));
      });
    });
  });

  group('project helpers', () {
    test('env helpers set and parse keys', () {
      expect(
        setEnvValue('A=1\nAPP_KEY=\nB=2\n', 'APP_KEY', 'base64:x'),
        'A=1\nAPP_KEY=base64:x\nB=2\n',
      );
      expect(setEnvValue('A=1', 'APP_KEY', 'k'), 'A=1\nAPP_KEY=k\n');
      expect(parseEnvKeys('# c\nA=1\n B = two\nnot a line\n'), {
        'A': '1',
        'B': 'two',
      });
    });

    test('hot reload vs restart decision', () {
      expect(
        actionFor(['lib/app/http/controllers/x.dart']),
        ReloadAction.hotReload,
      );
      expect(
        actionFor(['bin/server.dart', 'lib/a.dart']),
        ReloadAction.hotReload,
      );
      for (final path in [
        'routes/api.dart',
        r'bootstrap\app.dart',
        '.env',
        'database/migrations/m.dart',
        'pubspec.yaml',
      ]) {
        expect(
          actionFor(['lib/a.dart', path]),
          ReloadAction.restart,
          reason: path,
        );
      }
    });

    test('Dockerfile builds both binaries on a slim runtime', () {
      final docker = dockerfileTemplate();
      expect(docker, contains('FROM dart:stable AS build'));
      expect(docker, contains('dart build cli -t bin/server.dart'));
      expect(docker, isNot(contains('libsqlite3-0')));
      expect(docker, contains('CMD ["/app/bin/server"]'));
      expect(docker, contains('USER daravel'));
      // bin/dartisan is only a launcher: its program is in lib/.
      expect(
        docker,
        contains(
          'COPY --from=build /app/build/dartisan/bundle/lib/'
          'libdartaotdartisan.so ./lib/',
        ),
      );
    });

    test('the starter Dockerfile shares the runtime stage', () {
      String runtime(String dockerfile) =>
          dockerfile.substring(dockerfile.indexOf('FROM debian')).trim();
      final repo = repoRoot;
      final starter = File(
        p.join(repo, 'apps', 'daravel_starter', 'Dockerfile'),
      ).readAsStringSync().replaceAll('\r\n', '\n');
      expect(runtime(starter), runtime(dockerfileTemplate()));
      expect(dockerignoreTemplate, contains('!.env.encrypted'));
    });

    test('the template and the starter leave HTTP_MAX_QUEUE_DELAY to the '
        'production default', () {
      // An explicit 200ms refused normal bursts once pool waits counted.
      String block(String env) {
        final lines = env.replaceAll('\r\n', '\n').split('\n');
        final at = lines.indexWhere((l) => l.contains('HTTP_MAX_QUEUE_DELAY'));
        final start = lines.lastIndexWhere(
          (l) => l.startsWith('# Load shedding'),
          at,
        );
        return lines.sublist(start, at + 1).join('\n');
      }

      final files = newProjectFiles(
        package: 'blog',
        appName: 'Blog',
        source: const PathSource('/repo'),
      );
      final starter = File(
        p.join(repoRoot, 'apps', 'daravel_starter', '.env.example'),
      ).readAsStringSync();
      for (final env in [files['.env']!, files['.env.example']!, starter]) {
        expect(parseEnvKeys(env), isNot(contains('HTTP_MAX_QUEUE_DELAY')));
        expect(env, contains('# HTTP_MAX_QUEUE_DELAY=500ms'));
      }
      expect(block(starter), block(files['.env.example']!));
    });

    test('the template and the starter cancel the work of a request past its '
        'timeout', () {
      final files = newProjectFiles(
        package: 'blog',
        appName: 'Blog',
        source: const PathSource('/repo'),
      );
      final starter = File(
        p.join(repoRoot, 'apps', 'daravel_starter', '.env.example'),
      ).readAsStringSync();
      for (final env in [files['.env']!, files['.env.example']!, starter]) {
        expect(parseEnvKeys(env)['HTTP_CANCEL_ON_TIMEOUT'], 'enforce');
      }
    });

    test('the template and the starter leave APP_ISOLATES unset: auto, '
        'with the opt-out said', () {
      final files = newProjectFiles(
        package: 'blog',
        appName: 'Blog',
        source: const PathSource('/repo'),
      );
      final starter = File(
        p.join(repoRoot, 'apps', 'daravel_starter', '.env.example'),
      ).readAsStringSync().replaceAll('\r\n', '\n');
      for (final env in [files['.env']!, files['.env.example']!, starter]) {
        expect(parseEnvKeys(env), isNot(contains('APP_ISOLATES')));
        expect(env, contains('\n# APP_ISOLATES=auto\n'));
        expect(env, contains('APP_ISOLATES=1'));
        // Shared by the isolates: auto runs several.
        expect(parseEnvKeys(env)['CACHE_STORE'], 'process');
      }
    });
  });

  group('new project', () {
    test('api template renders every placeholder and a valid APP_KEY', () {
      final files = newProjectFiles(
        package: 'blog',
        appName: 'Blog',
        source: const PathSource('/repo'),
      );
      for (final entry in files.entries) {
        // The CI workflow's `${{ ... }}` are GitHub Actions expressions.
        final text = entry.key == '.github/workflows/ci.yml'
            ? entry.value.replaceAll(RegExp(r'\$\{\{ [^}]* \}\}'), '')
            : entry.value;
        expect(text, isNot(contains('{{')), reason: entry.key);
      }
      expect(
        files.keys,
        containsAll([
          'pubspec.yaml',
          'bin/server.dart',
          'bin/dartisan.dart',
          'bootstrap/app.dart',
          'bootstrap/policies.dart',
          'bootstrap/listeners.dart',
          'bootstrap/commands.dart',
          'lib/app/models/user.dart',
          'test/feature/auth_test.dart',
          'Dockerfile',
          '.env',
        ]),
      );
      expect(
        files['pubspec.yaml'],
        matches(RegExp(r'path: ([A-Za-z]:)?/repo/packages/daravel')),
      );
      expect(files['pubspec.yaml'], contains('dependency_overrides:'));
      final key = parseEnvKeys(files['.env']!)['APP_KEY']!;
      expect(Encrypter.parseKey(key), hasLength(32));
      expect(parseEnvKeys(files['.env.example']!)['APP_KEY'], '');
    });

    test('both templates offer DB_STATEMENT_CACHE_SIZE=128 commented out, '
        'with the server limit (#781)', () {
      for (final template in ['api', 'minimal']) {
        final example = newProjectFiles(
          package: 'shop',
          appName: 'Shop',
          template: template,
          source: const PubHostedSource(),
        )['.env.example']!;
        expect(
          example,
          allOf(
            contains('\n# DB_STATEMENT_CACHE_SIZE=128\n'),
            contains('max_prepared_stmt_count (16382 by default)'),
          ),
          reason: template,
        );
        expect(
          parseEnvKeys(example).containsKey('DB_STATEMENT_CACHE_SIZE'),
          isFalse,
          reason: 'the default (32) applies until it is uncommented',
        );
      }
    });

    test('minimal template and git source', () {
      final files = newProjectFiles(
        package: 'tiny',
        appName: 'Tiny',
        template: 'minimal',
        source: const GitSource(ref: 'v1'),
      );
      expect(files.containsKey('lib/app/models/user.dart'), isFalse);
      expect(files['pubspec.yaml'], contains('ref: v1'));
      expect(files['pubspec.yaml'], contains('path: packages/dartisan_cli'));
      expect(
        () => newProjectFiles(
          package: 'x',
          appName: 'X',
          template: 'web',
          source: const GitSource(),
        ),
        throwsArgumentError,
      );
    });

    test('the api template has the rate limiters of the starter', () {
      String limiters(String bootstrap) {
        final start = bootstrap.indexOf('.withRateLimits(');
        final end = bootstrap.indexOf('\n        })', start);
        expect(start, isNonNegative);
        expect(end, greaterThan(start));
        return bootstrap.substring(start, end);
      }

      final files = newProjectFiles(
        package: 'shop',
        appName: 'Shop',
        source: const GitSource(),
      );
      final starter = File(
        p.join(repoRoot, 'apps', 'daravel_starter', 'bootstrap', 'app.dart'),
      ).readAsStringSync().replaceAll('\r\n', '\n');
      expect(limiters(files['bootstrap/app.dart']!), limiters(starter));
    });

    for (final template in ['api', 'minimal']) {
      test(
        '$template project resolves, analyzes and passes its tests (e2e)',
        () async {
          final repo = repoRoot;
          final target = p.join(root.path, template);
          final runner = GlobalDartisanRunner();
          expect(
            await runner.execute([
              'new',
              target,
              '--path=$repo',
              '--template=$template',
            ]),
            0,
          );
          // The format step of the CI workflow the project is created with.
          final format = await Process.run(dartExecutable(), const [
            'format',
            '--output=none',
            '--set-exit-if-changed',
            '.',
          ], workingDirectory: target);
          expect(format.exitCode, 0, reason: '${format.stdout}');
          // The names.dart the template writes is what names:sync writes
          // for the new project.
          final names = await Process.run(dartExecutable(), const [
            'run',
            'bin/dartisan.dart',
            'names:sync',
            '--check',
          ], workingDirectory: target);
          expect(names.exitCode, 0, reason: '${names.stdout}\n${names.stderr}');
          // Generated mail, notifications, a form request (with its
          // expectFormRequestTyped test) and a console command compile and
          // pass in a new project.
          Generator(ProjectPaths.locate(target))
            ..mail('OrderShipped')
            ..notification('InvoicePaid')
            ..request('StoreNote')
            ..command('PruneNotes');
          expect(
            File(
              p.join(target, 'test/unit/requests/store_note_request_test.dart'),
            ).existsSync(),
            isTrue,
          );
          if (template == 'api') {
            // request:sync while the project does not compile: the login
            // request, which the auth controller uses, names an input
            // type that no file declares yet.
            final request = File(
              p.join(target, 'lib/app/http/requests/login_request.dart'),
            );
            final made = request.readAsStringSync();
            const open = '// <dartisan:input>';
            const close = '// </dartisan:input>';
            void dropInput() => request.writeAsStringSync(
              made.replaceRange(
                made.indexOf(open),
                made.indexOf(close) + close.length,
                '',
              ),
            );
            dropInput();
            final projectCli = await Process.run(dartExecutable(), const [
              'run',
              'bin/dartisan.dart',
              'request:sync',
            ], workingDirectory: target);
            expect(
              projectCli.exitCode,
              isNot(0),
              reason: 'bin/dartisan.dart compiles the application',
            );
            expect(
              await runner.execute(['request:sync'], directory: target),
              0,
              reason: 'the global dartisan compiles no application code',
            );
            expect(
              request.readAsStringSync(),
              contains('extension type const LoginInput('),
            );
            // Without a global dartisan: the project's own dartisan_cli,
            // the form the guide gives, works from the broken project too.
            dropInput();
            final packageCli = await Process.run(dartExecutable(), const [
              'run',
              'dartisan_cli:dartisan',
              'request:sync',
            ], workingDirectory: target);
            expect(
              packageCli.exitCode,
              0,
              reason: '${packageCli.stdout}\n${packageCli.stderr}',
            );
            expect(
              request.readAsStringSync(),
              contains('extension type const LoginInput('),
            );

            // model:sync repairs generated code that no longer compiles
            // (#329): the accessors region gets a line the application
            // rejects; the application cannot boot, model:sync still runs.
            final migrate = await Process.run(dartExecutable(), const [
              'run',
              'bin/dartisan.dart',
              'migrate',
            ], workingDirectory: target);
            expect(migrate.exitCode, 0, reason: '${migrate.stdout}');
            final user = File(p.join(target, 'lib/app/models/user.dart'));
            const accessors = '// </dartisan:accessors>';
            final synced = user.readAsStringSync();
            user.writeAsStringSync(
              synced.replaceFirst(
                accessors,
                "int get brokenByASync => 'not an int';\n  $accessors",
              ),
            );
            final booted = await Process.run(dartExecutable(), const [
              'run',
              'bin/dartisan.dart',
              'model:sync',
              '--boot',
            ], workingDirectory: target);
            expect(
              booted.exitCode,
              isNot(0),
              reason: 'the application does not compile',
            );
            expect(
              await runner.execute(['model:sync'], directory: target),
              0,
              reason: 'model:sync compiles no application code',
            );
            expect(user.readAsStringSync(), isNot(contains('brokenByASync')));
          }
          final analyze = await Process.run(dartExecutable(), const [
            'analyze',
            '--fatal-infos',
          ], workingDirectory: target);
          expect(analyze.exitCode, 0, reason: '${analyze.stdout}');
          final test = await Process.run(dartExecutable(), const [
            'test',
          ], workingDirectory: target);
          expect(test.exitCode, 0, reason: '${test.stdout}');
        },
        skip: Platform.environment['DARAVEL_E2E'] == '1'
            ? false
            : 'set DARAVEL_E2E=1 to run (pub get + analyze + test, ~1 min)',
        timeout: const Timeout(Duration(minutes: 5)),
      );
    }
  });

  group('dartisan test', () {
    test('maps flags to dart test arguments', () {
      expect(TestCommand.dartArgs(), ['test']);
      expect(TestCommand.dartArgs(conformance: true), [
        'test',
        '--tags',
        'conformance',
      ]);
      expect(TestCommand.dartArgs(coverage: true, rest: ['test/unit']), [
        'test',
        '--coverage=coverage',
        'test/unit',
      ]);
    });
  });

  group('queue:pause / queue:continue', () {
    test('parse Laravel-style [connection:]queue targets', () {
      expect(parseQueueTarget(null), (null, 'default'));
      expect(parseQueueTarget('emails'), (null, 'emails'));
      expect(parseQueueTarget('database:emails'), ('database', 'emails'));
    });

    test('are registered', () {
      final runner = DartisanRunner(
        Application.configure(basePath: '.').create,
      );
      expect(
        runner.commands.keys,
        containsAll(['queue:pause', 'queue:continue']),
      );
    });
  });

  group('global dartisan inside a project (UX review #6)', () {
    test('delegates everything except creating a project', () {
      for (final args in [
        <String>[],
        ['--help'],
        ['help'],
        ['help', 'migrate'],
        ['migrate', '--seed'],
        ['migrate', '--help'],
        ['serve', '--watch'],
        ['make:e2e', 'login'],
      ]) {
        expect(
          GlobalDartisanRunner.delegates(args, inProject: true),
          isTrue,
          reason: '$args',
        );
      }
      for (final args in [
        ['new', 'blog'],
        ['help', 'new'],
        ['new', '--help'],
      ]) {
        expect(
          GlobalDartisanRunner.delegates(args, inProject: true),
          isFalse,
          reason: '$args',
        );
      }
      expect(
        GlobalDartisanRunner.delegates(['migrate'], inProject: false),
        isFalse,
      );
    });

    test('request:sync and the generators run from the project package, '
        'not its CLI', () {
      for (final args in [
        ['make:model', 'Post', '-m'],
        ['make:migration', 'create_posts_table'],
        ['make:policy', '--help'],
        ['help', 'make:test'],
        ['stub:publish'],
        ['request:sync'],
        ['request:sync', 'StoreNoteRequest', '--check'],
        ['help', 'request:sync'],
        ['request:sync', '--help'],
      ]) {
        expect(
          GlobalDartisanRunner.delegates(args, inProject: true),
          isFalse,
          reason: '$args',
        );
        expect(
          GlobalDartisanRunner.runsFromSource(args, inProject: true),
          isTrue,
          reason: '$args',
        );
        expect(
          GlobalDartisanRunner.runsFromSource(args, inProject: false),
          isFalse,
          reason: '$args',
        );
      }
      // model:sync runs from the project's package too (#329), unless
      // --boot asks for the application.
      expect(
        GlobalDartisanRunner.runsFromSource(['model:sync'], inProject: true),
        isTrue,
      );
      expect(
        GlobalDartisanRunner.delegates(['model:sync'], inProject: true),
        isFalse,
      );
      for (final args in [
        ['model:sync', '--boot'],
        ['migrate'],
        <String>[],
      ]) {
        expect(
          GlobalDartisanRunner.runsFromSource(args, inProject: true),
          isFalse,
          reason: '$args',
        );
        expect(
          GlobalDartisanRunner.delegates(args, inProject: true),
          isTrue,
          reason: '$args',
        );
      }
    });
  });

  test('a new project cites no design document of the maintainers', () {
    // Those documents are not published, so a generated file explains
    // itself instead of pointing at one.
    final private = RegExp(
      r'BLUEPRINT|Blueprint #|\bADR[- ]?\d|Keputusan|KEP-',
    );
    for (final template in ['api', 'minimal']) {
      final files = newProjectFiles(
        package: 'shop',
        appName: 'Shop',
        source: const GitSource(),
        template: template,
      );
      for (final MapEntry(key: path, value: text) in files.entries) {
        expect(text, isNot(contains(private)), reason: '$template: $path');
        // The starter is copied as a starting point too: its file of the
        // same name holds none either.
        final starter = File(
          p.joinAll([repoRoot, 'apps', 'daravel_starter', ...path.split('/')]),
        );
        if (starter.existsSync()) {
          expect(
            starter.readAsStringSync(),
            isNot(contains(private)),
            reason: 'apps/daravel_starter/$path',
          );
        }
      }
    }
  });

  group('welcome page template', () {
    test('new projects get the starter landing page, verbatim', () {
      final files = newProjectFiles(
        package: 'shop',
        appName: 'Shop',
        source: const GitSource(),
      );
      final repo = repoRoot;
      final starter = File(
        p.join(
          repo,
          'apps',
          'daravel_starter',
          'lib',
          'resources',
          'views',
          'welcome_page.dart',
        ),
      ).readAsStringSync();
      expect(files['lib/resources/views/welcome_page.dart'], starter);
      expect(
        files['lib/app/http/controllers/welcome_controller.dart'],
        contains('package:shop/resources/views/welcome_page.dart'),
      );
      expect(files['routes/web.dart'], contains('WelcomeController'));
    });

    test('the landing page needs no network and no script', () {
      final page = newProjectFiles(
        package: 'shop',
        appName: 'Shop',
        source: const GitSource(),
      )['lib/resources/views/welcome_page.dart']!;
      // The CSS is inline and the fonts fall back to the system's: nothing
      // is fetched from another host, and the page works without script.
      expect(page, contains('<style>'));
      expect(page, isNot(contains('<script')));
      expect(page, isNot(contains('rel="stylesheet"')));
      expect(page, isNot(contains('@import')));
      expect(page, isNot(contains('@font-face')));
      expect(page, isNot(contains('url(')));
      expect(page, isNot(contains('src="http')));
      // Every animation and transition sits in a media block for those who
      // did not ask for less motion.
      final motion = RegExp(r'\b(animation|transition):').allMatches(page);
      expect(motion, isNotEmpty);
      for (final m in motion) {
        final media = page.lastIndexOf('@media', m.start);
        expect(media, isNot(-1));
        final open = page.indexOf('{', media);
        expect(
          page.substring(media, open),
          contains('prefers-reduced-motion: no-preference'),
        );
        // Still inside that block: more braces opened than closed since.
        final between = page.substring(open, m.start);
        expect(
          '{'.allMatches(between).length,
          greaterThan('}'.allMatches(between).length),
        );
      }
    });
  });

  test('bin/server.dart hands on its arguments, as that of the starter', () {
    final main = RegExp(r'Future<void> main[^}]*\}');
    final starter = File(
      p.join('..', '..', 'apps', 'daravel_starter', 'bin', 'server.dart'),
    ).readAsStringSync().replaceAll('\r\n', '\n');
    final template = newProjectFiles(
      package: 'shop',
      appName: 'Shop',
      source: const PubHostedSource(),
    )['bin/server.dart']!;
    expect(main.stringMatch(template), contains('arguments: args'));
    expect(main.stringMatch(template), main.stringMatch(starter));
  });

  group('framework sources', () {
    test('pub.dev source writes a plain pubspec without overrides', () {
      final pubspec = newProjectFiles(
        package: 'shop',
        appName: 'Shop',
        source: const PubHostedSource(),
      )['pubspec.yaml']!;
      expect(pubspec, contains('  daravel: ^$daravelVersion'));
      expect(pubspec, contains('  dartisan_cli: ^$daravelVersion'));
      expect(pubspec, contains('  daravel_test: ^$daravelVersion'));
      expect(pubspec, isNot(contains('dependency_overrides')));
    });

    test('git and path sources pin every package with overrides', () {
      for (final source in [const GitSource(), const PathSource('/repo')]) {
        final pubspec = newProjectFiles(
          package: 'shop',
          appName: 'Shop',
          source: source,
        )['pubspec.yaml']!;
        expect(pubspec, contains('dependency_overrides:'));
      }
      expect(
        newProjectFiles(
          package: 'shop',
          appName: 'Shop',
          source: const GitSource(),
        )['pubspec.yaml'],
        contains('url: https://github.com/daravel-dev/daravel.git'),
      );
    });
  });

  group('templates (S14)', () {
    test('api ships conformance, compose and CI; minimal ships CI', () {
      final api = newProjectFiles(
        package: 'shop',
        appName: 'Shop',
        source: const GitSource(),
      );
      expect(
        api.keys,
        containsAll(<String>[
          'dart_test.yaml',
          '.github/workflows/ci.yml',
          'test/conformance/api_contract_test.dart',
          'docker-compose.yml',
        ]),
      );
      expect(api['routes/api.dart'], contains("Mw.throttle('register')"));
      final minimal = newProjectFiles(
        package: 'tiny',
        appName: 'Tiny',
        source: const GitSource(),
        template: 'minimal',
      );
      expect(minimal.keys, contains('.github/workflows/ci.yml'));
      expect(minimal.keys, isNot(contains('docker-compose.yml')));
    });

    // #806: on SIGTERM the server waits up to SHUTDOWN_TIMEOUT for the
    // requests in flight; Compose kills the container after
    // stop_grace_period, 10 s unless set. The grace period must outlast the
    // timeout, with two seconds for a supervisor; embedded workers stop
    // within the same timeout (Operations guide, "Graceful shutdown").
    test('Compose gives the server longer than it drains', () {
      final compose = newProjectFiles(
        package: 'shop',
        appName: 'Shop',
        source: const GitSource(),
      )['docker-compose.yml']!;
      final services = (loadYaml(compose) as YamlMap)['services'] as YamlMap;
      final app = services['app'] as YamlMap;
      final environment = app['environment'] as YamlMap;
      int seconds(Object? value) {
        final match = RegExp(r'^(\d+)s$').firstMatch('$value');
        expect(match, isNotNull, reason: '$value');
        return int.parse(match!.group(1)!);
      }

      final grace = seconds(app['stop_grace_period']);
      final timeout = seconds(environment['SHUTDOWN_TIMEOUT']);
      expect(grace, greaterThan(timeout + 2));
    });

    // #534: package:sqlite3's build hook downloads SQLite on the first run
    // of a fresh checkout, once, with no retry; a failed download failed
    // the CI run. The workflow keeps the library between runs and runs the
    // hook once, with one retry, before any step that needs it.
    test('CI keeps the SQLite library and retries its download', () {
      for (final template in ['api', 'minimal']) {
        final text = newProjectFiles(
          package: 'shop',
          appName: 'Shop',
          source: const GitSource(),
          template: template,
        )['.github/workflows/ci.yml']!;
        final workflow = loadYaml(text) as YamlMap;
        final job = (workflow['jobs'] as YamlMap)['test'] as YamlMap;
        final steps = [
          for (final step in job['steps'] as YamlList) step as YamlMap,
        ];
        int indexWhere(bool Function(YamlMap step) test, String what) {
          final index = steps.indexWhere(test);
          expect(index, isNonNegative, reason: '$template: no step $what');
          return index;
        }

        final order = [
          indexWhere((s) => s['run'] == 'dart pub get', 'dart pub get'),
          indexWhere(
            (s) => '${s['uses']}'.startsWith('actions/cache/restore@'),
            'restoring the library',
          ),
          indexWhere(
            (s) => '${s['run']}'.contains('sqlite3_hook_probe.dart'),
            'running the hook',
          ),
          indexWhere(
            (s) => '${s['uses']}'.startsWith('actions/cache/save@'),
            'keeping the library',
          ),
          indexWhere(
            (s) => s['run'] == 'dart run bin/dartisan.dart migrate',
            'migrating, which model:sync --check needs',
          ),
          indexWhere(
            (s) => s['run'] == 'dart run bin/dartisan.dart check',
            'dartisan check',
          ),
        ];
        expect(
          order,
          [...order]..sort(),
          reason:
              '$template: pub get, restore, hook, save, migrate, then '
              'dartisan check',
        );
        final [_, restore, hook, save, _, _] = order;
        final restoreStep = steps[restore];
        final saveStep = steps[save];
        for (final step in [restoreStep, saveStep]) {
          final inputs = step['with'] as YamlMap;
          expect(
            inputs['path'],
            '.dart_tool/hooks_runner/shared/sqlite3/build/download-*',
            reason: template,
          );
          expect(
            inputs['key'],
            r'sqlite3-${{ runner.os }}-${{ runner.arch }}-'
            r"${{ hashFiles('pubspec.lock') }}",
            reason: template,
          );
          expect(
            step['uses'],
            matches(RegExp(r'^actions/cache/(restore|save)@[0-9a-f]{40}$')),
            reason: '$template: pinned to a commit',
          );
        }
        expect(
          saveStep['if'],
          "steps.${restoreStep['id']}.outputs.cache-hit != 'true'",
          reason: template,
        );
        // Two tries at most, a pause between them.
        final run = '${steps[hook]['run']}';
        expect(
          RegExp(r'dart run "\$probe"').allMatches(run),
          hasLength(2),
          reason: template,
        );
        expect(run, contains('sleep'), reason: template);
        // Every pin has its version beside it, as in this repository.
        for (final line in LineSplitter.split(text)) {
          if (line.contains(RegExp(r'uses: \S+@[0-9a-f]{40}'))) {
            expect(line, matches(RegExp(r' # v\d+(\.\d+)*$')), reason: line);
          }
        }
      }
    });
  });
}

/// [warnings] of a model that declares no `fillable:` list (the models of
/// these tests, as `make:model` writes them): it must hold the W9.13 note
/// that no `createWith` was written, exactly once; the other warnings are
/// returned for the test to check.
List<String> _withoutFillableNote(List<String> warnings) {
  final notes = [
    for (final w in warnings)
      if (w.contains('no fillable column')) w,
  ];
  expect(notes, hasLength(1), reason: 'the model declares no fillable list');
  expect(
    notes.single,
    contains('createWith, makeWith, fillWith and updateWith'),
  );
  return [
    for (final w in warnings)
      if (!w.contains('no fillable column')) w,
  ];
}
