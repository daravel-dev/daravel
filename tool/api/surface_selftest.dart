// Checks tool/api/model.dart on a small package written to a temporary
// directory: the lines it gives for class modifiers, sealed subtypes,
// enums, typedefs, extensions, extension types, constructors, parameters
// and their defaults, supertypes it does not export (their members listed
// once, a field split when its getter or setter is overridden), and what
// it leaves out (`@internal`, `@visibleForTesting`, private names); the
// order of lines and of a diff; what tool/api/surface.dart reports for a
// stale file, a file in another order and a package it cannot read; and
// the problems surfaceProblems finds in a list of lines.
//
//   dart run tool/api/surface_selftest.dart
//
// The workspace root has no `package:test`, so this is a plain program
// that exits 1 on a failure.
import 'dart:convert';
import 'dart:io';

import 'package:analyzer/dart/analysis/analysis_context_collection.dart';

import 'model.dart';
import 'surface.dart' as surface;

const _library = r"""
import 'package:meta/meta.dart';

import 'unexported.dart';

sealed class Shape {}

final class Circle extends Shape {
  Circle(this.radius);

  final double radius;
}

abstract base class Base implements Comparable<Base> {
  const Base();
}

abstract interface class Port {
  Future<void> close();
}

mixin class Both {}

base mixin Logs on Base {
  void log(String message) {}
}

enum Color { red, green }

typedef Handler = void Function(String event);

extension StringX on String {
  int get doubled => length * 2;
}

void configure(int retries, {String name = 'x', required bool verbose, int? limit}) {}

const int kLimit = 3;

int get level => 0;

set level(int value) {}

void wrap({
  String separator = '''
''',
  List<int> sizes = const [
    1,
    2,
  ],
}) {}

mixin _Helpers {
  int get count => 0;

  late final String tag;
}

class Pool with _Helpers {}

class Result {
  Result.ok(this.code);

  final int code;

  bool get ok => code == 0;
}

class Rule {
  bool passes(Object? value) => true;
}

abstract class _PatternRule extends Rule {
  String get pattern;

  int get flags => 0;
}

final class AlphaRule extends _PatternRule {
  @override
  String get pattern => '[a-z]';
}

abstract interface class _Marker implements Rule {}

class Tagged implements _Marker {
  @override
  bool passes(Object? value) => false;
}

abstract interface class _Pair implements Rule, Both {}

class Multi implements _Pair {
  @override
  bool passes(Object? value) => true;
}

abstract class _Box<T> {
  T? value;
}

class IntBox extends _Box<int> {}

abstract class _Slot<T> {
  T? value;
}

class IntSlot extends _Slot<int> {
  @override
  int? get value => 0;
}

class NameSlot extends _Slot<String> {
  @override
  set value(String? text) {}
}

abstract class _Limits {
  int get maxSize => 0;
}

class Store extends _Limits {}

class DiskStore extends Store {}

mixin Audits on Shared, Rule {}

void many(int a, int b, int c, int d, int e, int f, int g, int h, int i, int j, int k) {}

class Table with Columns implements Selects {
  @override
  List<String> select(String sql) => [];

  @override
  int compareTo(Object other) => 0;
}

extension type const Id(int value) {}

extension type Token._(String _raw) implements Object {
  factory Token.parse(String text) => Token._(text);
}

@internal
class Hidden {}

@experimental
class Fresh {}

@internal
const String secretValue = 'x';

@visibleForTesting
const int probeLimit = 1;

@visibleForTesting
int probeCount() => 0;

class Shared {
  static late String label;

  void open([int times = 1]) {}

  void handle(covariant Shape shape) {}

  T pick<T extends Object>(T value, {int? index}) => value;

  @internal
  void secret() {}

  @visibleForTesting
  void probe() {}

  void _private() {}

  bool operator ==(Object other) => identical(this, other);

  @Deprecated('Use open')
  void start() {}
}
""";

/// Public declarations of the fixture that no top-level library exports.
const _unexported = '''
mixin Columns {
  int get columnCount => 0;
}

abstract interface class Selects implements Comparable<Object> {
  List<String> select(String sql);
}
''';

