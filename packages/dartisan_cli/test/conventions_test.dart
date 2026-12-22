import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_lints/daravel_lints.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:test/test.dart';

/// The `conventions` text names what exists. Its Dart code is compiled and
/// tested in `packages/daravel/test/docs/conventions_examples_test.dart`.
void main() {
  test('every dartisan command it names is a command', () {
    final runner = DartisanRunner(
      () =>
          Application.configure(basePath: Directory.systemTemp.path)
              .withEnv(const {'APP_ENV': 'testing'})
              .create(),
    );
    final named = {
      for (final match in RegExp(
        '`dartisan ([a-z][a-z0-9:-]*)',
      ).allMatches(daravelConventions))
        match[1]!,
    };
    expect(named, containsAll(['make:model', 'model:sync', 'lint', 'test']));
    expect(named.difference(runner.commands.keys.toSet()), isEmpty);
  });

  test('what it says of the registries is what a new project has, and what '
      'the lint reads', () {
    const registries = [
      'migrations',
      'models',
      'seeders',
      'jobs',
      'policies',
      'listeners',
      'commands',
    ];
    final files = newProjectFiles(
      package: 'blog',
      appName: 'Blog',
      source: const PubHostedSource(),
    );
    for (final name in registries) {
      expect(files, contains('bootstrap/$name.dart'));
    }
    final text = daravelConventions.replaceAll(RegExp(r'\s+'), ' ');
    expect(text, contains('`bootstrap/`: ${registries.join(', ')}.'));
    // "reports a migration, model, seeder, job or command ..., but not a
    // policy or listener".
    expect(
      {...registryConventions.values, ...optionalRegistryConventions.values},
      {
        for (final name in registries)
          if (name != 'policies' && name != 'listeners') 'bootstrap/$name.dart',
      },
    );
    expect(text, contains('`registry_entry_missing`'));
  });

  test('it is short, and has no marker of its source', () {
    expect(daravelConventions, startsWith('# Daravel conventions\n'));
    expect(daravelConventions, isNot(contains('<!--')));
    expect(daravelConventions, isNot(contains('\n\n\n')));
    // An agent reads all of it on each task: about 1,500 tokens.
    expect(daravelConventions.length, lessThan(6000));
  });
}
