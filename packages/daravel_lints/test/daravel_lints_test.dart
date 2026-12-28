import 'dart:io';

import 'package:daravel_lints/daravel_lints.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

List<String> rulesOf(List<LintIssue> issues) =>
    issues.map((i) => i.rule).toList();

void main() {
  test('no_dart_mirrors flags imports anywhere', () {
    final issues = lintSource(
      "import 'dart:mirrors';\nvoid main() {}\n",
      'bin/x.dart',
    );
    expect(rulesOf(issues), ['no_dart_mirrors']);
    expect(issues.single.line, 1);
  });

  test('no_print_in_app only in lib/ and only bare print', () {
    const source = '''
void f() {
  print('x');
  logger.print('ok');
  // daravel-lint-ignore: no_print_in_app
  print('allowed');
}
''';
    final issues = lintSource(source, 'lib/app/a.dart');
    expect(rulesOf(issues), ['no_print_in_app']);
    expect(issues.single.line, 2);
    expect(lintSource(source, 'tool/a.dart'), isEmpty);
  });

  test(
    'no_mutable_static_in_app flags mutable statics and globals in lib/app',
    () {
      const source = '''
var counter = 0;
final ok = 1;
class A {
  static int hits = 0;
  static final cache = <String, int>{};
  static const limit = 3;
  int instance = 0;
  static int get computed => 1;
  static final Map<String, Object> rules = {'a': 1};
  static final Set<String> seen = Set();
  static final blocked = const <String>[];
  final Map<String, int> perInstance = {};
}
final queue = <int>[];
''';
      final issues = lintSource(source, 'lib/app/services/a.dart');
      expect(rulesOf(issues).toSet(), {'no_mutable_static_in_app'});
      expect(issues.map((i) => i.line), [1, 4, 5, 10, 14]);
      expect(issues.first.message, contains("Cache.store('process')"));
      expect(issues[2].message, contains('empty collection'));
      expect(lintSource(source, 'lib/src/a.dart'), isEmpty);
    },
  );

  test(
    'no_sql_string_interpolation flags interpolated and concatenated SQL',
    () {
      const source = r'''
Future<void> f(String name, int id) async {
  await DB.select('SELECT * FROM users WHERE name = ?', [name]);
  await DB.select('SELECT * FROM users WHERE name = $name');
  await db.statement('DELETE FROM t WHERE id = ' + id.toString());
  query.whereRaw('lower(email) = ${name.toLowerCase()}');
  final e = RawExpression('count(${name})');
  query.orderByRaw('created_at desc');
  await DB.unprepared('DROP TABLE $name');
  await DB.unprepared('CREATE TABLE t (id int); CREATE INDEX t_id ON t (id)');
  other.select('$name'); // daravel-lint-ignore: no_sql_string_interpolation
}
''';
      final issues = lintSource(source, 'lib/app/repo.dart');
      expect(rulesOf(issues), List.filled(5, 'no_sql_string_interpolation'));
      expect(issues.map((i) => i.line), [3, 4, 5, 6, 8]);
      expect(issues.first.toString(), startsWith('lib/app/repo.dart:3:'));
    },
  );

  test('no_sql_string_interpolation: generic names need a database receiver, '
      'constants are safe', () {
    const source = r'''
const jsonPath = '$.meta.flags';
final class Paths {
  static const status = 'status';
}
Future<void> f(User user, String column, String input) async {
  user.raw('${column}_at');
  form.select('$column');
  raw('$column');
  query.whereRaw("json_extract(data, '${jsonPath}') = ?", [input]);
  query.whereRaw('${Paths.status} = ?' + ' AND 1 = 1', [input]);
  await DB.raw('count(${column})');
  await DB.table('users').select('$column');
  await User.query().where('a', 1).select('$column');
  await usersQuery.statement('DROP TABLE ' + input);
  query.whereRaw("json_extract(data, '${jsonPath}') = $input");
}
''';
    final issues = lintSource(source, 'lib/app/repo.dart');
    expect(rulesOf(issues).toSet(), {'no_sql_string_interpolation'});
    expect(issues.map((i) => i.line), [11, 12, 13, 14, 15]);
  });

  test(
    'unawaited_in_db_transaction flags queries that outlive the transaction',
    () {
      const source = '''
Future<void> f(User user, Map<String, int> totals) async {
  await DB.transaction(() async {
    await user.save();
    user.save();
    DB.table('logs').insert({'a': 1});
    unawaited(Post.query().where('id', 1).delete());
    order.save().ignore();
    for (final id in ids) {
      Tag.query().whereKey(id).update({'n': 1});
    }
    totals.update('a', (v) => v + 1);
    items.first;
    final pending = user.save();
    await pending;
    db.afterCommit(() => Mail.query().create({}));
    await DB.transaction(() async {
      user.touch();
    });
    return post.update({'title': 't'});
  });
  user.save(); // outside: not this rule's business
}
''';
      final issues = lintSource(source, 'lib/app/services/orders.dart');
      expect(rulesOf(issues).toSet(), {'unawaited_in_db_transaction'});
      expect(issues.map((i) => i.line), [4, 5, 6, 7, 9, 17]);
      expect(issues.first.message, contains('Add `await`'));
      expect(lintSource(source, 'lib/src/internal.dart'), isEmpty);
    },
  );

  test('invalid_validation_rule checks names and arguments', () {
    const source = '''
void routes(Router r) {
  r.post('/users', create).rules({
    'email': 'required|emial|max:255',
    'name': 'required|string|max',
    'age': ['nullable', 'integer', 'between:18'],
    'code': 'size:abc',
    'ok': 'required|string|max:255|in:a,b|unique:users,email',
    'terms': 'accepted|declined|accepted_if:a,b|declined_if:a,b',
    'dynamic': 'required|\$rule',
  });
}

final class StoreUser extends FormRequest {
  @override
  Map<String, Object> rules(Request request) => {'title': 'requird'};
}

Future<void> f(Request request, Map<String, Object?> data) async {
  await request.validate({'q': 'digits_between:1,x'});
  Validator(data, {'z': 'required'}); // daravel-lint-ignore: none
  Validator(data, {'z': 'nope'});
}
''';
    final issues = lintSource(source, 'lib/app/http/routes.dart');
    expect(rulesOf(issues).toSet(), {'invalid_validation_rule'});
    expect(issues.map((i) => i.line), [3, 4, 5, 6, 15, 19, 21]);
    expect(
      issues[0].message,
      'Unknown validation rule "emial" in '
      '"required|emial|max:255" (did you mean "email"?).',
    );
    expect(issues[1].message, contains('"max" needs 1 argument ("max:...")'));
    expect(issues[2].message, contains('"between" needs 2 arguments'));
    expect(issues[3].message, contains('expects a number, got "abc"'));
    expect(lintSource(source, 'lib/src/x.dart'), isEmpty);
  });

  test('invalid_validation_rule: a parameter that the rule does not know', () {
    String? problem(String dsl) => InvalidValidationRule.problemIn(dsl);
    for (final dsl in [
      'alpha:ascii|alpha_num:ascii|alpha_dash:ascii',
      'integer:strict|numeric:strict|boolean:strict',
      'distinct:strict,ignore_case|image:allow_svg',
      'uuid|uuid:0|uuid:4|uuid:max',
      'url:https,ftp|array:a,b',
    ]) {
      expect(problem(dsl), isNull, reason: dsl);
    }
    expect(
      problem('required|alpha:asci'),
      'Validation rule "alpha" does not know the parameter "asci" (it knows '
      'ascii) in "required|alpha:asci".',
    );
    for (final dsl in ['integer:strikt', 'uuid:9', 'uuid:v4', 'image:svg']) {
      expect(problem(dsl), contains('does not know the parameter'));
    }
    expect(problem('distinct:strict,ignorecase'), contains('"ignorecase"'));
  });

  test('invalid_validation_rule: a parameter in double quotes', () {
    String? problem(String dsl) => InvalidValidationRule.problemIn(dsl);
    for (final dsl in [
      'exists:users,email,name,"Doe, Jane"|max:"5"|alpha:"ascii"',
      'required_if:status,""',
    ]) {
      expect(problem(dsl), isNull, reason: dsl);
    }
    expect(problem('required_if:status,'), contains('needs 2 arguments'));
    expect(problem('max:"5,6"'), contains('expects a number, got "5,6"'));
  });

  test('invalid_validation_rule: a | in a pattern that is an entry of a list '
      'is the pattern\'s', () {
    const source = r'''
void routes(Router r) {
  r.post('/users', create).rules({
    'a': ['required', r'regex:/^(foo|bar)$/', 'not_regex:/a|b/i'],
    'b': ['required', r'regex:/^a$/|emial'],
    'c': r'required|regex:/^(foo|bar)$/',
  });
}
''';
    final issues = lintSource(
      source,
      'lib/routes/api.dart',
      rules: const [InvalidValidationRule()],
    );
    expect(issues.map((i) => i.line), [4, 5]);
  });

  test('lintProject walks the project and checks registries', () async {
    final root = await Directory.systemTemp.createTemp('daravel_lints_');
    addTearDown(() => root.delete(recursive: true));
    void write(String path, String content) {
      final file = File(p.join(root.path, path));
      file.parent.createSync(recursive: true);
      file.writeAsStringSync(content);
    }

    write('lib/app/models/user.dart', 'class User { static var count = 0; }\n');
    write('lib/app/jobs/send_mail.dart', 'class SendMail {}\n');
    write('lib/app/jobs/orphan.dart', 'class Orphan {}\n');
    write('database/migrations/m_1_create_users.dart', 'class M {}\n');
    write(
      'bootstrap/jobs.dart',
      "import 'package:demo/app/jobs/send_mail.dart';\n",
    );
    write(
      'bootstrap/migrations.dart',
      "import '../database/migrations/m_1_create_users.dart';\n",
    );
    write(
      'test/ignored_test.dart',
      "void main() { print('fine in tests'); }\n",
    );

    final issues = lintProject(root.path);
    expect(rulesOf(issues), [
      'no_mutable_static_in_app',
      'registry_entry_missing',
    ]);
    expect(issues.last.path, 'lib/app/jobs/orphan.dart');
    expect(issues.last.message, contains('bootstrap/jobs.dart'));
  });
  test('seeders called by a registered seeder are registered', () async {
    final root = await Directory.systemTemp.createTemp('daravel_lints_');
    addTearDown(() => root.delete(recursive: true));
    void write(String path, String content) {
      final file = File(p.join(root.path, path));
      file.parent.createSync(recursive: true);
      file.writeAsStringSync(content);
    }

    write(
      'bootstrap/seeders.dart',
      "import '../database/seeders/database_seeder.dart';\n",
    );
    write(
      'database/seeders/database_seeder.dart',
      "import 'candidate_seeder.dart';\nclass DatabaseSeeder {}\n",
    );
    // Reached through candidate_seeder.dart, two levels down.
    write(
      'database/seeders/candidate_seeder.dart',
      "import './question_seeder.dart';\nclass CandidateSeeder {}\n",
    );
    write('database/seeders/question_seeder.dart', 'class QuestionSeeder {}\n');
    write('database/seeders/orphan_seeder.dart', 'class OrphanSeeder {}\n');
    // A job imported by a registered job still needs its own definition.
    write(
      'bootstrap/jobs.dart',
      "import 'package:demo/app/jobs/send_mail.dart';\n",
    );
    write(
      'lib/app/jobs/send_mail.dart',
      "import 'retry_mail.dart';\nclass SendMail {}\n",
    );
    write('lib/app/jobs/retry_mail.dart', 'class RetryMail {}\n');

    expect(checkRegistries(root.path).map((i) => i.path).toList()..sort(), [
      'database/seeders/orphan_seeder.dart',
      'lib/app/jobs/retry_mail.dart',
    ]);
  });
  test('models are checked only once bootstrap/models.dart exists', () async {
    final root = await Directory.systemTemp.createTemp('daravel_lints_');
    addTearDown(() => root.delete(recursive: true));
    void write(String path, String content) {
      final file = File(p.join(root.path, path));
      file.parent.createSync(recursive: true);
      file.writeAsStringSync(content);
    }

    write('lib/app/models/user.dart', 'final class User {}\n');
    write('lib/app/models/post.dart', 'class Post {}\n');
    // The models barrel declares no class: nothing to register.
    write(
      'lib/app/models/models.dart',
      "/// Every model.\nlibrary;\n\n// <dartisan:exports>\n"
          "export 'post.dart';\nexport 'user.dart';\n// </dartisan:exports>\n",
    );
    // Neither do an enum, a typedef or an extension next to the models
    // (every registry registers classes); these were reported before.
    write('lib/app/models/status.dart', 'enum Status { draft, published }\n');
    write(
      'lib/app/models/scopes.dart',
      'typedef Scope = void Function();\nextension PostScopes on Object {}\n',
    );
    // A sealed or abstract base class still counts.
    write('lib/app/models/base.dart', 'abstract base class Base {}\n');
    expect(checkRegistries(root.path), isEmpty, reason: 'no registry yet');

    write(
      'bootstrap/models.dart',
      "import 'package:demo/app/models/user.dart';\n",
    );
    final issues = checkRegistries(root.path);
    expect(issues.map((i) => i.path).toList()..sort(), [
      'lib/app/models/base.dart',
      'lib/app/models/post.dart',
    ]);
    expect(issues.first.message, contains('bootstrap/models.dart'));
  });
  test('models and jobs in subfolders and module folders are checked by '
      'their path (#480)', () async {
    final root = await Directory.systemTemp.createTemp('daravel_lints_');
    addTearDown(() => root.delete(recursive: true));
    void write(String path, String content) {
      final file = File(p.join(root.path, path));
      file.parent.createSync(recursive: true);
      file.writeAsStringSync(content);
    }

    write('lib/app/models/user.dart', 'final class User {}\n');
    write('lib/app/models/billing/invoice.dart', 'final class Invoice {}\n');
    write('lib/app/billing/models/payment.dart', 'final class Payment {}\n');
    // Same file name in another module: registered by its own path only.
    write('lib/app/shop/models/payment.dart', 'final class ShopPayment {}\n');
    write('lib/app/billing/models/refunds/refund.dart', 'class Refund {}\n');
    write('lib/app/billing/jobs/charge.dart', 'class Charge {}\n');
    write('lib/app/billing/jobs/orphan.dart', 'class Orphan {}\n');
    // Not a models folder: never a model.
    write('lib/app/billing/services/biller.dart', 'class Biller {}\n');
    write(
      'bootstrap/models.dart',
      "import 'package:demo/app/models/user.dart';\n"
          "import 'package:demo/app/models/billing/invoice.dart';\n"
          'import "package:demo/app/billing/models/payment.dart";\n',
    );
    write(
      'bootstrap/jobs.dart',
      "import '../lib/app/billing/jobs/charge.dart';\n",
    );
    final issues = checkRegistries(root.path);
    expect(issues.map((i) => i.path).toList()..sort(), [
      'lib/app/billing/jobs/orphan.dart',
      'lib/app/billing/models/refunds/refund.dart',
      'lib/app/shop/models/payment.dart',
    ]);
    expect(
      issues.map((i) => i.message),
      contains(
        'lib/app/shop/models/payment.dart is not imported by '
        'bootstrap/models.dart; it will never run. Add it to the registry '
        '(dartisan make:* does this).',
      ),
    );
  });
  test('inAppFolder and appFolderFiles find the models folders under '
      'lib/app (#480)', () async {
    expect(inAppFolder('lib/app/models/user.dart', 'models'), isTrue);
    expect(inAppFolder(r'lib\app\billing\models\x.dart', 'models'), isTrue);
    expect(inAppFolder('lib/app/billing/models/a/b.dart', 'models'), isTrue);
    expect(inAppFolder('lib/app/models.dart', 'models'), isFalse);
    expect(inAppFolder('lib/app/billing/models', 'models'), isFalse);
    expect(inAppFolder('lib/models/user.dart', 'models'), isFalse);
    expect(inAppFolder('lib/src/models/user.dart', 'models'), isFalse);
    expect(inAppFolder('test/app/models/user.dart', 'models'), isFalse);
    expect(inAppFolder('lib/app/models/notes.txt', 'models'), isFalse);
    expect(inAppFolder('lib/app/billing/jobs/x.dart', 'models'), isFalse);
    // No part that could lead out of lib/app, and names as written.
    for (final path in [
      'lib/app/../../../tmp/models/x.dart',
      r'lib\app\..\..\tmp\models\x.dart',
      'lib/app/models/../../../x/models/y.dart',
      'lib/app/./models/x.dart',
      'lib/app//models/x.dart',
      'lib/app/Models/x.dart',
    ]) {
      expect(inAppFolder(path, 'models'), isFalse, reason: path);
    }
    final root = await Directory.systemTemp.createTemp('daravel_lints_');
    addTearDown(() => root.delete(recursive: true));
    for (final path in [
      'lib/app/models/user.dart',
      'lib/app/billing/models/payment.dart',
      'lib/app/billing/services/biller.dart',
    ]) {
      File(p.join(root.path, path))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('class X {}\n');
    }
    expect(
      [
        for (final f in appFolderFiles(root.path, 'models'))
          p.relative(f.path, from: root.path).replaceAll(r'\', '/'),
      ],
      ['lib/app/billing/models/payment.dart', 'lib/app/models/user.dart'],
    );
    expect(appFolderFiles(p.join(root.path, 'none'), 'models'), isEmpty);
    // A link back up is not followed: the walk ends.
    if (!Platform.isWindows) {
      Link(p.join(root.path, 'lib/app/billing/models/loop'))
          .createSync(p.join(root.path, 'lib'));
      expect(appFolderFiles(root.path, 'models'), hasLength(2));
    }
  });
  test('one model class in two model files is reported: the registry and '
      'the barrel would not compile (#480)', () async {
    final root = await Directory.systemTemp.createTemp('daravel_lints_');
    addTearDown(() => root.delete(recursive: true));
    void write(String path, String content) {
      File(p.join(root.path, path))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(content);
    }

    write(
      'lib/app/billing/models/invoice.dart',
      'final class Invoice extends Model {}\n',
    );
    write(
      'lib/app/sales/models/invoice.dart',
      'final class Invoice extends Model {}\n',
    );
    // Another class of the name that is no model is not reported.
    write('lib/app/models/helpers.dart', 'class Invoice2 {}\nclass X {}\n');
    write(
      'bootstrap/models.dart',
      "import 'package:demo/app/billing/models/invoice.dart';\n"
          "import 'package:demo/app/sales/models/invoice.dart';\n"
          "import 'package:demo/app/models/helpers.dart';\n",
    );
    final issues = checkRegistries(root.path);
    expect(issues, hasLength(1));
    expect(issues.single.rule, 'registry_entry_missing');
    expect(issues.single.path, 'lib/app/sales/models/invoice.dart');
    expect(
      issues.single.message,
      allOf(
        contains('declares the model Invoice'),
        contains('lib/app/billing/models/invoice.dart'),
      ),
    );
    expect(duplicateModelClasses(appFolderFiles(root.path, 'models')).keys, [
      'Invoice',
    ]);
  });
  test('invalid_timezone checks scheduler zone names', () {
    const source = '''
void consoleRoutes(Schedule schedule) {
  schedule.command('a').daily().timezone('Asia/Jakarta');
  schedule.command('b').daily().timezone('UTC');
  schedule.command('c').daily().timezone('asia/jakarta');
  schedule.command('d').daily().timezone('Mars/Base');
  schedule.command('e').daily().timezone(const Duration(hours: 7));
  schedule.command('f').daily().timezone(zone);
}
''';
    final issues = lintSource(source, 'routes/console.dart');
    expect(issues.map((i) => i.rule).toSet(), {'invalid_timezone'});
    expect(issues.map((i) => i.line), [4, 5]);
    expect(issues[0].message, contains('did you mean "Asia/Jakarta"?'));
    expect(issues[1].message, contains('Unknown time zone "Mars/Base"'));
    expect(lintSource(source, 'lib/src/x.dart'), isEmpty);
  });

  group('no_inline_js_interpolation', () {
    const rule = [NoInlineJsInterpolation()];

    test('flags a Dart value inside an on* attribute, at the value', () {
      const source = r'''
String card(String id, String name) =>
    '<button onclick="join(\'$id\', \'${name}\')">Join</button>';
String image(String src) => "<img src=x onerror='load($src)'>";
String link(String id) => '<a href=# onclick=go($id)>x</a>';
''';
      final issues = lintSource(source, 'lib/resources/views/card.dart');
      expect(rulesOf(issues), List.filled(3, 'no_inline_js_interpolation'));
      final lines = source.split('\n');
      expect([for (final i in issues) i.line], [2, 3, 4]);
      // The column points at the first interpolation, not the literal.
      expect(issues[0].column, lines[1].indexOf(r'$id') + 1);
      expect(issues[1].column, lines[2].indexOf(r'$src') + 1);
      expect(issues[0].message, contains('addEventListener'));
    });

    test('flags a JavaScript template value in a page script', () {
      const source = r'''
String page() => """
<script>
  card.innerHTML = `
    <div class="m-title">\${escapeHtml(m.name)}</div>
    <button onclick="handleJoinMeeting('\${meetingId}', '\${m.name}')">
    <button onclick="openModal()">Edit</button>
    <button onclick="handleDeleteMeeting('\${meetingId}')">
  `;
</script>
""";
''';
      final issues = lintSource(source, 'lib/resources/views/page.dart');
      // One finding per attribute, each in the one long literal.
      expect(rulesOf(issues), List.filled(2, 'no_inline_js_interpolation'));
      expect([for (final i in issues) i.line], [5, 7]);
      expect(
        issues.first.column,
        source.split('\n')[4].indexOf(r'\${meetingId}') + 1,
      );
    });

    test('leaves handlers without values and values outside them', () {
      const source = r'''
String a(String label, String id, String t) =>
    '<button onclick="openModal()" title="$t">${label}</button>'
    '<button data-id="$id" class="join">Join</button>'
    '<p>Depends on: $label</p>'
    '<script>element.onclick = () => go(${id});</script>';
String b() => r'<button onclick="go()">${notDart}</button>';
''';
      expect(lintSource(source, 'lib/app/a.dart', rules: rule), isEmpty);
    });

    test('is silenced by an ignore comment and skips lib/src', () {
      const source = r'''
String card(String json) =>
    // daravel-lint-ignore: no_inline_js_interpolation
    '<button onclick="join($json)">Join</button>';
String other(String id) => '<a onclick="go($id)">x</a>';
''';
      final issues = lintSource(source, 'lib/app/a.dart', rules: rule);
      expect([for (final i in issues) i.line], [4]);
      expect(lintSource(source, 'lib/src/a.dart', rules: rule), isEmpty);
    });

    test('decodes escapes before it looks for the attribute', () {
      // \x6f\x6e is "on" and \x22 a double quote in the Dart value.
      const source = r'''
String a(String id) => '<b \x6f\x6eclick=\x22go($id)\x22>x</b>';
''';
      final issues = lintSource(source, 'lib/app/a.dart', rules: rule);
      expect(issues.single.column, source.indexOf(r'$id') + 1);
    });
  });

  group('prefer_sql_identifier', () {
    const rule = [PreferSqlIdentifier()];

    test('is opt-in: not in the default rules', () {
      expect(
        defaultRules.map((r) => r.name),
        isNot(contains('prefer_sql_identifier')),
      );
      const source = '''
void f(String sort) => DB.table('users').orderBy(sort);
''';
      expect(lintSource(source, 'lib/app/a.dart'), isEmpty);
      expect(
        rulesWith(['prefer_sql_identifier']).map((r) => r.name),
        contains('prefer_sql_identifier'),
      );
      expect(rulesWith(const []).length, defaultRules.length);
      expect(() => rulesWith(['nope']), throwsArgumentError);
    });

    test('reports computed column names', () {
      const source = r'''
Future<void> f(Request request, String sort, String col) async {
  await DB.table('users').orderBy(sort).get();
  await User.query().where(request.input('field'), 1).get();
  await DB.table('users').where('a', 1).whereIn('t_$col', [1]).get();
  await DB.table('users').select(['id', col]).get();
  final q = DB.table('users');
  q.orderByDesc(col);
  await q.pluck('name', col);
}
''';
      final issues = lintSource(source, 'lib/app/a.dart', rules: rule);
      expect([for (final i in issues) i.line], [2, 3, 4, 5, 7, 8]);
      expect(issues.first.rule, 'prefer_sql_identifier');
      expect(issues.first.message, contains('SqlIdentifier'));
    });

    test('reports computed column names in the or* forms (#542)', () {
      const source = r'''
Future<void> f(String col) async {
  final q = DB.table('users');
  q.orWhereNotNull(col);
  q.orWhereNotIn(col, [1]);
  q.orWhereBetween(col, 1, 2);
  q.orWhereNotBetween(col, 1, 2);
  q.orWhereColumn('a', '=', col);
  q.orWhereColumn(col, '=', 'a');
  q.orWhereLike(col, 'x%');
  q.orWhereDate(col, '2026-01-01');
  q.orWhereYear(col, 2026);
  q.orWhereMonth(col, 1);
  q.orWhereDay(col, 1);
  q.orWhereJsonContains(col, 'x');
  q.orWhereJsonLength(col, 1);
  q.orWhereAny([col], '=', 1);
  q.orWhereAll([col], '=', 1);
  q.orWhereNone([col], '=', 1);
}
''';
      final issues = lintSource(source, 'lib/app/a.dart', rules: rule);
      expect(
        [for (final i in issues) i.line],
        [for (var line = 3; line <= 18; line++) line],
      );
    });

    test('reports computed column names of every whereLike form', () {
      const source = r'''
Future<void> f(String col) async {
  await DB.table('users').whereLike(col, 'a%').get();
  await DB.table('users').orWhereLike(col, 'a%').get();
  await User.query().whereNotLike(col, 'a%').get();
  await User.query().orWhereNotLike(col, 'a%').get();
  await DB.table('users').whereNotLike('name', 'a%').get();
}
''';
      final issues = lintSource(source, 'lib/app/a.dart', rules: rule);
      expect([for (final i in issues) i.line], [2, 3, 4, 5]);
    });

    test('accepts literals, constants, SqlIdentifier and whitelists', () {
      const source = r'''
const sortColumn = 'name';
Future<void> f(String input, SqlIdentifier typed, List<int> ids) async {
  final checked = SqlIdentifier(input);
  final maybe = SqlIdentifier.tryParse(input)!;
  final literal = 'email';
  await DB.table('users')
      .select(['id', 'users.name', checked])
      .where('email', 'a')
      .where((QueryBuilder q) => q.where('a', 1))
      .where({'a': 1})
      .whereIn(typed, ids)
      .orderBy(sortColumn)
      .orderBy(SqlIdentifier(input))
      .orderBy(maybe)
      .orderBy(literal)
      .orderBy(input == 'name' ? 'name' : 'id')
      .orderBy(switch (input) { 'age' => 'age', _ => 'id' })
      .orderBy(DB.raw('LENGTH(name)'))
      .get();
  ids.where((id) => id > 1);
  [input].where(isNotEmpty);
}
''';
      expect(lintSource(source, 'lib/app/a.dart', rules: rule), isEmpty);
    });

    // string_column_name recommends these, so this rule must not report
    // them: a typed column is a name the code wrote, checked by the
    // compiler.
    test('accepts typed columns and their conditions', () {
      const source = r'''
Future<void> f(String sort) async {
  await User.query()
      .orderByDesc(User.cols.id)
      .where(User.cols.email, 'a')
      .where(User.cols.age.gte(18))
      .orWhere(User.cols.name.startsWith('A'))
      .select([User.cols.id, User.cols.name])
      .get();
  await User.query().orderBy(sort).get();
}
''';
      final issues = lintSource(source, 'lib/app/a.dart', rules: rule);
      expect([for (final i in issues) i.line], [9]);
    });

    // whereIn, whereNull and the like take a String, so a typed column is
    // passed as its name: the same compile-time checked column (#707).
    test('accepts the name of a typed column (#707)', () {
      const source = r'''
Future<void> f(List<int> ids) async {
  await Post.query()
      .whereIn(Post.cols.userId.name, ids)
      .whereNotIn(Post.cols.userId.name, ids)
      .orWhereIn(Post.cols.userId.name, ids)
      .whereNull(Post.cols.deletedAt.name)
      .whereNotNull(Post.cols.publishedAt.name)
      .orWhereNull(Post.cols.deletedAt.name)
      .whereIn((Post.cols.userId.name), ids)
      .whereIn(Post.cols.name.name, ['a'])
      .get();
}
''';
      expect(lintSource(source, 'lib/app/a.dart', rules: rule), isEmpty);
    });

    test('accepts the name of a typed column inside the model (#707)', () {
      const source = r'''
final class Post extends Model {
  static const cols = (
    userId: ModelColumn<Post, int>('user_id'),
    deletedAt: ModelColumn<Post, DateTime?>('deleted_at'),
  );
  static ModelQuery<Post> byAuthors(List<int> ids) =>
      query().whereIn(cols.userId.name, ids).whereNull(cols.deletedAt.name);
}
''';
      expect(
        lintSource(source, 'lib/app/models/post.dart', rules: rule),
        isEmpty,
      );
    });

    test('still reports a name that is not a typed column (#707)', () {
      const source = r'''
Future<void> f(Field field, Author author, List<int> ids) async {
  await Post.query().whereIn(field.name, ids).get();
  await Post.query().whereNull(author.profile.name).get();
  await Post.query().whereIn(Post.cols.userId.label, ids).get();
  await Post.query().whereIn(Post.columns.userId.name, ids).get();
  await Post.query().whereIn(author.name.name, ids).get();
}
''';
      final issues = lintSource(source, 'lib/app/a.dart', rules: rule);
      expect([for (final i in issues) i.line], [2, 3, 4, 5, 6]);
    });

    // The `where` static make:model writes forwards its argument; the
    // rule reports the caller instead.
    test('skips the statics region dartisan writes', () {
      const source = r'''
final class User extends Model {
  // <dartisan:statics>
  static ModelQuery<User> where(
    Object column, [
    Object? operatorOrValue = QueryBuilder.absent,
    Object? value = QueryBuilder.absent,
  ]) => query().where(column, operatorOrValue, value);
  // </dartisan:statics>

  static ModelQuery<User> byColumn(Object column) =>
      query().where(column, 1);
}
''';
      final issues = lintSource(
        source,
        'lib/app/models/user.dart',
        rules: rule,
      );
      expect([for (final i in issues) i.line], [11]);
    });

    // The `where` static 1.27 wrote (#322), still in models synced then:
    // the same region, so the same skip, whatever its parameters are named.
    test('skips the 1.27 where static of the statics region (#322)', () {
      const source = r'''
final class Region extends Model {
  // <dartisan:statics>
  static ModelQuery<Region> query() => definition.query();
  static ModelQuery<Region> where(Object column, [Object? op, Object? value]) =>
      query().where(column, op, value);
  // </dartisan:statics>
}

Future<void> f(String sort) async {
  await Region.where('code', 'x').get();
  await Region.where(sort).get();
}
''';
      final issues = lintSource(
        source,
        'lib/app/models/region.dart',
        rules: rule,
      );
      // Nothing in the region. (A call through the model class, as
      // Region.where(sort), is not judged yet: the rule reads receivers
      // named like a query or database, not class names.)
      expect(issues, isEmpty);
    });

    test('is silenced by an ignore comment and skips lib/src', () {
      const source = '''
void f(String sort) {
  // daravel-lint-ignore: prefer_sql_identifier
  DB.table('users').orderBy(sort);
  DB.table('users').orderBy(sort);
}
''';
      final issues = lintSource(source, 'lib/app/a.dart', rules: rule);
      expect([for (final i in issues) i.line], [4]);
      expect(lintSource(source, 'lib/src/a.dart', rules: rule), isEmpty);
    });
  });

  group('LintConfig', () {
    test('defaults, opt-in rules on, default rules off', () {
      expect(LintConfig().rules.map((r) => r.name), [
        for (final r in defaultRules) r.name,
      ]);
      final config = LintConfig(
        enabled: ['prefer_sql_identifier'],
        disabled: ['no_print_in_app', registryRuleName],
      );
      final names = config.rules.map((r) => r.name);
      expect(names, contains('prefer_sql_identifier'));
      expect(names, isNot(contains('no_print_in_app')));
      expect(config.registries, isFalse);
    });

    test('overrides go on top; a name in both is off', () {
      final config = LintConfig(disabled: ['no_print_in_app']).withOverrides(
        enable: ['no_print_in_app', 'prefer_sql_identifier'],
        disable: ['prefer_sql_identifier'],
      );
      final names = config.rules.map((r) => r.name);
      expect(names, contains('no_print_in_app'));
      expect(names, isNot(contains('prefer_sql_identifier')));
    });

    test('an unknown name throws, listing the names', () {
      expect(
        () => LintConfig(enabled: ['nope']),
        throwsA(
          isA<ArgumentError>().having(
            (e) => '${e.message}',
            'message',
            contains('prefer_sql_identifier'),
          ),
        ),
      );
    });

    test('a project without analysis_options.yaml runs the defaults', () {
      final root = Directory.systemTemp.createTempSync('lint_config');
      addTearDown(() => root.deleteSync(recursive: true));
      final config = lintConfig(root.path);
      expect(config.source, isNull);
      expect(config.rules.length, defaultRules.length);
      expect(config.warnings, isEmpty);
    });
  });

  test(
    'invalid_validation_rule: where conditions of unique/exists in pairs',
    () {
      const source = '''
void routes(Router r) {
  r.post('/users', create).rules({
    'a': 'unique:users,email,NULL,id,account_id,1',
    'b': 'exists:users,id,active,1',
    'c': 'unique:users,email,NULL,id|exists:users,id',
    'd': 'unique:users,email,NULL,id,account_id',
    'e': 'exists:users,id,active',
  });
}
''';
      final issues = lintSource(source, 'lib/app/http/routes.dart');
      expect(issues.map((i) => i.line), [6, 7]);
      expect(issues.first.message, contains('column,value pairs'));
    },
  );

  group('string_validation_rule', () {
    const rule = [StringValidationRule()];

    test('is opt-in', () {
      expect(
        defaultRules.map((r) => r.name),
        isNot(contains('string_validation_rule')),
      );
      expect(
        optionalRules.map((r) => r.name),
        contains('string_validation_rule'),
      );
    });

    test('reports a string a chain can replace, naming the chain', () {
      const source = r'''
Future<void> f(Request request) => request.validate({
  'email': 'required|email|max:255',
  'tags': ['array', Rules.distinct()],
  'slug': 'regex:/^[a-z]+$/',
});
''';
      final issues = lintSource(source, 'lib/app/a.dart', rules: rule);
      expect([for (final i in issues) i.line], [2, 3]);
      expect(
        issues.first.message,
        'Write the rules as a Rules chain: '
        'Rules.required().email().max(255)',
      );
      expect(issues.last.message, endsWith('Rules.array()'));
    });

    test('form request rules() and Validator maps too', () {
      const source = '''
final class StoreUser extends FormRequest {
  @override
  Map<String, Object> rules() => {'name': 'required|string'};
}
final v = Validator({}, {'age': 'integer|min:18'});
''';
      final issues = lintSource(source, 'lib/app/a.dart', rules: rule);
      expect([for (final i in issues) i.line], [3, 5]);
    });

    test('ruleChainSource', () {
      expect(
        ruleChainSource('nullable|unique:users,email'),
        "Rules.nullable().unique('users', 'email')",
      );
      expect(ruleChainSource('boolean:strict'), 'Rules.boolean(strict: true)');
      expect(
        ruleChainSource('required|bool: strict'),
        'Rules.required().boolean(strict: true)',
      );
      expect(ruleChainSource('regex:/a/'), isNull);
      expect(ruleChainSource(''), isNull);
    });
  });

  group('string_column_name', () {
    const model = '''
final class User extends Model {
  static const cols = (
    id: ModelColumn<User, int>('id'),
    email: ModelColumn<User, String>('email'),
    emailVerifiedAt: ModelColumn<User, DateTime?>('email_verified_at'),
    // model:sync renamed a field that would clash.
    hashCode2: ModelColumn<User, int>('hash_code'),
  );
}
''';
    final index = ModelColumnIndex.ofSource(model);
    final rule = [StringColumnName(index)];

    test('the index reads each field from cols, never from the name', () {
      expect(index.models, ['User']);
      expect(index.fieldOf('User', 'email_verified_at'), 'emailVerifiedAt');
      expect(index.fieldOf('User', 'hash_code'), 'hashCode2');
      expect(index.fieldOf('User', 'nope'), isNull);
      expect(index.fieldOf('Post', 'id'), isNull);
    });

    test('reports a column string of a model query, naming the token', () {
      const source = '''
Future<void> f() async {
  await User.query().where('email', 'a').orderBy('email_verified_at').get();
  await User.where('id', 1).latest('id').pluck('email', 'id');
  await User.query().select(['id', 'email']).count('id');
}
''';
      final issues = lintSource(source, 'lib/app/a.dart', rules: rule);
      expect([for (final i in issues) i.line], [2, 2, 3, 3, 3, 3, 4, 4, 4]);
      // Within a line, in the order the calls are visited (outer first).
      expect(
        {for (final i in issues.take(2)) i.message.split(':').first},
        {'Use User.cols.email', 'Use User.cols.emailVerifiedAt'},
      );
    });

    test('leaves alone what the token cannot replace', () {
      const source = '''
Future<void> f(String column) async {
  await User.query().whereIn('email', ['a']).whereNull('email').get();
  await User.query().where('missing_column', 1).where(column, 1).get();
  await DB.table('users').where('email', 'a').get();
  await Post.query().where('email', 'a').get();
  await User.query().where('users.email', 'a').get();
}
''';
      expect(lintSource(source, 'lib/app/a.dart', rules: rule), isEmpty);
      expect(
        lintSource(
          "final q = User.query().where('email', 1);",
          'lib/src/x.dart',
          rules: rule,
        ),
        isEmpty,
      );
    });

    test('forProject reads lib/app/models', () {
      final root = Directory.systemTemp.createTempSync('string_columns');
      addTearDown(() => root.deleteSync(recursive: true));
      File('${root.path}/lib/app/models/user.dart')
        ..createSync(recursive: true)
        ..writeAsStringSync(model);
      final (found, warning) = StringColumnName.forProject(root.path);
      expect(warning, isNull);
      expect(found.index.fieldOf('User', 'email'), 'email');
      final (empty, _) = StringColumnName.forProject('${root.path}/none');
      expect(empty.index.models, isEmpty);
    });

    test('forProject reads every models folder under lib/app (#480)', () {
      final root = Directory.systemTemp.createTempSync('string_columns');
      addTearDown(() => root.deleteSync(recursive: true));
      File('${root.path}/lib/app/billing/models/user.dart')
        ..createSync(recursive: true)
        ..writeAsStringSync(model);
      final (found, _) = StringColumnName.forProject(root.path);
      expect(found.index.fieldOf('User', 'email'), 'email');
    });
  });
}