Future<void> main() async {
  var failures = 0;
  void check(String name, Object? actual, Object? expected) {
    if ('$actual' == '$expected') {
      stdout.writeln('ok   $name');
    } else {
      failures++;
      stderr.writeln('FAIL $name\n  expected: $expected\n  actual:   $actual');
    }
  }

  final temp = Directory.systemTemp.createTempSync('daravel_api_selftest_');
  try {
    final package = _writeFixture(temp.path);
    final lines = await _surface(package);
    void has(String name, String line) =>
        check(name, lines.contains(line) ? line : lines, line);

    has('a name exported by a library', 'lib a.dart Shape');
    has('a name exported by two libraries (a)', 'lib a.dart Shared');
    has('a name exported by two libraries (b)', 'lib b.dart Shared');
    check(
      'a declaration is listed once',
      lines.where((l) => l.startsWith('type Shared ')).length,
      1,
    );
    has('sealed class', 'type Shape sealed class');
    has(
      'a sealed subtype by its supertype',
      'type Circle final class extends Shape',
    );
    has('constructor', 'ctor Circle.new generative');
    has('constructor parameter', 'ctor Circle.new(0) required double');
    has('final field', 'member Circle.radius field final double');
    has(
      'abstract base class with an interface',
      'type Base abstract base class implements Comparable<Base>',
    );
    has('const constructor', 'ctor Base.new const generative');
    has('abstract interface class', 'type Port abstract interface class');
    has('abstract method', 'member Port.close abstract method -> Future<void>');
    has('mixin class', 'type Both mixin class');
    has('base mixin with its on-type', 'type Logs base mixin on Base');
    has('mixin method', 'member Logs.log method -> void');
    has('mixin method parameter', 'member Logs.log(0) required String');
    has('enum', 'type Color enum');
    has('enum value', 'member Color.red value');
    has('second enum value', 'member Color.green value');
    has('typedef and its target', 'type Handler typedef void Function(String)');
    has('extension on-type', 'type StringX extension on String');
    has('extension getter', 'member StringX.doubled getter -> int');

    // Parameters: one line each, positional ones by index (their names are
    // not part of the API), named ones by name.
    has('a function', 'top configure function -> void');
    has('a positional parameter', 'top configure(0) required int');
    has(
      'an optional named parameter with a default',
      "top configure(name:) optional String = 'x'",
    );
    has('a required named parameter', 'top configure(verbose:) required bool');
    has('an optional named parameter', 'top configure(limit:) optional int?');
    check(
      'a positional parameter name is left out',
      lines.where((l) => l.contains('retries')).toList(),
      <String>[],
    );
    has('optional positional default', 'member Shared.open method -> void');
    has(
      'optional positional parameter',
      'member Shared.open(0) optional int = 1',
    );
    has(
      'covariant parameter',
      'member Shared.handle(0) required covariant Shape',
    );
    has('generic method', 'member Shared.pick method <T extends Object> -> T');
    has('generic method parameter', 'member Shared.pick(0) required T');
    has(
      'generic method named parameter',
      'member Shared.pick(index:) optional int?',
    );
    has('operator', 'member Shared.== operator -> bool');
    has('operator parameter', 'member Shared.==(0) required Object');

    // Defaults that span lines are one line: the analyzer gives a
    // collection literal on one line, and a line break inside a string
    // becomes a space.
    has(
      'a multi-line string default is one line',
      "top wrap(separator:) optional String = ''' '''",
    );
    has(
      'a multi-line list default is one line',
      'top wrap(sizes:) optional List<int> = const [1, 2]',
    );

    has('top-level constant', 'top kLimit const int');
    has('top-level getter', 'top level getter -> int');
    has('top-level setter beside a getter', 'top level= setter int');
    has('an exported setter', 'lib a.dart level=');
    has('experimental tag', 'type Fresh class [experimental]');
    has('deprecated tag', 'member Shared.start method -> void [deprecated]');
    has('static late field', 'member Shared.label field static late String');

    // A named constructor and a member of the same name.
    has('a named constructor', 'ctor Result.ok generative');
    has('its parameter', 'ctor Result.ok(0) required int');
    has('a getter named like it', 'member Result.ok getter -> bool');

    // Supertypes this package does not export are left out of the type
    // line, replaced by their own public supertypes, and their members are
    // listed under the type.
    has('a class with a private mixin', 'type Pool class');
    has('a getter of a private mixin', 'member Pool.count getter -> int');
    has(
      'a field of a private mixin',
      'member Pool.tag field late final String',
    );
    has(
      'a public supertype behind a private superclass',
      'type AlphaRule final class extends Rule',
    );
    has(
      'a getter of a private superclass',
      'member AlphaRule.flags getter -> int',
    );
    has(
      'a public interface behind a private one',
      'type Tagged class implements Rule',
    );
    has(
      'implements in the order of the names',
      'type Multi class implements Both, Rule',
    );
    has('a generic private superclass', 'type IntBox class');
    has(
      'a field of a generic private superclass',
      'member IntBox.value field var int?',
    );
    // An inherited field whose getter or setter the type overrides: the
    // other one keeps its line.
    has('an overriding getter', 'member IntSlot.value getter -> int?');
    has(
      'the inherited setter beside an overriding getter',
      'member IntSlot.value= setter int?',
    );
    has(
      'the inherited getter beside an overriding setter',
      'member NameSlot.value getter -> String?',
    );
    has('an overriding setter', 'member NameSlot.value= setter String?');
    check(
      'an overridden field is not a field line',
      lines
          .where(
            (l) =>
                l.startsWith('member IntSlot.value field') ||
                l.startsWith('member NameSlot.value field'),
          )
          .toList(),
      <String>[],
    );
    // Members of a supertype that is not exported are listed once, on the
    // nearest exported type that inherits them.
    has(
      'a member of a private superclass on the nearest exported type',
      'member Store.maxSize getter -> int',
    );
    check(
      'a member of a private superclass is not repeated on a subclass',
      lines.where((l) => l.startsWith('member DiskStore.')).toList(),
      <String>[],
    );
    has(
      'a mixin\'s on-types in the order of the names',
      'type Audits mixin on Rule, Shared',
    );
    check(
      'a parameter index sorts by number',
      lines.indexOf('top many(2) required int') <
          lines.indexOf('top many(10) required int'),
      true,
    );
    has(
      'public supertypes that are not exported',
      'type Table class implements Comparable<Object>',
    );
    has(
      'a getter of a public mixin that is not exported',
      'member Table.columnCount getter -> int',
    );
    check(
      'a type that is not exported is not named',
      lines
          .where((l) => l.contains('Columns') || l.contains('Selects'))
          .toList(),
      <String>[],
    );

    // Extension types: the representation type, not its name.
    has('extension type', 'type Id extension type (int)');
    has('its primary constructor', 'ctor Id.new const generative');
    has('its representation parameter', 'ctor Id.new(0) required int');
    has('its representation field', 'member Id.value field final int');
    has(
      'extension type with a private representation',
      'type Token extension type (String) implements Object',
    );
    has('extension type factory', 'ctor Token.parse factory');
    has(
      'extension type factory parameter',
      'ctor Token.parse(0) required String',
    );

    has('a name of another package', 'lib b.dart immutable (from meta)');
    check(
      'a name of another package is not declared here',
      lines.where((l) => l.contains(' immutable ')).toList(),
      ['lib b.dart immutable (from meta)'],
    );
    check(
      '@internal, @visibleForTesting and private names are left out',
      lines
          .where(
            (l) =>
                l.contains('Hidden') ||
                l.contains('secret') ||
                l.contains('probe') ||
                l.contains('_'),
          )
          .toList(),
      <String>[],
    );
    check('lines are sorted', [...lines]..sort(compareSurfaceLines), lines);
    check('the fixture has no problem', surfaceProblems(lines), <String>[]);

    // A changed default value is one line out, one line in.
    final impl = File('$package/lib/src/impl.dart');
    impl.writeAsStringSync(
      impl.readAsStringSync().replaceFirst('times = 1', 'times = 2'),
    );
    check(
      'a changed default value is a change',
      surfaceDiff(lines, await _surface(package)),
      [
        '- member Shared.open(0) optional int = 1',
        '+ member Shared.open(0) optional int = 2',
      ],
    );
    check('no change, no diff', surfaceDiff(lines, lines), <String>[]);
    check(
      'a removed line before the line that replaces it',
      surfaceDiff(
        ['member A.f(0) optional int = 2'],
        ['member A.f(0) optional int = 1'],
      ),
      ['- member A.f(0) optional int = 2', '+ member A.f(0) optional int = 1'],
    );
    check(
      'a diff in the order of the keys',
      surfaceDiff(
        ['member A.f method -> int', 'member A.f(0) required int'],
        ['member A.f method -> num', 'member A.f(0) required String'],
      ),
      [
        '- member A.f method -> int',
        '+ member A.f method -> num',
        '- member A.f(0) required int',
        '+ member A.f(0) required String',
      ],
    );

    // The order of the interfaces of a type that is not exported is not
    // part of the API (that of `with` is, and stays as declared).
    final unordered = await _surface(package);
    impl.writeAsStringSync(
      impl.readAsStringSync().replaceFirst(
        'implements Rule, Both {}',
        'implements Both, Rule {}',
      ),
    );
    check(
      'reordered interfaces of a type that is not exported, no diff',
      surfaceDiff(unordered, await _surface(package)),
      <String>[],
    );

    // --check in a repository whose api/ file is stale, on GitHub Actions:
    // a warning annotation and the diff in the step summary.
    final repo = '${temp.path}/repo';
    _writeFixture('$repo/packages');
    final log = StringBuffer();
    check(
      '--write',
      await surface.surfaceCommand(
        ['--write'],
        root: repo,
        out: log,
        err: log,
        environment: const {},
      ),
      0,
    );
    final written = File('$repo/api/fixture.txt');
    final removed = 'top kLimit const int';
    written.writeAsStringSync(
      written.readAsStringSync().replaceFirst('$removed\n', ''),
    );
    final summary = File('${temp.path}/summary.md');
    final out = StringBuffer();
    check(
      '--check of a stale file',
      await surface.surfaceCommand(
        ['--check'],
        root: repo,
        out: out,
        err: log,
        environment: {
          'GITHUB_ACTIONS': 'true',
          'GITHUB_STEP_SUMMARY': summary.path,
        },
      ),
      1,
    );
    check(
      'a warning annotation',
      '$out'.startsWith(
        '::warning file=api/fixture.txt,title=API surface::'
        'api/fixture.txt differs (1 line(s))',
      ),
      true,
    );
    final markdown = summary.existsSync() ? summary.readAsStringSync() : '';
    check(
      'the step summary has the diff',
      markdown.contains('````diff\n+ $removed\n'),
      true,
    );

    // A file with the right lines in another order says so.
    await surface.surfaceCommand(
      ['--write'],
      root: repo,
      out: log,
      err: log,
      environment: const {},
    );
    final fresh = written.readAsLinesSync();
    written.writeAsStringSync(
      '${[fresh[1], fresh[0], ...fresh.skip(2)].join('\n')}\n',
    );
    final reordered = StringBuffer();
    check(
      '--check of a file in another order',
      await surface.surfaceCommand(
        ['--check'],
        root: repo,
        out: log,
        err: reordered,
        environment: const {},
      ),
      1,
    );
    check(
      'a file in another order says so',
      '$reordered'.split('\n').first,
      'api/fixture.txt differs only in the order or spacing of its lines, '
          'from line 1',
    );

    // Two declarations of one name, exported by two libraries: the surface
    // cannot be listed (exit 2), with the two libraries named.
    File('$repo/packages/fixture/lib/src/other.dart')
        .writeAsStringSync('class Shared {}\n');
    File('$repo/packages/fixture/lib/b.dart')
        .writeAsStringSync("export 'src/other.dart';\n");
    final clash = StringBuffer();
    check(
      'two declarations of one name exit 2',
      await surface
          .surfaceCommand(
            ['--check'],
            root: repo,
            out: log,
            err: clash,
            environment: const {},
          )
          .then<Object>((code) => code, onError: (Object e) => 'threw $e'),
      2,
    );
    check(
      'two declarations of one name are named',
      '$clash'.contains(
        'package:fixture: the API surface cannot be listed:\n'
        '  package:fixture exports two declarations named Shared '
        '(package:fixture/src/impl.dart and package:fixture/src/other.dart)',
      ),
      true,
    );

    // A package the generator cannot read (here, a pubspec whose name is
    // quoted): exit 2 and an annotation, not an uncaught error.
    final broken = '${temp.path}/broken';
    File('$broken/packages/quoted/pubspec.yaml')
      ..createSync(recursive: true)
      ..writeAsStringSync("name: 'quoted'\n");
    final brokenOut = StringBuffer();
    final brokenErr = StringBuffer();
    check(
      'an error of the generator exits 2',
      await surface
          .surfaceCommand(
            ['--check'],
            root: broken,
            out: brokenOut,
            err: brokenErr,
            environment: const {'GITHUB_ACTIONS': 'true'},
          )
          .then<Object>((code) => code, onError: (Object e) => 'threw $e'),
      2,
    );
    check(
      'an error of the generator is an annotation',
      '$brokenOut'.startsWith('::warning title=API surface::'),
      true,
    );
    check(
      'an error of the generator is named',
      '$brokenErr'.contains('pubspec.yaml has no name'),
      true,
    );
  } finally {
    temp.deleteSync(recursive: true);
  }

  // What surfaceProblems refuses.
  check(
    'parameter indexes sort by number, before names',
    [
      'member A.f(name:) optional int',
      'member A.f(10) required int',
      'member A.f method -> void',
      'member A.f(2) required int',
      'member A.f2 method -> void',
    ]..sort(compareSurfaceLines),
    [
      'member A.f method -> void',
      'member A.f(2) required int',
      'member A.f(10) required int',
      'member A.f(name:) optional int',
      'member A.f2 method -> void',
    ],
  );
  check(
    'two facts with one key',
    surfaceProblems(['member A.x field final int', 'member A.x getter -> int'])
        .length,
    1,
  );
  check(
    'a constructor and a member of one name have two keys',
    surfaceProblems(['ctor A.x generative', 'member A.x getter -> int']),
    <String>[],
  );
  check(
    'an invalid type',
    surfaceProblems(['top f function -> InvalidType']).length,
    1,
  );
  check(
    'an invalid type inside a type',
    surfaceProblems(['member A.x getter -> List<InvalidType>']).length,
    1,
  );
  check(
    'a name that starts with InvalidType is not an invalid type',
    surfaceProblems(['type InvalidTypeException class implements Exception']),
    <String>[],
  );
  check(
    'InvalidType inside a string literal is not an invalid type',
    surfaceProblems([
      "top f(a:) optional String = 'invalid_type'",
      "top g(a:) optional String = 'InvalidType'",
    ]),
    <String>[],
  );
  check(
    'a line break inside a fact',
    surfaceProblems(["top f(a:) optional String = 'a\nb'"]).length,
    1,
  );
  check(
    'a private name',
    surfaceProblems(['type A class extends _B']).length,
    1,
  );
  check(
    'an underscore inside a string literal is not a private name',
    surfaceProblems([
      "top f(a:) optional List<String> = const ['_token', \"_method\"]",
    ]),
    <String>[],
  );

  // String literals of every form are text, not code; what an
  // interpolation holds is code.
  void clean(String name, String line) =>
      check(name, surfaceProblems([line]), <String>[]);
  void oneProblem(String name, String line) =>
      check(name, surfaceProblems([line]).length, 1);
  clean(
    'a quote inside a triple-quoted string',
    r"top f(a:) optional String = '''it's InvalidType'''",
  );
  clean(
    'a multi-line triple-quoted default on one line',
    r"top f(help:) optional String = ''' It's _internal '''",
  );
  clean(
    'an interpolated string with the same quote',
    r'top f(a:) optional String = "hello ${"InvalidType"}"',
  );
  clean(
    'a quote inside a triple-double-quoted string',
    r'top f(a:) optional String = """a"b _x"""',
  );
  clean(
    'a string inside an interpolation of the same quote',
    r"""top f(a:) optional String = '${'InvalidType'}'""",
  );
  clean(
    'a string inside an interpolation',
    r'top f(a:) optional String = """n: ${"_x".length}"""',
  );
  clean(
    'a dollar sign in a raw string is text',
    r"top f(a:) optional String = r'$_x'",
  );
  clean(
    'an escaped dollar sign is text',
    r"top f(a:) optional String = '\$_x'",
  );
  oneProblem(
    'a backslash ends nothing in a raw string',
    r"top f(a:) optional String = r'a\' + _hidden + 'b'",
  );
  oneProblem(
    'a backslash ends nothing in a raw triple-quoted string',
    r"top f(a:) optional String = r'''x\''' + _hidden + '''y'''",
  );
  oneProblem(
    'an escaped quote does not end a string',
    r"top f(a:) optional String = 'it\'s' + _hidden",
  );
  oneProblem(
    r'a private name interpolated with $',
    r"top f(a:) optional String = '$_prefix/x'",
  );
  oneProblem(
    r'a private name interpolated with ${}',
    r"top f(a:) optional String = '${_prefix}/x'",
  );
  oneProblem(
    'braces nested in an interpolation',
    r'top f(a:) optional String = "${{1: 2}[1] + _x}"',
  );
  oneProblem(
    'a brace inside a string inside an interpolation',
    r"""top f(a:) optional String = "${'}' + _x}" """,
  );
  oneProblem(
    'an invalid type inside an interpolation',
    r'top f(a:) optional String = "${InvalidType}"',
  );

  if (failures > 0) {
    stderr.writeln('$failures check(s) failed.');
    exitCode = 1;
  } else {
    stdout.writeln('All checks passed.');
  }
}

