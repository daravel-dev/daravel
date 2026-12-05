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
          // The package's import first, as `directives_ordering` asks.
          "import 'package:daravel_session/daravel_session.dart';\n"
          '\n'
          "import '../database/migrations/m_0001_create_users_table.dart';\n"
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
        'imports are kept, each in its section', () {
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
          // The comments above their import, the export after the imports.
          '// Models of the shop.\n'
          '// ignore: unused_import\n'
          "import 'package:app/app/models/user.dart';\n"
          '\n'
          "import r'../models/local.dart';\n"
          '\n'
          "export 'dart:io';\n",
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

  group('RegistryPatcher.patch orders the imports as the '
      'directives_ordering lint asks (#575)', () {
    final versions = [
      DartFormatter.latestLanguageVersion,
      Version(3, 13, 0),
      Version(3, 7, 0),
    ];

    /// The lines between the markers of the imports region.
    List<String> region(String registry) {
      final lines = registry.split('\n');
      return lines.sublist(
        lines.indexOf('// <dartisan:imports>') + 1,
        lines.indexOf('// </dartisan:imports>'),
      );
    }

    String registryWith(String imports) =>
        '''
// Command registry.
import 'package:daravel/daravel.dart';

// <dartisan:imports>
$imports
// </dartisan:imports>

final List<Object> commands = <Object>[
  // <dartisan:entries>
  // </dartisan:entries>
];
''';

    String patched(String registry, String importLine) {
      final result = RegistryPatcher.patch(
        registry,
        importLine: importLine,
        entryLine: '  Added.new,',
      )!;
      for (final version in versions) {
        expect(
          DartFormatter(languageVersion: version).format(result),
          result,
          reason: 'formatted, language version $version',
        );
      }
      return result;
    }

    test('a relative import stays below the package imports, with its '
        'blank line', () {
      // The registry of the report, as its application keeps it.
      final registry = registryWith('''
import 'package:daravel_redis/commands.dart';
import 'package:app/app/console/bots_command.dart';

import 'job_sources.dart';
''');
      expect(
        region(
          patched(
            registry,
            "import 'package:app/app/console/commands/bench_report_command.dart';",
          ),
        ),
        [
          "import 'package:app/app/console/bots_command.dart';",
          "import 'package:app/app/console/commands/bench_report_command.dart';",
          "import 'package:daravel_redis/commands.dart';",
          '',
          "import 'job_sources.dart';",
          '',
        ],
      );
    });

    test('dart:, then package:, then relative, then the exports; by URI in '
        'each section', () {
      final registry = registryWith('''
import 'zeta.dart';
export 'src/b.dart';
import '../shared/alpha.dart';
import 'package:zebra/zebra.dart';
import 'dart:io';
export 'package:app/a.dart';
import 'job_sources.dart';
export 'dart:math';
import 'dart:async';
''');
      expect(region(patched(registry, "import 'package:app/app.dart';")), [
        "import 'dart:async';",
        "import 'dart:io';",
        '',
        "import 'package:app/app.dart';",
        "import 'package:zebra/zebra.dart';",
        '',
        "import '../shared/alpha.dart';",
        "import 'job_sources.dart';",
        "import 'zeta.dart';",
        '',
        "export 'dart:math';",
        '',
        "export 'package:app/a.dart';",
        '',
        "export 'src/b.dart';",
        '',
      ]);
    });

    test('a comment and an ignore line stay above their import, and a '
        'line that is there twice stays twice', () {
      final registry = registryWith('''
// ignore: unused_import
import 'package:zebra/zebra.dart';
// The jobs of this application.
// ignore: unused_import
import 'job_sources.dart';
''');
      expect(region(patched(registry, "import 'package:app/app.dart';")), [
        "import 'package:app/app.dart';",
        '// ignore: unused_import',
        "import 'package:zebra/zebra.dart';",
        '',
        '// The jobs of this application.',
        '// ignore: unused_import',
        "import 'job_sources.dart';",
        '',
      ]);
    });

    test('a directive wrapped over lines stays whole', () {
      final registry = registryWith('''
import 'job_sources.dart';
import 'package:zebra/zebra.dart'
    show Zebra, Stripe, Savannah, Herd, Foal, Mane, Hoof, Tail;
''');
      expect(region(patched(registry, "import 'package:app/app.dart';")), [
        "import 'package:app/app.dart';",
        "import 'package:zebra/zebra.dart'",
        '    show Zebra, Stripe, Savannah, Herd, Foal, Mane, Hoof, Tail;',
        '',
        "import 'job_sources.dart';",
        '',
      ]);
    });

    test('a directive with a comment after its `;` ends there: the lines '
        'below it belong to the next import', () {
      final registry = registryWith('''
import 'zeta.dart'; // the last one
// ignore: unused_import
import 'job_sources.dart'; /* the sources */
// The zebras.
import 'package:zebra/zebra.dart';
''');
      expect(region(patched(registry, "import 'package:app/app.dart';")), [
        "import 'package:app/app.dart';",
        '// The zebras.',
        "import 'package:zebra/zebra.dart';",
        '',
        '// ignore: unused_import',
        "import 'job_sources.dart'; /* the sources */",
        "import 'zeta.dart'; // the last one",
        '',
      ]);
    });

    test('a `;` at the end of a comment ends no directive', () {
      // Laid out as the formatter lays out a comment between the lines.
      final registry = registryWith('''
import 'package:zebra/zebra.dart' // not all of it;
        // the herd stays out;
        show
        Zebra;
import 'job_sources.dart';
''');
      expect(region(patched(registry, "import 'package:app/app.dart';")), [
        "import 'package:app/app.dart';",
        "import 'package:zebra/zebra.dart' // not all of it;",
        '        // the herd stays out;',
        '        show',
        '        Zebra;',
        '',
        "import 'job_sources.dart';",
        '',
      ]);
    });

    test('a block comment that begins behind the `;` stays with its '
        'import to its end', () {
      // On the last import: the new one does not land inside the comment.
      final last = registryWith('''
import 'package:alpha/alpha.dart'; /* the alpha,
   for the jobs */
''');
      expect(region(patched(last, "import 'package:mmm/mmm.dart';")), [
        "import 'package:alpha/alpha.dart'; /* the alpha,",
        '   for the jobs */',
        "import 'package:mmm/mmm.dart';",
        '',
      ]);
      // Above another import: the end of the comment does not move there.
      final above = registryWith('''
import 'package:zebra/zebra.dart'; /* the zebra,
   for the stripes; */
// The alpha.
import 'package:alpha/alpha.dart';
''');
      expect(region(patched(above, "import 'package:mmm/mmm.dart';")), [
        '// The alpha.',
        "import 'package:alpha/alpha.dart';",
        "import 'package:mmm/mmm.dart';",
        "import 'package:zebra/zebra.dart'; /* the zebra,",
        '   for the stripes; */',
        '',
      ]);
      // A line of the comment that reads as an import stays in it.
      final once = registryWith('''
import 'package:zebra/zebra.dart'; /* once:
import 'package:old/old.dart';
*/
''');
      expect(region(patched(once, "import 'package:mmm/mmm.dart';")), [
        "import 'package:mmm/mmm.dart';",
        "import 'package:zebra/zebra.dart'; /* once:",
        "import 'package:old/old.dart';",
        '*/',
        '',
      ]);
    });

    test('an import inside a block comment is no directive', () {
      final registry = registryWith('''
/*
import 'package:alpha/one.dart';
import 'package:beta/two.dart';
*/
import 'package:zebra/zebra.dart';
''');
      // Read as directives, both would sort above the import that is added.
      expect(region(patched(registry, "import 'package:mmm/mmm.dart';")), [
        "import 'package:mmm/mmm.dart';",
        '/*',
        "import 'package:alpha/one.dart';",
        "import 'package:beta/two.dart';",
        '*/',
        "import 'package:zebra/zebra.dart';",
        '',
      ]);
    });

    group('what stands in a string is no comment and no end, and a '
        'comment may hold a comment:', () {
      // Each import ends on its line, so the comment below it belongs to
      // the import of alpha, which is sorted below the packages.
      const firsts = {
        'an escaped quote': r"import 'package:zebra/it\'s.dart';",
        'a raw string that ends in a backslash': r"import r'package:zebra\';",
        'a comment opener': "import 'package:zebra/*.dart';",
        'two slashes': "import 'package:zebra//zebra.dart';",
        'a nested comment after it':
            "import 'package:zebra/zebra.dart'; /* a /* nested */ one */",
      };
      for (final MapEntry(key: what, value: first) in firsts.entries) {
        test(what, () {
          final registry = registryWith('''
$first
// The alpha.
import 'alpha.dart';
''');
          expect(region(patched(registry, "import 'package:app/app.dart';")), [
            "import 'package:app/app.dart';",
            first,
            '',
            '// The alpha.',
            "import 'alpha.dart';",
            '',
          ]);
        });
      }

      test('a `;` in a URI', () {
        // Before two slashes, where a comment would begin, and as the last
        // character of the string.
        final registry = registryWith('''
import 'package:zebra/a;//b.dart;'
    show Zebra, Stripe, Savannah, Herd, Foal, Mane, Hoof, Tail, Ear;
import 'job_sources.dart';
''');
        expect(region(patched(registry, "import 'package:app/app.dart';")), [
          "import 'package:app/app.dart';",
          "import 'package:zebra/a;//b.dart;'",
          '    show Zebra, Stripe, Savannah, Herd, Foal, Mane, Hoof, Tail, Ear;',
          '',
          "import 'job_sources.dart';",
          '',
        ]);
      });

      test('three quotes', () {
        final registry = registryWith(
          "import '''local/it's.dart''';\n"
          '// The zebra.\n'
          "import 'package:zebra/zebra.dart';\n",
        );
        expect(region(patched(registry, "import 'package:app/app.dart';")), [
          "import 'package:app/app.dart';",
          '// The zebra.',
          "import 'package:zebra/zebra.dart';",
          '',
          "import '''local/it's.dart''';",
          '',
        ]);
        // Its URI is read as that of any other: `dart:` comes first.
        final dartIo = registryWith(
          "import 'package:alpha/alpha.dart';\n"
          "import '''dart:io''';\n"
          'import """dart:async""";\n',
        );
        expect(region(patched(dartIo, "import 'package:mmm/mmm.dart';")), [
          'import """dart:async""";',
          "import '''dart:io''';",
          '',
          "import 'package:alpha/alpha.dart';",
          "import 'package:mmm/mmm.dart';",
          '',
        ]);
      });
    });

    test('a directive without its `;` does not take the next one with '
        'it', () {
      // Not Dart yet (someone is still typing): nothing is formatted here.
      final registry = registryWith('''
import 'zeta.dart'
import 'job_sources.dart';
''');
      expect(
        region(
          RegistryPatcher.patch(
            registry,
            importLine: "import 'package:app/app.dart';",
            entryLine: '  Added.new,',
          )!,
        ),
        [
          "import 'package:app/app.dart';",
          '',
          "import 'job_sources.dart';",
          "import 'zeta.dart'",
          '',
        ],
      );
    });

    test('two packages by their names, then by their paths, as the lint '
        'compares them', () {
      // As text `package:a.b/` sorts before `package:a/`; the lint compares
      // the names first, and `package:a` is the shorter one.
      final registry = registryWith("import 'package:a.b/c.dart';\n");
      expect(region(patched(registry, "import 'package:a/z.dart';")), [
        "import 'package:a/z.dart';",
        "import 'package:a.b/c.dart';",
        '',
      ]);
    });

    test('imports of one URI stay in the order they stood in', () {
      // More than a sort keeps in order by itself, and not in the order of
      // their text.
      final lines = [
        for (var i = 40; i > 0; i--)
          "import 'package:zebra/zebra.dart' show Zebra$i;",
      ];
      final registry = registryWith(lines.join('\n'));
      expect(region(patched(registry, "import 'package:app/app.dart';")), [
        "import 'package:app/app.dart';",
        ...lines,
        '',
      ]);
    });

    test('a comment after the last import stays last', () {
      final registry = registryWith('''
import 'package:zebra/zebra.dart';
// More imports go above this line.
''');
      expect(region(patched(registry, "import 'zeta.dart';")), [
        "import 'package:zebra/zebra.dart';",
        '',
        "import 'zeta.dart';",
        '',
        '// More imports go above this line.',
        '',
      ]);
    });

    test('an import that is there is not added again, and one that is '
        'there twice is kept once', () {
      final registry = registryWith('''
import 'package:zebra/zebra.dart';
import 'package:zebra/zebra.dart';
''');
      final once = patched(registry, "import 'zeta.dart';");
      expect(region(once), [
        "import 'package:zebra/zebra.dart';",
        '',
        "import 'zeta.dart';",
        '',
      ]);
      expect(
        RegistryPatcher.patch(
          once,
          importLine: "import 'zeta.dart';",
          entryLine: '  Added.new,',
        ),
        isNull,
      );
    });

    test('an import that is there twice under different comments stays '
        'twice', () {
      final registry = registryWith('''
// For the worker.
import 'package:zebra/zebra.dart';
// For the scheduler.
import 'package:zebra/zebra.dart';
''');
      expect(region(patched(registry, "import 'zeta.dart';")), [
        '// For the worker.',
        "import 'package:zebra/zebra.dart';",
        '// For the scheduler.',
        "import 'package:zebra/zebra.dart';",
        '',
        "import 'zeta.dart';",
        '',
      ]);
    });

    test('a registry the plain sort of 1.27 wrote is put in order by its '
        'next addition', () {
      // Relative above package, no blank lines: as `make:*` left it.
      const older = '''
// Command registry.
import 'package:daravel/daravel.dart';
// <dartisan:imports>
import 'job_sources.dart';
import 'package:app/app/console/bots_command.dart';
import 'package:daravel_redis/commands.dart';
// </dartisan:imports>

final List<Object> commands = <Object>[
  // <dartisan:entries>
  // </dartisan:entries>
];
''';
      expect(
        region(patched(older, "import 'package:app/app/console/a.dart';")),
        [
          "import 'package:app/app/console/a.dart';",
          "import 'package:app/app/console/bots_command.dart';",
          "import 'package:daravel_redis/commands.dart';",
          '',
          "import 'job_sources.dart';",
          '',
        ],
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
