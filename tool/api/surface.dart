import 'dart:io';

import 'package:analyzer/dart/analysis/analysis_context_collection.dart';

import 'model.dart';

/// The public API of every package of the workspace, one file each:
/// `api/<package>.txt`, a sorted list of facts (tool/api/model.dart says
/// which), committed so that a change to the API shows in the diff of a
/// pull request.
///
/// ```bash
/// dart run tool/api/surface.dart --write   # refresh api/*.txt
/// dart run tool/api/surface.dart --check   # CI: fail when one is stale
/// ```
///
/// Run from the root of the repository. Exits 0 when the files match (or
/// were written), 1 when `--check` finds one that differs, is missing or
/// belongs to no package, with what differs, and 64 for any other
/// argument, or none.
Future<void> main(List<String> args) async {
  exitCode = await surfaceCommand(args);
}

/// The directory of the generated files.
const String apiDirectory = 'api';

/// `dart run tool/api/surface.dart` with [args] in the repository under
/// [root]; the exit code.
Future<int> surfaceCommand(
  List<String> args, {
  String root = '.',
  StringSink? out,
  StringSink? err,
}) async {
  final output = out ?? stdout;
  final errors = err ?? stderr;
  if (args.length != 1 ||
      (args.single != '--write' && args.single != '--check')) {
    errors.writeln(
      '${args.isEmpty ? 'No argument.' : 'Unknown arguments ${args.join(' ')}.'}\n'
      'Usage: dart run tool/api/surface.dart --write | --check',
    );
    return 64;
  }
  final check = args.single == '--check';

  final packagesDir = Directory('$root/packages');
  final packages = [
    for (final d in packagesDir.listSync().whereType<Directory>())
      if (File('${d.path}/pubspec.yaml').existsSync()) d,
  ]..sort((a, b) => a.path.compareTo(b.path));

  final expected = <String, String>{};
  final collection = AnalysisContextCollection(
    includedPaths: [
      for (final p in packages)
        if (Directory('${p.path}/lib').existsSync())
          _normalized('${p.path}/lib'),
    ],
  );
  try {
    for (final p in packages) {
      final name = packageName(File('${p.path}/pubspec.yaml'));
      final lines = await packageSurface(collection, p.path);
      expected['$name.txt'] = lines.isEmpty ? '' : '${lines.join('\n')}\n';
    }
  } finally {
    await collection.dispose();
  }

  final dir = Directory('$root/$apiDirectory');
  final present = <String, String>{
    if (dir.existsSync())
      for (final f in dir.listSync().whereType<File>())
        if (f.path.endsWith('.txt'))
          f.uri.pathSegments.last: f.readAsStringSync().replaceAll(
            '\r\n',
            '\n',
          ),
  };

  final stale = <String>[];
  final names = {...expected.keys, ...present.keys}.toList()..sort();
  for (final name in names) {
    final want = expected[name];
    final have = present[name];
    if (want == have) {
      continue;
    }
    stale.add(name);
    final file = File('$root/$apiDirectory/$name');
    if (check) {
      _report(errors, '$apiDirectory/$name', have, want);
    } else if (want == null) {
      file.deleteSync();
    } else {
      file.parent.createSync(recursive: true);
      file.writeAsStringSync(want);
    }
  }

  final lineCount = expected.values.fold<int>(
    0,
    (sum, text) => sum + '\n'.allMatches(text).length,
  );
  if (!check) {
    output.writeln(
      'API surface: ${expected.length} packages, $lineCount lines; '
      '${stale.isEmpty ? 'no file changed' : 'updated ${stale.join(', ')}'}.',
    );
    return 0;
  }
  if (stale.isEmpty) {
    output.writeln(
      'API surface: ${expected.length} packages, $lineCount lines, '
      'all up to date.',
    );
    return 0;
  }
  errors.writeln(
    'The API surface changed (${stale.length} file(s)). If the change is '
    'intended, run dart run tool/api/surface.dart --write and commit '
    '$apiDirectory/.',
  );
  return 1;
}

/// [path] made absolute and normalized, as the analyzer wants it.
String _normalized(String path) {
  final normalized = Directory(path).absolute.uri.normalizePath().toFilePath();
  return normalized.length > 1 &&
          (normalized.endsWith('/') || normalized.endsWith(r'\'))
      ? normalized.substring(0, normalized.length - 1)
      : normalized;
}

/// The lines of [have] (the committed file, null when there is none) and
/// [want] (what the packages declare, null for no package) that differ, at
/// most 50 of them.
void _report(StringSink err, String path, String? have, String? want) {
  List<String> lines(String? text) =>
      text == null || text.isEmpty ? const [] : text.trimRight().split('\n');
  final diff = surfaceDiff(lines(have), lines(want));
  final what = have == null
      ? 'is missing'
      : want == null
      ? 'belongs to no package'
      : 'differs';
  err.writeln('$path $what (${diff.length} line(s)):');
  const shown = 50;
  for (final line in diff.take(shown)) {
    err.writeln('  $line');
  }
  if (diff.length > shown) {
    err.writeln('  ... and ${diff.length - shown} more');
  }
}
