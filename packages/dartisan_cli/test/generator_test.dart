import 'dart:io';

import 'package:dart_style/dart_style.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory root;
  late ProjectPaths paths;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('dartisan_gen_');
    await File(p.join(root.path, 'pubspec.yaml'))
        .writeAsString('name: demo_app\n');
    await Directory(p.join(root.path, 'bootstrap')).create();
    paths = ProjectPaths.locate(root.path);
  });

  tearDown(() => root.delete(recursive: true));

  test('naming helpers', () {
    expect(Naming.pascal('blog_post'), 'BlogPost');
    expect(Naming.pascal('blogPost'), 'BlogPost');
    expect(Naming.snake('BlogPostCategory'), 'blog_post_category');
    expect(Naming.camel('BlogPost'), 'blogPost');
    expect(Naming.table('Category'), 'categories');
    expect(Naming.table('Address'), 'addresses');
    expect(Naming.table('Day'), 'days');
    // Laravel's rules (Str::plural), not a bare "add s".
    expect(Naming.table('Stimulus'), 'stimuli');
    expect(Naming.table('Curriculum'), 'curricula');
    expect(Naming.table('Criterion'), 'criteria');
    expect(Naming.table('Person'), 'people');
    expect(Naming.table('Quiz'), 'quizzes');
    expect(Naming.table('ExamStimulus'), 'exam_stimuli');
    expect(
      Naming.timestamp(DateTime.utc(2026, 10, 24, 9, 5, 7)),
      '2026_10_24_090507',
    );
  });

  test(
    'locate walks up to the project root and reads the package name',
    () async {
      final nested = await Directory(p.join(root.path, 'lib', 'app'))
          .create(recursive: true);
      expect(ProjectPaths.locate(nested.path).packageName, 'demo_app');
      expect(
        () => ProjectPaths.locate(Directory.systemTemp.path),
        throwsStateError,
      );
    },
  );

  test(
    'registry patcher inserts sorted imports and appends entries idempotently',
    () {
      final base = RegistryPatcher.template(
        header: '// test',
        listType: 'Migration',
        listName: 'migrations',
      );
      final once = RegistryPatcher.patch(
        base,
        importLine: "import 'b.dart';",
        entryLine: '  const B(),',
      )!;
      final twice = RegistryPatcher.patch(
        once,
        importLine: "import 'a.dart';",
        entryLine: '  const A(),',
      )!;
      expect(twice, contains("import 'a.dart';\nimport 'b.dart';"));
      expect(
        twice.indexOf('const B(),'),
        lessThan(twice.indexOf('const A(),')),
      );
      expect(
        RegistryPatcher.patch(
          twice,
          importLine: "import 'a.dart';",
          entryLine: '  const A(),',
        ),
        isNull,
      );
      expect(
        () => RegistryPatcher.patch(
          'no markers',
          importLine: 'x',
          entryLine: 'y',
        ),
        throwsStateError,
      );
    },
  );

  test('make:model --all generates model, migration, factory, seeder, controller and registries', () {
    final gen = Generator(
      paths,
      clock: () => DateTime.utc(2026, 10, 24, 9, 5, 7),
    );
    gen.model('BlogPost', softDeletes: true);
    gen.migration('create_blog_posts_table', create: 'blog_posts');
    gen.factory('BlogPost', model: 'BlogPost');
    gen.seeder('BlogPostSeeder');
    gen.controller('BlogPostController', api: true, model: 'BlogPost');
    gen.request('StoreBlogPost');
    gen.middleware('EnsureAdmin');

    final model = File(p.join(paths.models, 'blog_post.dart'))
        .readAsStringSync();
    expect(model, contains('final class BlogPost extends Model'));
    expect(model, contains("table: 'blog_posts'"));
    expect(model, contains('softDeletes: true'));
    expect(model, contains('// <dartisan:statics>'));

    final migrationFile = File(
      p.join(
        paths.migrations,
        'm_2026_10_24_090507_create_blog_posts_table.dart',
      ),
    );
    expect(migrationFile.existsSync(), isTrue);
    expect(
      migrationFile.readAsStringSync(),
      contains("await schema.create('blog_posts'"),
    );
    final registry = File(paths.migrationsRegistry).readAsStringSync();
    expect(
      registry,
      startsWith('// Migration registry (explicit, AOT-friendly).\n'),
    );
    expect(
      registry,
      contains(
        "import '../database/migrations/m_2026_10_24_090507_create_blog_posts_table.dart';",
      ),
    );
    expect(registry, contains('  const CreateBlogPostsTable(),'));

    expect(
      File(p.join(paths.factories, 'blog_post_factory.dart'))
          .readAsStringSync(),
      contains('ModelFactory<BlogPost> blogPostFactory('),
    );
    expect(
      File(paths.seedersRegistry).readAsStringSync(),
      contains('const BlogPostSeeder(),'),
    );
    final controller = File(
      p.join(paths.controllers, 'blog_post_controller.dart'),
    ).readAsStringSync();
    expect(controller, contains('implements ResourceController'));
    expect(
      controller,
      contains("BlogPost.findOrFail(request.param<int>('blog_post'))"),
    );
    final request = File(p.join(paths.requests, 'store_blog_post_request.dart'))
        .readAsStringSync();
    expect(request, contains('extends FormRequest'));
    expect(request, contains('    name: Rules.required().string(),\n'));
    expect(
      File(p.join(paths.middleware, 'ensure_admin_middleware.dart'))
          .readAsStringSync(),
      contains('implements Middleware'),
    );
    expect(gen.log.where((e) => !e.skipped).length, 9);
  });

  test('existing files are skipped unless forced; dry-run writes nothing', () {
    final gen = Generator(paths);
    expect(gen.seeder('Demo').skipped, isFalse);
    expect(Generator(paths).seeder('Demo').skipped, isTrue);
    expect(Generator(paths, force: true).seeder('Demo').overwritten, isTrue);

    final dry = Generator(paths, dryRun: true);
    final result = dry.model('Ghost');
    expect(result.skipped, isFalse);
    expect(File(result.path).existsSync(), isFalse);
  });
  test('make:model fills bootstrap/models.dart only when it exists', () {
    Generator(paths).model('Post');
    expect(File(paths.modelsRegistry).existsSync(), isFalse);

    File(paths.modelsRegistry).writeAsStringSync('''
import 'package:daravel/daravel.dart';
// <dartisan:imports>
// </dartisan:imports>

final List<ModelDefinition<Model>> models = <ModelDefinition<Model>>[
  // <dartisan:entries>
  // </dartisan:entries>
];
''');
    Generator(paths).model('Comment');
    Generator(paths).model('Comment');
    final registry = File(paths.modelsRegistry).readAsStringSync();
    expect(
      registry,
      contains("import 'package:demo_app/app/models/comment.dart';"),
    );
    expect('Comment.definition,'.allMatches(registry), hasLength(1));
    expect(registry, isNot(contains('Post.definition')));
  });

  test('make:model adds the model to the models barrel when it exists', () {
    // Without a barrel none is created (model:sync only hints at it).
    Generator(paths).model('Post');
    expect(File(paths.modelsBarrel).existsSync(), isFalse);
    // The barrel dartisan new writes.
    File(paths.modelsBarrel).writeAsStringSync('''
/// Every model.
library;

// <dartisan:exports>
export 'user.dart';

// </dartisan:exports>
''');
    Generator(paths).model('Comment');
    Generator(paths).model('Comment');
    Generator(paths, dryRun: true).model('Ghost');
    final barrel = File(paths.modelsBarrel).readAsStringSync();
    expect(barrel, '''
/// Every model.
library;

// <dartisan:exports>
export 'comment.dart';
export 'user.dart';

// </dartisan:exports>
''');
    // As dart format lays it out.
    expect(
      DartFormatter(languageVersion: DartFormatter.latestLanguageVersion)
          .format(barrel),
      barrel,
    );
  });

  group('models in folders (#480)', () {
    const registry = '''
import 'package:daravel/daravel.dart';
// <dartisan:imports>
// </dartisan:imports>

final List<ModelDefinition<Model>> models = <ModelDefinition<Model>>[
  // <dartisan:entries>
  // </dartisan:entries>
];
''';
    const barrel = '''
/// Every model.
library;

// <dartisan:exports>
export 'user.dart';

// </dartisan:exports>
''';
    setUp(() {
      File(paths.modelsRegistry).writeAsStringSync(registry);
      Directory(paths.models).createSync(recursive: true);
      File(paths.modelsBarrel).writeAsStringSync(barrel);
    });

    String read(String path) =>
        File(p.join(root.path, path)).readAsStringSync();

    test('a name with folders goes under lib/app/models, as in Laravel', () {
      final file = Generator(paths).model('Billing/Invoice');
      expect(
        p.relative(file.path, from: root.path).replaceAll(r'\', '/'),
        'lib/app/models/billing/invoice.dart',
      );
      expect(
        read('lib/app/models/billing/invoice.dart'),
        contains('final class Invoice extends Model'),
      );
      expect(
        read('bootstrap/models.dart'),
        allOf(
          contains(
            "import 'package:demo_app/app/models/billing/invoice.dart';",
          ),
          contains('  Invoice.definition,'),
        ),
      );
      expect(
        read('lib/app/models/models.dart'),
        contains("export 'billing/invoice.dart';\nexport 'user.dart';"),
      );
      // A folder name goes through the naming: no way out of the folder.
      final escaped = Generator(paths).model('../../../Evil/Thing');
      expect(
        p.relative(escaped.path, from: root.path).replaceAll(r'\', '/'),
        'lib/app/models/evil/thing.dart',
      );
      // Laravel's spelling, and a snake_case folder.
      Generator(paths).model(r'BillingRuns\RunItem');
      expect(
        File(p.join(paths.models, 'billing_runs', 'run_item.dart'))
            .existsSync(),
        isTrue,
      );
    });

    test('--path writes into a module models folder, which the registry '
        'and the barrel import', () {
      final gen = Generator(paths);
      final file = gen.model('Payment', path: 'lib/app/billing/models');
      expect(
        p.relative(file.path, from: root.path).replaceAll(r'\', '/'),
        'lib/app/billing/models/payment.dart',
      );
      expect(
        read('bootstrap/models.dart'),
        contains("import 'package:demo_app/app/billing/models/payment.dart';"),
      );
      expect(
        read('lib/app/models/models.dart'),
        contains("export '../billing/models/payment.dart';"),
      );
      // A folder under --path, and an absolute --path.
      gen.model(
        'Refunds/Refund',
        path: p.join(root.path, 'lib/app/billing/models'),
      );
      expect(
        File(p.join(root.path, 'lib/app/billing/models/refunds/refund.dart'))
            .existsSync(),
        isTrue,
      );
    });

    test('--path outside a models folder under lib/app is refused', () {
      for (final path in [
        'lib/app/billing',
        'lib/models',
        'test/app/models',
        'lib/app/billing/models/../services',
      ]) {
        expect(
          () => Generator(paths).model('Payment', path: path),
          throwsArgumentError,
          reason: path,
        );
      }
      expect(
        File(p.join(root.path, 'lib/app/billing/payment.dart')).existsSync(),
        isFalse,
      );
    });

    test('--path cannot leave the project: `\\` separates folders before '
        'the path is read, and no `.` or `..` part is taken', () {
      final outside = Directory(p.join(root.parent.path, 'tmp_480_escape'));
      addTearDown(() {
        if (outside.existsSync()) {
          outside.deleteSync(recursive: true);
        }
      });
      final escape = p.relative(
        p.join(outside.path, 'models'),
        from: p.join(root.path, 'lib', 'app'),
      );
      for (final path in [
        r'lib\app\..\..\..\tmp\models',
        'lib\\app\\${escape.replaceAll('/', r'\')}',
        'lib/app/$escape',
        p.join(outside.path, 'lib', 'app', 'models'),
      ]) {
        expect(
          () => Generator(paths).model('Payment', path: path),
          throwsArgumentError,
          reason: path,
        );
      }
      expect(outside.existsSync(), isFalse);
      // lib\app\..\..\..\tmp\models from the project.
      expect(
        File(p.join(root.parent.path, 'tmp', 'models', 'payment.dart'))
            .existsSync(),
        isFalse,
      );
      // A `.` or an empty part that stays inside is read as normalized.
      expect(
        p.basename(
          Generator(paths).model('Fee', path: 'lib/app/./fees//models').path,
        ),
        'fee.dart',
      );
      // `\` as a separator inside the project is fine.
      final file = Generator(paths)
          .model('Payment', path: r'lib\app\billing\models');
      expect(
        p.relative(file.path, from: root.path).replaceAll(r'\', '/'),
        'lib/app/billing/models/payment.dart',
      );
    }, testOn: '!windows');

    test('--path is compared with links resolved on both sides: a project '
        'reached through a link takes the resolved path the MCP server '
        'passes', () {
      final link = Link(
        p.join(root.parent.path, '${p.basename(root.path)}_link'),
      )..createSync(root.path);
      addTearDown(link.deleteSync);
      final linked = Generator(ProjectPaths.locate(link.path));
      final real = Directory(root.path).resolveSymbolicLinksSync();
      final file = linked.model(
        'Payment',
        path: p.join(real, 'lib', 'app', 'billing', 'models'),
      );
      expect(
        File(p.join(real, 'lib/app/billing/models/payment.dart')).existsSync(),
        isTrue,
      );
      expect(p.basename(file.path), 'payment.dart');
      // And the link's own spelling, from inside.
      linked.model(
        'Refund',
        path: p.join(link.path, 'lib', 'app', 'billing', 'models'),
      );
      expect(
        File(p.join(real, 'lib/app/billing/models/refund.dart')).existsSync(),
        isTrue,
      );
    }, testOn: '!windows');

    test('a class another model file declares is refused: the registry and '
        'the barrel would not compile', () {
      Generator(paths).model('Invoice', path: 'lib/app/billing/models');
      expect(
        () => Generator(paths).model('Invoice', path: 'lib/app/sales/models'),
        throwsA(
          isA<ArgumentError>().having(
            (e) => '${e.message}',
            'message',
            contains('lib/app/billing/models/invoice.dart already declares'),
          ),
        ),
      );
      expect(
        () => Generator(paths).model('Sales/Invoice'),
        throwsArgumentError,
      );
      expect(
        File(p.join(root.path, 'lib/app/sales/models/invoice.dart'))
            .existsSync(),
        isFalse,
      );
      expect(read('bootstrap/models.dart'), isNot(contains('sales')));
      // The same file again is the existing-file rule's, as before.
      expect(
        () => Generator(paths).model('Invoice', path: 'lib/app/billing/models'),
        isNot(
          throwsA(
            isA<ArgumentError>().having(
              (e) => '${e.message}',
              'message',
              contains('already declares'),
            ),
          ),
        ),
      );
    });

    test('a class of the name that is not a model (a DTO beside the '
        'models) does not refuse the model (#925)', () {
      Directory(p.join(root.path, 'lib/app/billing/models'))
          .createSync(recursive: true);
      File(p.join(root.path, 'lib/app/billing/models/invoice_data.dart'))
          .writeAsStringSync('final class Invoice {}\n');
      final file = Generator(paths)
          .model('Invoice', path: 'lib/app/sales/models');
      expect(
        p.relative(file.path, from: root.path).replaceAll(r'\', '/'),
        'lib/app/sales/models/invoice.dart',
      );
    });

    test('the refusal says the class is a model class of another file', () {
      Generator(paths).model('Invoice', path: 'lib/app/billing/models');
      expect(
        () => Generator(paths).model('Invoice', path: 'lib/app/sales/models'),
        throwsA(
          isA<ArgumentError>()
              .having((e) => e.name, 'name', 'name')
              .having(
                (e) => '${e.message}',
                'message',
                contains('already declares the model class Invoice'),
              ),
        ),
      );
    });

    test('a stub published before 1.30 imports a model of a module by a '
        'clean path', () {
      Generator(paths).model('Payment', path: 'lib/app/billing/models');
      Directory(p.join(root.path, 'stubs')).createSync();
      File(p.join(root.path, 'stubs', 'policy.model.stub')).writeAsStringSync(
        "import 'package:{{ package }}/app/models/{{ modelFile }}.dart';\n"
        "export '../models/{{ modelFile }}.dart';\n"
        'final class {{ class }} {}\n',
      );
      Generator(paths).policy('PaymentPolicy', model: 'Payment');
      final policy = read('lib/app/policies/payment_policy.dart');
      expect(
        policy,
        allOf(
          contains(
            "import 'package:demo_app/app/billing/models/payment.dart';",
          ),
          contains("export '../billing/models/payment.dart';"),
          isNot(contains('/../billing')),
        ),
      );
      // A relative path keeps the `..` that lead out of its folder.
      expect(
        cleanImportPaths("import '../../a/./b/../c.dart';\nimport 'x.dart';"),
        "import '../../a/c.dart';\nimport 'x.dart';",
      );
    });

    test('tinker imports the models of every models folder', () {
      Generator(paths).model('Payment', path: 'lib/app/billing/models');
      File(p.join(paths.models, 'user.dart'))
          .writeAsStringSync('final class User extends Model {}\n');
      expect(tinkerImports(paths), [
        'package:demo_app/app/billing/models/payment.dart',
        'package:demo_app/app/models/models.dart',
        'package:demo_app/app/models/user.dart',
      ]);
    });

    test('a generator that imports a model finds it in its folder', () {
      Generator(paths).model('Payment', path: 'lib/app/billing/models');
      final gen = Generator(paths);
      gen.policy('PaymentPolicy', model: 'Payment');
      gen.factory('Payment', model: 'Billing/Payment');
      gen.resource('PaymentResource');
      gen.observer('PaymentObserver', model: 'Payment');
      gen.controller('PaymentController', api: true, model: 'Payment');
      const import =
          "import 'package:demo_app/app/billing/models/payment.dart';";
      for (final path in [
        'lib/app/policies/payment_policy.dart',
        'database/factories/payment_factory.dart',
        'lib/app/http/resources/payment_resource.dart',
        'lib/app/observers/payment_observer.dart',
        'lib/app/http/controllers/payment_controller.dart',
        'bootstrap/policies.dart',
      ]) {
        expect(read(path), contains(import), reason: path);
      }
      // A model written in the same run, in a dry run too.
      final dry = Generator(paths, dryRun: true)
        ..model('Billing/Credit')
        ..policy('CreditPolicy', model: 'Credit');
      expect(dry.modelPath('Credit'), 'app/models/billing/credit.dart');
      // Not found anywhere: lib/app/models, as before.
      expect(Generator(paths).modelPath('Ghost'), 'app/models/ghost.dart');
    });

    test('make:job --model imports a model of a module', () {
      Generator(paths).model('Payment', path: 'lib/app/billing/models');
      Generator(paths).job(
        'SettlePayment',
        models: [JobModelField.tryParse('Billing/Payment')!],
      );
      expect(
        read('lib/app/jobs/settle_payment.dart'),
        allOf(
          contains(
            "import 'package:demo_app/app/billing/models/payment.dart';",
          ),
          contains('ModelRef<Payment> payment'),
        ),
      );
    });
  });

  test('make:policy --model refuses every ability until it is decided', () {
    Generator(paths).policy('OrderPolicy', model: 'Order');
    final policy = File(p.join(root.path, 'lib/app/policies/order_policy.dart'))
        .readAsStringSync();
    final answers = {
      for (final m in RegExp(
        r'Object\? (\w+)\([^)]*\) =>\s*([^;]+);',
      ).allMatches(policy))
        m.group(1): m.group(2),
    };
    expect(answers, {
      'viewAny': 'false',
      'view': 'false',
      'create': 'false',
      'update': 'false',
      'delete': 'false',
    });
  });

  test('ModelsBarrel.add keeps the exports sorted and once each', () {
    const empty = 'library;\n\n// <dartisan:exports>\n// </dartisan:exports>\n';
    final one = ModelsBarrel.add(empty, 'user.dart')!;
    expect(
      one,
      'library;\n\n// <dartisan:exports>\nexport \'user.dart\';\n\n'
      '// </dartisan:exports>\n',
    );
    expect(ModelsBarrel.add(one, 'user.dart'), isNull);
    expect(
      ModelsBarrel.add(one, 'author.dart'),
      contains("export 'author.dart';\nexport 'user.dart';"),
    );
    expect(ModelsBarrel.add('library;\n', 'user.dart'), isNull);
  });

  group('make:job --model', () {
    test('parses Model and Model:field', () {
      final named = JobModelField.tryParse('User:candidate')!;
      expect((named.model, named.field), ('User', 'candidate'));
      final plain = JobModelField.tryParse('blog_post')!;
      expect((plain.model, plain.field), ('BlogPost', 'blogPost'));
      expect(JobModelField.tryParse('User:Candidate'), isNull);
      expect(JobModelField.tryParse('User:a:b'), isNull);
      expect(JobModelField.tryParse('1User'), isNull);
    });

    test('writes ModelRef fields and literal tags without Horizon', () {
      final gen = Generator(paths)
        ..job(
          'SendReminder',
          models: const [JobModelField('User', 'candidate')],
        );
      expect(gen.log.first.skipped, isFalse);
      final source = File(p.join(paths.jobs, 'send_reminder.dart'))
          .readAsStringSync();
      expect(source, _sendReminder);
      expect(
        File(paths.jobsRegistry).readAsStringSync(),
        contains('JobDefinition(SendReminder.name, SendReminder.fromJson),'),
      );
    });

    test(
      'tags with HorizonTags.model when daravel_horizon is a dependency',
      () {
        File(p.join(root.path, 'pubspec.yaml')).writeAsStringSync(
          'name: demo_app\n'
          'dependencies:\n'
          '  daravel: ^1.27.0\n'
          '  daravel_horizon: ^1.27.0\n',
        );
        Generator(paths).job(
          'ScoreExam',
          models: const [
            JobModelField('User', 'candidate'),
            JobModelField('Exam', 'exam'),
          ],
        );
        final source = File(p.join(paths.jobs, 'score_exam.dart'))
            .readAsStringSync();
        expect(
          source,
          startsWith(
            "import 'package:daravel/daravel.dart';\n"
            "import 'package:daravel_horizon/daravel_horizon.dart';\n"
            "import 'package:demo_app/app/models/exam.dart';\n"
            "import 'package:demo_app/app/models/user.dart';\n",
          ),
        );
        expect(
          source,
          contains(
            '  List<String> get tags => [\n'
            '    HorizonTags.model(candidate),\n'
            '    HorizonTags.model(exam),\n'
            '  ];\n',
          ),
        );
        expect(
          source,
          contains(
            'const ScoreExam({required this.candidate, required this.exam});',
          ),
        );
        expect(source, isNot(contains("'User:")));
      },
    );

    test('without --model the job stub is unchanged', () {
      Generator(paths).job('Plain');
      final source = File(p.join(paths.jobs, 'plain.dart')).readAsStringSync();
      expect(source, contains('const Plain();'));
      expect(source, isNot(contains('tags')));
    });
  });
}

const String _sendReminder = r'''
import 'package:daravel/daravel.dart';
import 'package:demo_app/app/models/user.dart';

/// Queued job; dispatch with
/// `await Queue.dispatch(SendReminder(candidate: ModelRef.of(user)))`.
final class SendReminder extends Job {
  const SendReminder({required this.candidate});

  /// Stable registry key (see bootstrap/jobs.dart).
  static const String name = 'send-reminder';

  factory SendReminder.fromJson(Map<String, Object?> json) => SendReminder(
    candidate: ModelRef<User>(() => User.definition, json['candidate']!),
  );

  /// The [User], saved as its id and loaded fresh when the job runs.
  final ModelRef<User> candidate;

  @override
  String get jobName => name;

  @override
  int get tries => 3;

  @override
  List<Duration> get backoff => [10.seconds, 60.seconds];

  @override
  List<String> get tags => ['User:${candidate.id}'];

  @override
  Map<String, Object?> toJson() => {'candidate': candidate.toJson()};

  @override
  Future<void> handle(JobContext ctx) async {
    // final user = await candidate.resolve();
    // Do the work here.
  }
}
''';
