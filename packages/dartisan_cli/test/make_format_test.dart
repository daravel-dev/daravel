import 'dart:io';
import 'dart:isolate';

import 'package:dart_style/dart_style.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:dartisan_cli/src/region_format.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';

/// Every `make:*` command writes what `dart format` leaves alone, whatever
/// the length of the names, so that `dartisan check` and the CI workflow of
/// a new project pass after the generators have run.
void main() {
  late Directory root;
  late String project;
  late DartFormatter formatter;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('dartisan_make_format_');
    project = root.path;
    final repo = p.normalize(
      p.join(
        p.dirname(
          Isolate.resolvePackageUriSync(
            Uri.parse('package:dartisan_cli/dartisan_cli.dart'),
          )!.toFilePath(),
        ),
        '../../..',
      ),
    );
    final files = newProjectFiles(
      package: 'blog',
      appName: 'Blog',
      source: PathSource(repo),
    );
    for (final MapEntry(key: path, value: content) in files.entries) {
      File(p.join(project, path))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(content);
    }
    formatter = DartFormatter(
      languageVersion: RegionFormatter.forProject(project).languageVersion,
    );
  });

  tearDown(() => deleteTempDirectory(root));

  Generator generator({bool force = false}) =>
      Generator(ProjectPaths.locate(project), force: force);

  /// The files under the project that `dart format` would change.
  List<String> unformatted() => [
    for (final file in Directory(project).listSync(recursive: true))
      if (file is File && file.path.endsWith('.dart'))
        if (file.readAsStringSync() case final source
            when formatter.format(source) != source)
          p.relative(file.path, from: project),
  ];

  /// Runs every generator, in each of its forms, for the class name [n]:
  /// the stubs it rendered.
  Set<String> makeAll(Generator g, String n) {
    g
      ..model(n)
      ..model('${n}Kept', softDeletes: true)
      ..migration('touch_$n')
      ..migration('create_${n}_table', create: Naming.table(n))
      ..migration('change_${n}_table', table: Naming.table(n))
      ..seeder('${n}Seeder')
      ..factory(n, model: n)
      ..controller('${n}Page')
      ..controller('${n}Plain', api: true)
      ..controller(n, api: true, model: n)
      ..request('Store$n')
      ..middleware(n)
      ..job('Publish$n')
      ..job('Notify$n', models: [JobModelField.tryParse('$n:subject')!])
      ..job(
        'Merge$n',
        models: [
          JobModelField.tryParse(n)!,
          JobModelField.tryParse('User:candidate')!,
          JobModelField.tryParse('User:reviewer')!,
        ],
      )
      ..policy('${n}Gate')
      ..policy(n, model: n)
      ..queryFilter(n, model: n)
      ..event('${n}Published')
      ..listener('Log$n')
      ..listener('Mail$n', event: '${n}Published')
      ..resource('${n}Raw')
      ..resource(n, model: n)
      ..rule('${n}Rule')
      ..mail('${n}Mail')
      ..notification('${n}Notification')
      ..observer(n, model: n)
      ..provider(n)
      ..command(n)
      ..test(n)
      ..test('${n}Unit', unit: true);
    return {for (final file in g.log) p.basename(file.path)};
  }

  for (final name in const [
    'Tag',
    'Publication',
    'PublishPostToSubscribers',
    'QuarterlyInventoryReconciliationReport',
    'InternationalCustomerSubscriptionRenewalReminderConfirmation',
  ]) {
    test('for the name $name', () {
      final made = generator();
      makeAll(made, name);
      expect(made.log.where((file) => file.skipped), isEmpty);
      expect(unformatted(), isEmpty);
    });
  }

  test('no stub is left out above', () {
    // Each stub is replaced by one that says its name; model.id is written
    // by `model:sync --typed-ids`, whose region has its own tests.
    for (final name in builtInStubs.keys) {
      File(p.join(project, 'stubs', '$name.stub'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('// stub <$name>\n${builtInStubs[name]}');
    }
    makeAll(generator(), 'Tag');
    final used = {
      for (final file in Directory(project).listSync(recursive: true))
        if (file is File && file.path.endsWith('.dart'))
          for (final match in RegExp(
            '// stub <([^>]+)>',
          ).allMatches(file.readAsStringSync()))
            match.group(1),
    };
    expect(builtInStubs.keys.toSet().difference(used), {'model.id'});
  });

  test('a registry entry that was wrapped is not added again', () {
    const name = 'QuarterlyInventoryReconciliationReportForAuditors';
    generator().job(name);
    final registry = File(p.join(project, 'bootstrap', 'jobs.dart'));
    final once = registry.readAsStringSync();
    expect(once, contains('JobDefinition(\n'));
    generator(force: true).job(name);
    expect(registry.readAsStringSync(), once);
    // One whose name ends in the same words is another entry.
    generator().job('ReportForAuditors');
    expect(
      registry.readAsStringSync(),
      contains('  JobDefinition(ReportForAuditors.name,'),
    );
  });

  test('an entry between comments and in a block is not added again', () {
    generator().command('Prune');
    final registry = File(p.join(project, 'bootstrap', 'commands.dart'));
    final made = registry.readAsStringSync();
    for (final (entries, held) in const [
      ('SendMail.new, // nightly\n  PruneCommand.new,', true),
      ('/* core */\n  PruneCommand.new,', true),
      ('...[ PruneCommand.new, ],', true),
      ('SendMail.new, // was: Old.new, PruneCommand.new,', false),
      ('// PruneCommand.new,', false),
      ('AlsoPruneCommand.new,', false),
    ]) {
      final before = made.replaceFirst('PruneCommand.new,', entries);
      registry.writeAsStringSync(before);
      generator(force: true).command('Prune');
      expect(registry.readAsStringSync() == before, held, reason: entries);
    }
  });

  test('a registry laid out by hand is only added to', () {
    final registry = File(p.join(project, 'bootstrap', 'jobs.dart'));
    final byHand = registry.readAsStringSync().replaceFirst(
      '  // <dartisan:entries>',
      '  // <dartisan:entries>\n'
          '  JobDefinition( Mine.name,   Mine.fromJson ),',
    );
    registry.writeAsStringSync(byHand);
    generator().job('PublishPost');
    final after = registry.readAsStringSync();
    expect(after, contains('  JobDefinition( Mine.name,   Mine.fromJson ),\n'));
    expect(after, contains('JobDefinition(PublishPost.name,'));
  });

  test('a stub of the project that is no Dart is written as it is', () {
    const stub = 'not Dart at all: {{ class }} {{{\n\n\n';
    File(p.join(project, 'stubs', 'rule.stub'))
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(stub);
    generator().rule('Even');
    expect(
      File(p.join(project, 'lib', 'app', 'rules', 'even.dart'))
          .readAsStringSync(),
      stub.replaceAll('{{ class }}', 'Even'),
    );
  });
}
