import 'package:dart_style/dart_style.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:test/test.dart';

/// A registry stays as `dart format` lays it out after `dartisan make:*` has
/// added to it, and the registries of a new project start that way (#569):
/// the formatter wants a blank line between the last import and the comment
/// that closes the imports.
void main() {
  String format(String source) =>
      DartFormatter(languageVersion: DartFormatter.latestLanguageVersion)
          .format(source);

  /// [registry] after `make:*` has added the model [name] to it; in a
  /// function registry ([statement]) the entry is a statement.
  String add(String registry, String name, {bool statement = false}) {
    final type = '${name[0].toUpperCase()}${name.substring(1)}';
    return RegistryPatcher.patch(
      registry,
      importLine: "import 'package:app/app/models/$name.dart';",
      entryLine: statement
          ? '  register($type.definition);'
          : '  $type.definition,',
    )!;
  }

  group('RegistryPatcher.patch leaves a registry formatted', () {
    final templates = {
      'a list': RegistryPatcher.template(
        header: '// Model registry.',
        listType: 'Object',
        listName: 'models',
      ),
      'a map': RegistryPatcher.mapTemplate(
        header: '// Filter registry.',
        mapType: 'Map<Type, Object>',
        mapName: 'filters',
      ),
      'a function': RegistryPatcher.functionTemplate(
        header: '// Policy registry.',
        signature: 'void registerPolicies(Object gate)',
      ),
    };

    for (final MapEntry(key: kind, value: template) in templates.entries) {
      test('$kind, from the empty template on', () {
        expect(format(template), template, reason: 'the template itself');
        var registry = template;
        // Not in alphabetical order: the imports are sorted on the way.
        for (final name in const ['widget', 'account', 'user']) {
          registry = add(registry, name, statement: kind == 'a function');
          expect(format(registry), registry, reason: 'after $name');
        }
      });
    }

    test('one that was formatted by hand before', () {
      const registry = '''
// Model registry.
import 'package:daravel/daravel.dart';
// <dartisan:imports>
import 'package:app/app/models/user.dart';

// </dartisan:imports>

/// Maintained by `dartisan make:*`; entries may also be added by hand.
final List<Object> models = <Object>[
  // <dartisan:entries>
  User,
  // </dartisan:entries>
];
''';
      expect(format(registry), registry);
      final patched = add(registry, 'widget');
      expect(format(patched), patched);
      expect(
        patched,
        contains(
          "import 'package:app/app/models/user.dart';\n"
          "import 'package:app/app/models/widget.dart';\n"
          '\n'
          '// </dartisan:imports>',
        ),
      );
      // One blank line, however often the registry is patched.
      final again = add(patched, 'zebra');
      expect(format(again), again);
      expect(again, isNot(contains('\n\n\n// </dartisan:imports>')));
    });

    test('the entries keep no blank line before their closing comment', () {
      final registry = add(
        RegistryPatcher.template(
          header: '// Model registry.',
          listType: 'Object',
          listName: 'models',
        ),
        'user',
      );
      expect(
        registry,
        contains('  User.definition,\n  // </dartisan:entries>'),
      );
    });
  });

  group('dartisan new', () {
    for (final api in const [true, false]) {
      test('writes registries that are formatted '
          '(${api ? 'api' : 'minimal'} template)', () {
        final files = newProjectFiles(
          package: 'blog',
          appName: 'Blog',
          source: const PathSource('/repo'),
          template: api ? 'api' : 'minimal',
        );
        final registries = files.keys
            .where((path) => path.startsWith('bootstrap/'))
            .toList();
        expect(registries, isNotEmpty);
        for (final path in registries) {
          expect(format(files[path]!), files[path], reason: path);
        }
      });
    }
  });
}
