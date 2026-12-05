import 'dart:io';

import 'package:daravel/daravel.dart' show Str;
import 'package:path/path.dart' as p;

import 'stubs.dart';

/// Locates a Daravel project (BLUEPRINT_V2 §8.3): a directory with a
/// `pubspec.yaml` and a `bootstrap/` folder.
final class ProjectPaths {
  /// The paths of the project at [root], whose package is [packageName].
  ProjectPaths(this.root, {required this.packageName});

  /// Finds the project root starting at [start] (defaults to the cwd),
  /// walking up until `pubspec.yaml` + `bootstrap/` are found.
  factory ProjectPaths.locate([String? start]) {
    var dir = Directory(start ?? Directory.current.path).absolute;
    while (true) {
      final pubspec = File(p.join(dir.path, 'pubspec.yaml'));
      if (pubspec.existsSync() &&
          Directory(p.join(dir.path, 'bootstrap')).existsSync()) {
        final name = RegExp(
          r'^name:\s*(\S+)',
          multiLine: true,
        ).firstMatch(pubspec.readAsStringSync())?.group(1);
        if (name == null) {
          throw StateError('pubspec.yaml in ${dir.path} has no name.');
        }
        return ProjectPaths(dir.path, packageName: name);
      }
      final parent = dir.parent;
      if (parent.path == dir.path) {
        throw StateError(
          'Not inside a Daravel project (no pubspec.yaml with a bootstrap/ directory found).',
        );
      }
      dir = parent;
    }
  }

  /// The project's root.
  final String root;

  /// The project's package name.
  final String packageName;

  String _app(List<String> parts) => p.joinAll([root, 'lib', 'app', ...parts]);

  /// `lib/app/models`.
  String get models => _app(['models']);

  /// `lib/app/http/controllers`.
  String get controllers => _app(['http', 'controllers']);

  /// `lib/app/http/requests`.
  String get requests => _app(['http', 'requests']);

  /// `lib/app/http/middleware`.
  String get middleware => _app(['http', 'middleware']);

  /// `lib/app/http/resources`.
  String get resources => _app(['http', 'resources']);

  /// `lib/app/jobs`.
  String get jobs => _app(['jobs']);

  /// `lib/app/events`.
  String get events => _app(['events']);

  /// `lib/app/listeners`.
  String get listeners => _app(['listeners']);

  /// `lib/app/policies`.
  String get policies => _app(['policies']);

  /// `lib/app/query_filters`.
  String get queryFilters => _app(['query_filters']);

  /// `lib/app/rules`.
  String get rules => _app(['rules']);

  /// `lib/app/mail`.
  String get mail => _app(['mail']);

  /// `lib/app/notifications`.
  String get notifications => _app(['notifications']);

  /// `lib/app/observers`.
  String get observers => _app(['observers']);

  /// `lib/app/providers`.
  String get providers => _app(['providers']);

  /// `lib/app/console/commands`.
  String get commands => _app(['console', 'commands']);

  /// `database/migrations`.
  String get migrations => p.join(root, 'database', 'migrations');

  /// `database/seeders`.
  String get seeders => p.join(root, 'database', 'seeders');

  /// `database/factories`.
  String get factories => p.join(root, 'database', 'factories');

  /// `test/feature`.
  String get featureTests => p.join(root, 'test', 'feature');

  /// `test/unit`.
  String get unitTests => p.join(root, 'test', 'unit');

  /// `stubs`, holding the project's own templates.
  String get stubs => p.join(root, 'stubs');

  /// `bootstrap/migrations.dart`.
  String get migrationsRegistry => p.join(root, 'bootstrap', 'migrations.dart');

  /// `bootstrap/seeders.dart`.
  String get seedersRegistry => p.join(root, 'bootstrap', 'seeders.dart');

  /// `bootstrap/jobs.dart`.
  String get jobsRegistry => p.join(root, 'bootstrap', 'jobs.dart');

  /// `bootstrap/models.dart`.
  String get modelsRegistry => p.join(root, 'bootstrap', 'models.dart');

  /// `bootstrap/policies.dart`.
  String get policiesRegistry => p.join(root, 'bootstrap', 'policies.dart');

  /// `bootstrap/query_filters.dart`.
  String get queryFiltersRegistry =>
      p.join(root, 'bootstrap', 'query_filters.dart');

