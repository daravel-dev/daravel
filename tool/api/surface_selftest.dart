// Checks tool/api/model.dart on a small package written to a temporary
// directory: the lines it gives for class modifiers, sealed subtypes,
// enums, typedefs, extensions, parameters and their defaults, and what it
// leaves out (`@internal`, `@visibleForTesting`, private names).
//
//   dart run tool/api/surface_selftest.dart
//
// The workspace root has no `package:test`, so this is a plain program
// that exits 1 on a failure.
import 'dart:convert';
import 'dart:io';

import 'package:analyzer/dart/analysis/analysis_context_collection.dart';

import 'model.dart';

const _library = '''
import 'package:meta/meta.dart';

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

mixin _Helpers {
  int get count => 0;

  late final String tag;
}

class Pool with _Helpers {}

@internal
class Hidden {}

@experimental
class Fresh {}

class Shared {
  static late String label;

  void open([int times = 1]) {}

  @internal
  void secret() {}

  @visibleForTesting
  void probe() {}

  void _private() {}

  bool operator ==(Object other) => identical(this, other);

  @Deprecated('Use open')
  void start() {}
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
    has(
      'constructor with a field parameter',
      'member Circle.new constructor (double radius)',
    );
    has('final field', 'member Circle.radius field final double');
    has(
      'abstract base class with an interface',
      'type Base abstract base class implements Comparable<Base>',
    );
    has('const constructor', 'member Base.new const constructor ()');
    has('abstract interface class', 'type Port abstract interface class');
    has(
      'abstract method',
      'member Port.close abstract method () -> Future<void>',
    );
    has('mixin class', 'type Both mixin class');
    has('base mixin with its on-type', 'type Logs base mixin on Base');
    has('mixin method', 'member Logs.log method (String message) -> void');
    has('enum', 'type Color enum');
    has('enum value', 'member Color.red value');
    has('second enum value', 'member Color.green value');
    has('typedef and its target', 'type Handler typedef void Function(String)');
    has('extension on-type', 'type StringX extension on String');
    has('extension getter', 'member StringX.doubled getter -> int');
    has(
      'optional and required named parameters',
      "top configure function (int retries, {String name = 'x', "
          'required bool verbose, int? limit}) -> void',
    );
    has('top-level constant', 'top kLimit const int');
    has('experimental tag', 'type Fresh class [experimental]');
    has('deprecated tag', 'member Shared.start method () -> void [deprecated]');
    has('static late field', 'member Shared.label field static late String');
    has(
      'optional positional default',
      'member Shared.open method ([int times = 1]) -> void',
    );
    has('operator', 'member Shared.== operator (Object other) -> bool');
    has('a class with a private mixin', 'type Pool class with _Helpers');
    has('a getter of a private mixin', 'member Pool.count getter -> int');
    has(
      'a field of a private mixin',
      'member Pool.tag field late final String',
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
                l.contains('_private'),
          )
          .toList(),
      <String>[],
    );
    check('lines are sorted', [...lines]..sort(), lines);

    // A changed default value is one line out, one line in.
    final impl = File('$package/lib/src/impl.dart');
    impl.writeAsStringSync(
      impl.readAsStringSync().replaceFirst('times = 1', 'times = 2'),
    );
    check(
      'a changed default value is a change',
      surfaceDiff(lines, await _surface(package)),
      [
        '- member Shared.open method ([int times = 1]) -> void',
        '+ member Shared.open method ([int times = 2]) -> void',
      ],
    );
    check('no change, no diff', surfaceDiff(lines, lines), <String>[]);
  } finally {
    temp.deleteSync(recursive: true);
  }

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
/// (`a.dart` exports everything, `b.dart` `Shared` and meta's
/// `immutable`), its source in
/// `lib/src/impl.dart`, and a package config that finds `package:meta`
/// where the workspace's does. Its path.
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
  return package;
}
