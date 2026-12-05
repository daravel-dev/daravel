import 'dart:convert';
import 'dart:io';

import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:test/test.dart';

/// A registry stays as `dart format` lays it out after `dartisan make:*` has
/// added to it, and the registries of a new project start that way (#569):
/// the formatter wants a blank line between the last import and the comment
/// that closes the imports.
void main() {
  late Directory scratch;
  setUpAll(() {
    scratch = Directory.systemTemp.createTempSync('registry_format');
  });
  tearDownAll(() => scratch.deleteSync(recursive: true));

  /// The language version of the SDK the tests run with (`3.13`).
  final sdkVersion = Platform.version.split('.').take(2).join('.');

  /// [source] as `dart format` of the SDK the tests run with lays it out,
  /// at [languageVersion] (that of the SDK when none is given): the file is
  /// formatted in a package that declares the version. (`dartisan_cli` has
  /// no dependency on `dart_style` on this branch.)
  String format(String source, {String? languageVersion}) {
    final version = languageVersion ?? sdkVersion;
    final package = '${scratch.path}/v$version';
    final config = File('$package/.dart_tool/package_config.json');
    if (!config.existsSync()) {
      config
        ..createSync(recursive: true)
        ..writeAsStringSync(
          jsonEncode({
            'configVersion': 2,
            'packages': [
              {
                'name': 'registry',
                'rootUri': '../',
                'packageUri': 'lib/',
                'languageVersion': version,
              },
            ],
          }),
        );
    }
    final file = File('$package/lib/registry.dart')
      ..createSync(recursive: true)
      ..writeAsStringSync(source);
    final result = Process.runSync(Platform.resolvedExecutable, [
      'format',
      file.path,
    ]);
    expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
    return file.readAsStringSync();
  }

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

    // The language versions a project may declare: `dart format` asks for
    // the blank line between kinds of import from 3.13 on, and keeps one
    // before that.
    final versions = {sdkVersion, '3.13', '3.12', '3.7'};
    void expectFormatted(String registry, String reason) {
      for (final version in versions) {
        expect(
          format(registry, languageVersion: version),
          registry,
          reason: '$reason, language version $version',
        );
      }
    }

    String patch(String registry, String importLine, String entry) =>
        RegistryPatcher.patch(
          registry,
          importLine: importLine,
          entryLine: '  $entry,',
        )!;

    test('imports of several kinds keep a blank line between the kinds', () {
      // A migrations registry: relative imports of the application, then
      // the migrations of a package, as `dartisan pub:add` registers them.
      var registry = patch(
        RegistryPatcher.template(
          header: '// Migration registry.',
          listType: 'Object',
          listName: 'migrations',
        ),
        "import '../database/migrations/m_0001_create_users_table.dart';",
        'const CreateUsersTable()',
      );
      expectFormatted(registry, 'one relative import');
      registry = patch(
        registry,
        "import 'package:daravel_session/daravel_session.dart';",
        'const CreateSessionsTable()',
      );
      expectFormatted(registry, 'a package import beside it');
      expect(
        registry,
        contains(
          "import '../database/migrations/m_0001_create_users_table.dart';\n"
          '\n'
          "import 'package:daravel_session/daravel_session.dart';\n"
          '\n'
          '// </dartisan:imports>',
        ),
      );
      registry = patch(
        registry,
        "import '../database/migrations/m_0002_create_posts_table.dart';",
        'const CreatePostsTable()',
      );
      expectFormatted(registry, 'another relative import');
      registry = patch(registry, "import 'dart:io';", 'stdout');
      expectFormatted(registry, 'a dart: import');
      registry = patch(
        registry,
        "import 'package:daravel_permission/daravel_permission.dart';",
        'const CreatePermissionTables()',
      );
      expectFormatted(registry, 'a second package import');
      // One blank line between kinds, however often it is patched.
      expect(registry, isNot(contains('\n\n\n')));
    });

    test('a comment, an ignore line, an export and a raw string in the '
        'imports are kept and counted with their kind', () {
      const registry = '''
// Model registry.
import 'package:daravel/daravel.dart';

// <dartisan:imports>
// Models of the shop.
// ignore: unused_import
import 'package:app/app/models/user.dart';

// </dartisan:imports>

final List<Object> models = <Object>[
  // <dartisan:entries>
  User,
  // </dartisan:entries>
];
''';
      expectFormatted(registry, 'the start');
      var patched = patch(registry, "export 'dart:io';", 'stdout');
      expect(patched, contains('// Models of the shop.\n'));
      expect(patched, contains('// ignore: unused_import\n'));
      expectFormatted(patched, 'an export of another kind');
      patched = patch(patched, "import r'../models/local.dart';", 'Local');
      expectFormatted(patched, 'a raw string of a third kind');
      expect(
        patched,
        contains(
          // In the order the lines sort in, a blank line at each change.
          "export 'dart:io';\n"
          '\n'
          "import 'package:app/app/models/user.dart';\n"
          '\n'
          "import r'../models/local.dart';\n",
        ),
      );
    });

    test('a registry of an older dartisan new is formatted after its first '
        'addition', () {
      // As 1.27 wrote it: no blank line around the markers.
      const older = '''
// Migration registry (explicit, AOT-friendly).
import 'package:daravel/daravel.dart';
// <dartisan:imports>
import '../database/migrations/m_0001_create_users_table.dart';
// </dartisan:imports>

/// Maintained by `dartisan make:*`; entries may also be added by hand.
final List<Object> migrations = <Object>[
  // <dartisan:entries>
  const CreateUsersTable(),
  // </dartisan:entries>
];
''';
      final patched = patch(
        older,
        "import '../database/migrations/m_0002_create_posts_table.dart';",
        'const CreatePostsTable()',
      );
      expectFormatted(patched, 'an older migrations registry');
      const olderEmpty = '''
// Model registry.
import 'package:daravel/daravel.dart';
// <dartisan:imports>
// </dartisan:imports>

final List<Object> models = <Object>[
  // <dartisan:entries>
  // </dartisan:entries>
];
''';
      expectFormatted(
        patch(olderEmpty, "import 'package:app/app/models/user.dart';", 'User'),
        'an older empty registry',
      );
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