  /// `bootstrap/listeners.dart`.
  String get listenersRegistry => p.join(root, 'bootstrap', 'listeners.dart');

  /// `bootstrap/commands.dart`.
  String get commandsRegistry => p.join(root, 'bootstrap', 'commands.dart');
}

/// Naming helpers shared by generators.
abstract final class Naming {
  /// `blog_post` or `blog post` as `BlogPost`.
  static String pascal(String input) => input
      .split(RegExp(r'[^A-Za-z0-9]+|(?<=[a-z0-9])(?=[A-Z])'))
      .where((s) => s.isNotEmpty)
      .map((s) => s[0].toUpperCase() + s.substring(1))
      .join();

  /// `BlogPost` as `blog_post`.
  static String snake(String input) => input
      .replaceAllMapped(RegExp(r'(?<=[a-z0-9])([A-Z])'), (m) => '_${m[1]}')
      .replaceAll(RegExp(r'[^A-Za-z0-9]+'), '_')
      .replaceAll(RegExp(r'_+'), '_')
      .replaceAll(RegExp(r'^_|_$'), '')
      .toLowerCase();

  /// `BlogPost` as `blog-post`.
  static String kebab(String input) => snake(input).replaceAll('_', '-');

  /// `BlogPost` as `blogPost`.
  static String camel(String input) {
    final pascalCase = pascal(input);
    return pascalCase.isEmpty
        ? ''
        : pascalCase[0].toLowerCase() + pascalCase.substring(1);
  }

  /// `User` → `users`, `Category` → `categories`, `Address` → `addresses`,
  /// `Stimulus` → `stimuli`: Laravel's English rules ([Str.plural]),
  /// irregular and Latin plurals included.
  static String plural(String word) => Str.plural(word);

  /// Table name for a model class (`BlogPost` → `blog_posts`).
  static String table(String model) => plural(snake(model));

  /// Appends [suffix] unless [name] already ends with it.
  static String withSuffix(String name, String suffix) {
    final pascalName = pascal(name);
    return pascalName.endsWith(suffix) ? pascalName : '$pascalName$suffix';
  }

  /// `yyyy_MM_dd_HHmmss` timestamp for migration files.
  static String timestamp([DateTime? now]) {
    final t = (now ?? DateTime.now()).toUtc();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${t.year}_${two(t.month)}_${two(t.day)}_${two(t.hour)}${two(t.minute)}${two(t.second)}';
  }
}

/// Result of a generation step.
final class GeneratedFile {
  /// A file at [path] that was written, overwritten or skipped.
  const GeneratedFile(
    this.path, {
    this.overwritten = false,
    this.skipped = false,
  });

  /// The file's path, relative to the project.
  final String path;

  /// Whether an existing file was replaced (`--force`).
  final bool overwritten;

  /// Whether the file existed and was left alone.
  final bool skipped;

  @override
  String toString() => skipped
      ? 'skipped $path'
      : '${overwritten ? 'updated' : 'created'} $path';
}

/// Inserts import and entry lines into registry files that carry
/// `// <dartisan:imports>` and `// <dartisan:entries>` regions (ADR-002).
/// Idempotent: existing lines are not duplicated; the imports of the region
/// are kept in the order of the `directives_ordering` lint. A directive
/// above the region is not part of that order and is not moved.
abstract final class RegistryPatcher {
  /// The line opening a registry's import region.
  static const String importsStart = '// <dartisan:imports>';

  /// The line closing a registry's import region.
  static const String importsEnd = '// </dartisan:imports>';

  /// The line opening a registry's entries region.
  static const String entriesStart = '// <dartisan:entries>';

  /// The line closing a registry's entries region.
  static const String entriesEnd = '// </dartisan:entries>';

  /// Returns the patched content, or `null` when nothing changed.
  static String? patch(
    String content, {
    required String importLine,
    required String entryLine,
  }) {
    var changed = false;
    var result = content;
    final importsRegion = _region(result, importsStart, importsEnd);
    final imports = importsRegion.lines
        .where((l) => l.trim().isNotEmpty)
        .toList();
    if (!imports.contains(importLine)) {
      result = _blankLineBeforeImports(
        _replaceRegion(
          result,
          importsStart,
          importsEnd,
          _ordered(imports, importLine),
          blankLineBeforeClose: true,
        ),
      );
      changed = true;
    }
    final entriesRegion = _region(result, entriesStart, entriesEnd);
    final entries = entriesRegion.lines
        .where((l) => l.trim().isNotEmpty)
        .toList();
    if (!entries.any((l) => l.trim() == entryLine.trim())) {
      entries.add(entryLine);
      result = _replaceRegion(result, entriesStart, entriesEnd, entries);
      changed = true;
    }
    return changed ? result : null;
  }