/// The surface of the package at [package], from a collection of its own.
Future<List<String>> _surface(String package) async {
  final collection = AnalysisContextCollection(includedPaths: [package]);
  try {
    return await packageSurface(collection, package);
  } finally {
    await collection.dispose();
  }
}

/// Writes the package `fixture` under [root]: two top-level libraries
/// (`a.dart` exports `lib/src/impl.dart`, `b.dart` `Shared` and meta's
/// `immutable`), its source in `lib/src/impl.dart` and
/// `lib/src/unexported.dart` (which no library exports), and a package
/// config that finds `package:meta` where the workspace's does. Its path.
String _writeFixture(String root) {
  final package = '$root/fixture';
  final workspace = jsonDecode(
    File('.dart_tool/package_config.json').readAsStringSync(),
  ) as Map<String, Object?>;
  final meta = (workspace['packages']! as List)
      .cast<Map<String, Object?>>()
      .firstWhere((p) => p['name'] == 'meta');
  final metaRoot = Directory.current.uri
      .resolve('.dart_tool/')
      .resolve(meta['rootUri']! as String);
  void write(String path, String content) => (File(
    '$package/$path',
  )..createSync(recursive: true)).writeAsStringSync(content);
  write('pubspec.yaml', 'name: fixture\nenvironment:\n  sdk: ^3.14.0\n');
  write(
    '.dart_tool/package_config.json',
    jsonEncode({
      'configVersion': 2,
      'packages': [
        {
          'name': 'fixture',
          'rootUri': '../',
          'packageUri': 'lib/',
          'languageVersion': '3.14',
        },
        {
          'name': 'meta',
          'rootUri': '$metaRoot',
          'packageUri': 'lib/',
          'languageVersion': meta['languageVersion'],
        },
      ],
    }),
  );
  write('lib/a.dart', "export 'src/impl.dart';\n");
  write(
    'lib/b.dart',
    "export 'package:meta/meta.dart' show immutable;\n"
        "export 'src/impl.dart' show Shared;\n",
  );
  write('lib/src/impl.dart', _library);
  write('lib/src/unexported.dart', _unexported);
  return package;
}