  /// The [lines] of an imports region and the import [added] to them, in
  /// the order the
  /// `directives_ordering` lint asks for: the imports of `dart:`, then of
  /// `package:`, then the relative ones, then the exports in the same
  /// three sections; by URI within a section, and a blank line between
  /// two sections (from language version 3.13 on `dart format` puts one
  /// where the kind of import changes).
  ///
  /// A line that is no directive (a comment, `// ignore:`) stays above the
  /// directive it stood above, and a directive wrapped over several lines
  /// stays whole ([_scan] says where it ends). A block comment is followed
  /// over its lines: an `import` line inside one is no directive, and a
  /// comment that begins behind the `;` of a directive stays with that
  /// directive to its end. Lines after the last directive stay last, after
  /// a blank line. A directive that is there twice, with the same lines
  /// above it, is kept once.
  static List<String> _ordered(List<String> lines, String added) {
    final directives =
        <({int section, String uri, int at, List<String> lines})>[];
    final seen = <String>{};
    var above = <String>[];
    // How many block comments are open where the line begins.
    var depth = 0;
    for (var i = 0; i < lines.length; i++) {
      final match = depth > 0 ? null : _directive.firstMatch(lines[i]);
      var scan = _scan(lines[i], depth);
      depth = scan.depth;
      if (match == null) {
        above.add(lines[i]);
        continue;
      }
      final own = [...above, lines[i]];
      above = [];
      // Up to the line that ends the directive, and to the end of a block
      // comment that is open there.
      var ended = scan.ends;
      while ((!ended || depth > 0) &&
          i + 1 < lines.length &&
          (depth > 0 || !_directive.hasMatch(lines[i + 1]))) {
        own.add(lines[++i]);
        scan = _scan(lines[i], depth);
        depth = scan.depth;
        ended = ended || scan.ends;
      }
      if (seen.add(own.join('\n'))) {
        directives.add((
          section: _section(match),
          uri: match.group(2)!,
          at: directives.length,
          lines: own,
        ));
      }
    }
    // The new line: a directive of its own, or a line after them all.
    if (_directive.firstMatch(added) case final match?) {
      directives.add((
        section: _section(match),
        uri: match.group(2)!,
        at: directives.length,
        lines: [added],
      ));
    } else {
      above.add(added);
    }
    directives.sort((a, b) {
      final bySection = a.section.compareTo(b.section);
      if (bySection != 0) {
        return bySection;
      }
      final byUri = _compareUris(a.uri, b.uri);
      return byUri != 0 ? byUri : a.at.compareTo(b.at);
    });
    final ordered = <String>[];
    int? previous;
    for (final directive in directives) {
      if (previous != null && directive.section != previous) {
        ordered.add('');
      }
      ordered.addAll(directive.lines);
      previous = directive.section;
    }
    // The formatter wants a blank line before a comment that follows the
    // last directive.
    return [
      ...ordered,
      if (ordered.isNotEmpty && above.isNotEmpty) '',
      ...above,
    ];
  }

  /// Where a directive stands: 0 to 2 for an import of `dart:`, of
  /// `package:` and any other (a relative one, or one of another scheme
  /// such as `file:`), 3 to 5 for the exports.
  static int _section(RegExpMatch directive) {
    final uri = directive.group(2)!;
    return (directive.group(1) == 'export' ? 3 : 0) +
        (uri.startsWith('dart:') ? 0 : (uri.startsWith('package:') ? 1 : 2));
  }

  /// The order of two URIs of one section, as the lint's
  /// `compareDirectives` gives it (`pkg/linter`,
  /// `lib/src/rules/directives_ordering.dart`): two URIs that both hold a
  /// `/` by what stands before the first `/` (for a package, its name),
  /// then by the rest, when both are of a package or one of them starts
  /// with `/`; any other pair as text.
  static int _compareUris(String a, String b) {
    if ((!a.startsWith('package:') || !b.startsWith('package:')) &&
        !a.startsWith('/') &&
        !b.startsWith('/')) {
      return a.compareTo(b);
    }
    final slashA = a.indexOf('/');
    final slashB = b.indexOf('/');
    if (slashA == -1 || slashB == -1) {
      return a.compareTo(b);
    }
    final byName = a.substring(0, slashA).compareTo(b.substring(0, slashB));
    return byName != 0
        ? byName
        : a.substring(slashA + 1).compareTo(b.substring(slashB + 1));
  }

  /// An `import` or `export` line: its keyword and its URI, in one quote
  /// or in three.
  static final RegExp _directive = RegExp(
    r'''^\s*(import|export)\s+r?(?:\'{3}|"{3}|['"])([^'"]*)''',
  );

  /// What [line] holds outside its strings and comments, read from
  /// [depth] open block comments: whether the last thing on it that is no
  /// white space is a `;` (a directive ends there; a string counts as a
  /// thing, so nothing ends before one), and how many block comments are
  /// open at its end. A `// …` comment runs to the end of the
  /// line, `/* … */` comments nest and may go on over lines; a string
  /// ends at its quote (three quotes when it began with three), which a
  /// backslash hides unless the string is a raw one. A string that does
  /// not end on the line takes the rest of it.
  static ({bool ends, int depth}) _scan(String line, int depth) {
    String? quote;
    var raw = false;
    var last = '';
    var i = 0;
    while (i < line.length) {
      if (depth > 0) {
        if (line.startsWith('*/', i)) {
          depth--;
          i += 2;
        } else if (line.startsWith('/*', i)) {
          depth++;
          i += 2;
        } else {
          i++;
        }
        continue;
      }
      final char = line[i];
      if (quote != null) {
        if (char == r'\' && !raw) {
          i += 2;
        } else if (line.startsWith(quote, i)) {
          i += quote.length;
          quote = null;
        } else {
          i++;
        }
        continue;
      }
      if (line.startsWith('//', i)) {
        break;
      }
      if (line.startsWith('/*', i)) {
        depth++;
        i += 2;
        continue;
      }
      if (char == "'" || char == '"') {
        quote = line.startsWith(char * 3, i) ? char * 3 : char;
        raw = i > 0 && line[i - 1] == 'r';
        last = char;
        i += quote.length;
        continue;
      }
      if (char.trim().isNotEmpty) {
        last = char;
      }
      i++;
    }
    return (ends: last == ';', depth: depth);
  }

  /// [content] with a blank line between the directive above the imports
  /// region (a line that ends in `;`) and the comment that opens it, when
  /// there is none: the formatter wants one when the region is empty or
  /// starts with another kind of import, and accepts one otherwise. A
  /// registry of an older `dartisan new` has none. A comment a person put
  /// between the two is left where it is.
  static String _blankLineBeforeImports(String content) {
    final start = content.indexOf(importsStart);
    final before = content.substring(0, start);
    return before.endsWith(';\n')
        ? '$before\n${content.substring(start)}'
        : content;
  }

  static ({int start, int end, List<String> lines}) _region(
    String content,
    String open,
    String close,
  ) {
    final start = content.indexOf(open);
    final end = content.indexOf(close);
    if (start == -1 || end == -1 || end < start) {
      throw StateError(
        'Registry file is missing the "$open" / "$close" markers; '
        'restore them or pass --no-registry.',
      );
    }
    final inner = content.substring(start + open.length, end);
    final lines = inner.split('\n').map((l) => l.trimRight()).toList();
    return (start: start, end: end, lines: lines);
  }

  static String _replaceRegion(
    String content,
    String open,
    String close,
    List<String> lines, {
    bool blankLineBeforeClose = false,
  }) {
    final region = _region(content, open, close);
    // Keep the closing marker's indentation.
    final lineStart = content.lastIndexOf('\n', region.end - 1) + 1;
    final indent = content.substring(lineStart, region.end);
    // `dart format` puts a blank line between the last import and a comment
    // after it, so the closing marker of the imports gets one: a registry
    // that was formatted stays formatted.
    final body = lines.isEmpty
        ? '\n'
        : '\n${lines.join('\n')}\n${blankLineBeforeClose ? '\n' : ''}';
    return content.substring(0, region.start + open.length) +
        body +
        (indent.trim().isEmpty ? indent : '') +
        content.substring(region.end);
  }

  /// A fresh list registry (`final List<Migration> migrations = [...]`).
  static String template({
    required String header,
    required String listType,
    required String listName,
    String import = "import 'package:daravel/daravel.dart';",
  }) =>
      '''
$header
$import

$importsStart
$importsEnd

/// Maintained by `dartisan make:*`; entries may also be added by hand.
final List<$listType> $listName = <$listType>[
  $entriesStart
  $entriesEnd
];
''';

  /// A fresh map registry (`final Map<Type, ...> queryFilters = {...}`).
  static String mapTemplate({
    required String header,
    required String mapType,
    required String mapName,
    String import = "import 'package:daravel/daravel.dart';",
  }) =>
      '''
$header
$import

$importsStart
$importsEnd

/// Maintained by `dartisan make:*`; entries may also be added by hand.
final $mapType $mapName = {
  $entriesStart
  $entriesEnd
};
''';

  /// A fresh function registry (`void registerPolicies(AuthorizationGate gate)`).
  static String functionTemplate({
    required String header,
    required String signature,
  }) =>
      '''
$header
import 'package:daravel/daravel.dart';

$importsStart
$importsEnd

/// Maintained by `dartisan make:*`; entries may also be added by hand.
$signature {
  $entriesStart
  $entriesEnd
}
''';
}

/// Writes generated files and keeps registries in sync.
final class Generator {
  /// A generator writing into [paths].
  Generator(
    this.paths, {
    this.force = false,
    this.dryRun = false,
    this.updateRegistries = true,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  /// Where files go.
  final ProjectPaths paths;

  /// Whether existing files are overwritten.
  final bool force;

  /// Whether files are only reported, not written.
  final bool dryRun;

  /// Whether the `bootstrap/` registries are patched.
  final bool updateRegistries;
  final DateTime Function() _clock;

  /// The files handled, in order.
  final List<GeneratedFile> log = <GeneratedFile>[];

  /// Manual follow-up steps printed after generation.
  final List<String> hints = <String>[];

  String get _package => paths.packageName;

  /// The template for [name]: the project's `stubs/<name>.stub` when it
  /// exists, otherwise the built-in one.
  String stub(String name) {
    final custom = File(p.join(paths.stubs, '$name.stub'));
    if (custom.existsSync()) {
      return custom.readAsStringSync();
    }
    final builtIn = builtInStubs[name];
    if (builtIn == null) {
      throw ArgumentError.value(name, 'name', 'Unknown stub.');
    }
    return builtIn;
  }

  GeneratedFile _render(
    String path,
    String stubName,
    Map<String, String> values,
  ) => _write(path, renderStub(stub(stubName), values));

  // ---------------------------------------------------------------------------
  // Generators
  // ---------------------------------------------------------------------------

  /// A model, its migration and its registry entry (`make:model`).
  GeneratedFile model(String name, {String? table, bool softDeletes = false}) {
    final className = Naming.pascal(name);
    final file = _render(
      p.join(paths.models, '${Naming.snake(className)}.dart'),
      'model',
      {
        'class': className,
        'table': table ?? Naming.table(className),
        'softDeletes': softDeletes ? '\n    softDeletes: true,' : '',
      },
    );
    // Only projects that keep a model registry (created by `dartisan new`
    // since 1.3): creating one here would leave older models unregistered.
    if (File(paths.modelsRegistry).existsSync()) {
      _register(
        file,
        paths.modelsRegistry,
        '',
        "import 'package:$_package/app/models/${Naming.snake(className)}.dart';",
        '  $className.definition,',
      );
    }
    return file;
  }

  /// A migration creating or changing a table (`make:migration`).
  GeneratedFile migration(String name, {String? create, String? table}) {
    final snake = Naming.snake(name);
    final stamp = Naming.timestamp(_clock());
    final className = Naming.pascal(snake);
    final stubName = create != null
        ? 'migration.create'
        : table != null
        ? 'migration.update'
        : 'migration';
    final file = _render(
      p.join(paths.migrations, 'm_${stamp}_$snake.dart'),
      stubName,
      {
        'class': className,
        'name': '${stamp}_$snake',
        'table': create ?? table ?? '',
      },
    );
    _register(
      file,
      paths.migrationsRegistry,
      RegistryPatcher.template(
        header: '// Migration registry (explicit, AOT-friendly). See BLUEPRINT_V2 ADR-002.',
        listType: 'Migration',
        listName: 'migrations',
      ),
      "import '../database/migrations/m_${stamp}_$snake.dart';",
      '  const $className(),',
    );
    return file;
  }

  /// A seeder (`make:seeder`).
  GeneratedFile seeder(String name) {
    final className = Naming.pascal(name);
    final file = _render(
      p.join(paths.seeders, '${Naming.snake(className)}.dart'),
      'seeder',
      {'class': className},
    );
    _register(
      file,
      paths.seedersRegistry,
      RegistryPatcher.template(
        header: '// Seeder registry (explicit, AOT-friendly). The first entry is the root seeder.',
        listType: 'Seeder',
        listName: 'seeders',
      ),
      "import '../database/seeders/${Naming.snake(className)}.dart';",
      '  const $className(),',
    );
    return file;
  }

  /// A model factory (`make:factory`).
  GeneratedFile factory(String name, {String? model}) {
    final modelName = Naming.pascal(
      model ?? name.replaceAll(RegExp(r'Factory$'), ''),
    );
    return _render(
      p.join(paths.factories, '${Naming.snake(modelName)}_factory.dart'),
      'factory',
      {
        'model': modelName,
        'modelFile': Naming.snake(modelName),
        'function': '${Naming.camel(modelName)}Factory',
        'package': _package,
      },
    );
  }

  /// A controller, plain or resource (`make:controller`).
  GeneratedFile controller(
    String name, {
    bool api = false,
    bool resource = false,
    String? model,
  }) {
    final className = Naming.withSuffix(name, 'Controller');
    final modelName = model == null ? null : Naming.pascal(model);
    final stubName = modelName != null
        ? 'controller.model.api'
        : (api || resource)
        ? 'controller.api'
        : 'controller';
    return _render(
      p.join(paths.controllers, '${Naming.snake(className)}.dart'),
      stubName,
      {
        'class': className,
        'model': modelName ?? '',
        'modelFile': modelName == null ? '' : Naming.snake(modelName),
        'param': modelName == null ? '' : Naming.snake(modelName),
        'resource': modelName == null ? '' : Naming.table(modelName),
        'package': _package,
      },
    );
  }

  /// A form request (`make:request`).
  GeneratedFile request(String name) {
    final className = Naming.withSuffix(name, 'Request');
    return _render(
      p.join(paths.requests, '${Naming.snake(className)}.dart'),
      'request',
      {'class': className},
    );
  }

  /// A middleware (`make:middleware`).
  GeneratedFile middleware(String name) {
    final className = Naming.withSuffix(name, 'Middleware');
    return _render(
      p.join(paths.middleware, '${Naming.snake(className)}.dart'),
      'middleware',
      {'class': className},
    );
  }

  /// A queued job and its registry entry (`make:job`).
  GeneratedFile job(String name) {
    final className = Naming.pascal(name);
    final file = _render(
      p.join(paths.jobs, '${Naming.snake(className)}.dart'),
      'job',
      {'class': className, 'jobName': Naming.kebab(className)},
    );
    _register(
      file,
      paths.jobsRegistry,
      RegistryPatcher.template(
        header: '// Job registry (explicit, AOT-friendly): name → factory from JSON.',
        listType: 'JobDefinition',
        listName: 'jobs',
      ),
      "import 'package:$_package/app/jobs/${Naming.snake(className)}.dart';",
      '  JobDefinition($className.name, $className.fromJson),',
    );
    return file;
  }

  /// A policy and its registry entry (`make:policy`).
  GeneratedFile policy(String name, {String? model}) {
    final className = Naming.withSuffix(name, 'Policy');
    final modelName = model == null ? null : Naming.pascal(model);
    final file = _render(
      p.join(paths.policies, '${Naming.snake(className)}.dart'),
      modelName == null ? 'policy' : 'policy.model',
      {
        'class': className,
        'model': modelName ?? '',
        'modelFile': modelName == null ? '' : Naming.snake(modelName),
        'package': _package,
      },
    );
    if (modelName != null) {
      _register(
        file,
        paths.policiesRegistry,
        RegistryPatcher.functionTemplate(
          header: '// Policy registry: model type → policy (Gate::policy).',
          signature: 'void registerPolicies(AuthorizationGate gate)',
        ),
        "import 'package:$_package/app/policies/${Naming.snake(className)}.dart';",
        '  gate.policy<$modelName>(const $className());',
        extraImport:
            "import 'package:$_package/app/models/${Naming.snake(modelName)}.dart';",
      );
    }
    return file;
  }

  /// A daravel_teorion query filter for [model] (from [name] without its
  /// `QueryFilter` suffix by default), registered in
  /// `bootstrap/query_filters.dart`.
  GeneratedFile queryFilter(String name, {String? model}) {
    final className = Naming.withSuffix(name, 'QueryFilter');
    final modelName = Naming.pascal(
      model ?? className.substring(0, className.length - 'QueryFilter'.length),
    );
    final file = _render(
      p.join(paths.queryFilters, '${Naming.snake(className)}.dart'),
      'query-filter',
      {
        'class': className,
        'model': modelName,
        'modelFile': Naming.snake(modelName),
        'package': _package,
      },
    );
    _register(
      file,
      paths.queryFiltersRegistry,
      RegistryPatcher.mapTemplate(
        header:
            '// Query filter registry (daravel_teorion): model type → its query\n'
            '// filter. Pass it to Application.configure(...).withQueryFilters().',
        mapType: 'Map<Type, QueryFilter<Model> Function()>',
        mapName: 'queryFilters',
        import:
            "import 'package:daravel/daravel.dart';\n"
            "import 'package:daravel_teorion/daravel_teorion.dart';",
      ),
      "import 'package:$_package/app/query_filters/${Naming.snake(className)}.dart';",
      '  $modelName: $className.new,',
      extraImport:
          "import 'package:$_package/app/models/${Naming.snake(modelName)}.dart';",
    );
    return file;
  }

  /// An event (`make:event`).
  GeneratedFile event(String name) {
    final className = Naming.pascal(name);
    return _render(
      p.join(paths.events, '${Naming.snake(className)}.dart'),
      'event',
      {'class': className},
    );
  }

  /// A listener and its registry entry (`make:listener`).
  GeneratedFile listener(String name, {String? event}) {
    final className = Naming.pascal(name);
    final eventName = event == null ? null : Naming.pascal(event);
    final file = _render(
      p.join(paths.listeners, '${Naming.snake(className)}.dart'),
      eventName == null ? 'listener' : 'listener.event',
      {
        'class': className,
        'event': eventName ?? '',
        'eventFile': eventName == null ? '' : Naming.snake(eventName),
        'package': _package,
      },
    );
    if (eventName != null) {
      _register(
        file,
        paths.listenersRegistry,
        RegistryPatcher.functionTemplate(
          header: r'// Listener registry: event → listeners (EventServiceProvider::$listen).',
          signature: 'void registerListeners(EventDispatcher events)',
        ),
        "import 'package:$_package/app/listeners/${Naming.snake(className)}.dart';",
        '  events.listen<$eventName>(const $className().handle);',
        extraImport:
            "import 'package:$_package/app/events/${Naming.snake(eventName)}.dart';",
      );
    }
    return file;
  }

  /// An API resource (`make:resource`).
  GeneratedFile resource(String name, {String? model}) {
    final className = Naming.withSuffix(name, 'Resource');
    final modelName = Naming.pascal(
      model ?? className.substring(0, className.length - 'Resource'.length),
    );
    final hasModel =
        model != null ||
        File(p.join(paths.models, '${Naming.snake(modelName)}.dart'))
            .existsSync();
    return _render(
      p.join(paths.resources, '${Naming.snake(className)}.dart'),
      hasModel ? 'resource.model' : 'resource',
      {
        'class': className,
        'model': modelName,
        'modelFile': Naming.snake(modelName),
        'package': _package,
      },
    );
  }

  /// A validation rule (`make:rule`).
  GeneratedFile rule(String name) {
    final className = Naming.pascal(name);
    return _render(
      p.join(paths.rules, '${Naming.snake(className)}.dart'),
      'rule',
      {'class': className, 'ruleName': Naming.snake(className)},
    );
  }

  /// `make:mail OrderShipped`: a [Mailable] in `lib/app/mail/`.
  GeneratedFile mail(String name) {
    final className = Naming.pascal(name);
    return _render(
      p.join(paths.mail, '${Naming.snake(className)}.dart'),
      'mail',
      {'class': className, 'subject': _headline(className)},
    );
  }

  /// `make:notification InvoicePaid`: a notification in
  /// `lib/app/notifications/`.
  GeneratedFile notification(String name) {
    final className = Naming.pascal(name);
    return _render(
      p.join(paths.notifications, '${Naming.snake(className)}.dart'),
      'notification',
      {'class': className},
    );
  }

  /// `OrderShipped` → `Order Shipped` (Laravel's `Str::headline`).
  static String _headline(String className) =>
      Naming.snake(className)
          .split('_')
          .where((w) => w.isNotEmpty)
          .map((w) => w[0].toUpperCase() + w.substring(1))
          .join(' ');

  /// A model observer (`make:observer`).
  GeneratedFile observer(String name, {required String model}) {
    final className = Naming.withSuffix(name, 'Observer');
    final modelName = Naming.pascal(model);
    hints.add(
      'Attach the observer: observers: [const $className()] in '
      '$modelName.definition.',
    );
    return _render(
      p.join(paths.observers, '${Naming.snake(className)}.dart'),
      'observer',
      {
        'class': className,
        'model': modelName,
        'modelFile': Naming.snake(modelName),
        'package': _package,
      },
    );
  }

  /// A service provider (`make:provider`).
  GeneratedFile provider(String name) {
    final className = Naming.withSuffix(name, 'ServiceProvider');
    hints.add(
      'Register it: .withProviders([const $className()]) in bootstrap/app.dart.',
    );
    return _render(
      p.join(paths.providers, '${Naming.snake(className)}.dart'),
      'provider',
      {'class': className},
    );
  }

  /// A console command and its registry entry (`make:command`).
  GeneratedFile command(String name, {String? signature}) {
    final className = Naming.withSuffix(name, 'Command');
    final base = className.substring(0, className.length - 'Command'.length);
    final file = _render(
      p.join(paths.commands, '${Naming.snake(className)}.dart'),
      'command',
      {
        'class': className,
        'signature': signature ?? 'app:${Naming.kebab(base)}',
      },
    );
    _register(
      file,
      paths.commandsRegistry,
      RegistryPatcher.template(
        header: '// Console command registry (custom dartisan commands).',
        listType: 'CommandFactory',
        listName: 'commands',
        import: "import 'package:dartisan_cli/dartisan_cli.dart';",
      ),
      "import 'package:$_package/app/console/commands/${Naming.snake(className)}.dart';",
      '  $className.new,',
    );
    return file;
  }

  /// A feature test, or a unit test when [unit] (`make:test`).
  GeneratedFile test(String name, {bool unit = false}) {
    final snake = Naming.snake(name.replaceAll(RegExp(r'_?[Tt]est$'), ''));
    return _render(
      p.join(unit ? paths.unitTests : paths.featureTests, '${snake}_test.dart'),
      unit ? 'test.unit' : 'test',
      {'description': snake.replaceAll('_', ' ')},
    );
  }

  /// Copies every built-in stub to `stubs/<name>.stub`.
  List<GeneratedFile> publishStubs() => [
    for (final entry in builtInStubs.entries)
      _write(p.join(paths.stubs, '${entry.key}.stub'), entry.value),
  ];

  // ---------------------------------------------------------------------------
  // Internals
  // ---------------------------------------------------------------------------

  GeneratedFile _write(String path, String content) {
    final file = File(path);
    final exists = file.existsSync();
    if (exists && !force) {
      final result = GeneratedFile(path, skipped: true);
      log.add(result);
      return result;
    }
    if (!dryRun) {
      file.parent.createSync(recursive: true);
      file.writeAsStringSync(content);
    }
    final result = GeneratedFile(path, overwritten: exists);
    log.add(result);
    return result;
  }

  void _register(
    GeneratedFile file,
    String registry,
    String template,
    String importLine,
    String entryLine, {
    String? extraImport,
  }) {
    if (!updateRegistries || file.skipped) {
      return;
    }
    final target = File(registry);
    final existed = target.existsSync();
    var content = existed ? target.readAsStringSync() : template;
    var changed = false;
    for (final line in [?extraImport, importLine]) {
      final patched = RegistryPatcher.patch(
        content,
        importLine: line,
        entryLine: entryLine,
      );
      if (patched != null) {
        content = patched;
        changed = true;
      }
    }
    if (!changed) {
      return;
    }
    if (!dryRun) {
      target.parent.createSync(recursive: true);
      target.writeAsStringSync(content);
    }
    log.add(GeneratedFile(registry, overwritten: existed));
  }
}
