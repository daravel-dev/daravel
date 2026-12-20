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
/// belongs to no package, with what differs, 2 when a package's surface
/// cannot be listed (a type the analyzer cannot resolve, two facts with
/// one key, a private name, two declarations exported under one name:
/// tool/api/model.dart says which; or a package the generator cannot
/// read, such as a pubspec without a plain `name:`, a library the
/// analyzer cannot give or a declaration the generator does not know),
/// and 64 for any other argument, or none.
///
/// On GitHub Actions (`GITHUB_ACTIONS=true`), a stale file or a surface
/// that cannot be listed is also a `::warning` annotation, and the lines
/// that differ go to the step summary (`GITHUB_STEP_SUMMARY`), so that the
/// report shows on the pull request while the step does not fail the job.
Future<void> main(List<String> args) async {
  exitCode = await surfaceCommand(args);
}

/// The directory of the generated files.
const String apiDirectory = 'api';

/// `dart run tool/api/surface.dart` with [args] in the repository under
/// [root], with the variables of [environment] (the process's by
/// default); the exit code.
Future<int> surfaceCommand(
  List<String> args, {
  String root = '.',
  StringSink? out,
  StringSink? err,
  Map<String, String>? environment,
}) async {
  final output = out ?? stdout;
  final errors = err ?? stderr;
  final env = environment ?? Platform.environment;
  final actions = env['GITHUB_ACTIONS'] == 'true';
  final summaryPath = env['GITHUB_STEP_SUMMARY'];
  final summary = summaryPath == null || summaryPath.isEmpty
      ? null
      : File(summaryPath);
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

  /// Reports that the surface of [package] cannot be listed, for
  /// [problems]; exit code 2.
  int cannotList(String package, List<String> problems) {
    errors.writeln(
      '$package: the API surface cannot be listed:\n'
      '${problems.map((p) => '  $p').join('\n')}',
    );
    if (actions) {
      output.writeln(
        '::warning title=API surface::$package: the API surface cannot be '
        'listed (${problems.length} problem(s)); see the log',
      );
    }
    summary?.writeAsStringSync(
      '### API surface\n\n$package: the API surface cannot be '
      'listed.\n\n````text\n${problems.join('\n')}\n````\n',
      mode: FileMode.append,
    );
    return 2;
  }

  try {
    for (final p in packages) {
      try {
        final name = packageName(File('${p.path}/pubspec.yaml'));
        final lines = await packageSurface(collection, p.path);
        expected['$name.txt'] = lines.isEmpty ? '' : '${lines.join('\n')}\n';
      } on SurfaceException catch (e) {
        return cannotList('package:${e.package}', e.problems);
      } on StateError catch (e) {
        // A package the generator cannot read: model.dart says why.
        return cannotList(p.path, [e.message]);
      }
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
  final report = StringBuffer();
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
      final path = '$apiDirectory/$name';
      final (what, diff) = _difference(have, want);
      _report(errors, path, what, diff);
      if (actions) {
        output.writeln(
          '::warning file=$path,title=API surface::${_headline(path, what, diff)}; '
          'if the change is intended, run dart run '
          'tool/api/surface.dart --write and commit $apiDirectory/',
        );
      }
      _summarize(report, path, what, diff);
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
  const advice =
      'If the change is intended, run dart run tool/api/surface.dart '
      '--write and commit';
  errors.writeln(
    'The API surface changed (${stale.length} file(s)). $advice '
    '$apiDirectory/.',
  );
  summary?.writeAsStringSync(
    '### API surface: ${stale.length} file(s) differ\n\n'
    '$advice `$apiDirectory/`.\n\n$report',
    mode: FileMode.append,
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

/// How the committed file [have] (null when there is none) differs from
/// [want] (what the packages declare, null for no package), and the lines
/// that differ. When no line is in one and not the other, the first line
/// where they part (an edited file: lines in another order, a repeated
/// line, other spacing).
(String, List<String>) _difference(String? have, String? want) {
  List<String> lines(String? text) =>
      text == null || text.isEmpty ? const [] : text.trimRight().split('\n');
  final diff = surfaceDiff(lines(have), lines(want));
  if (have == null) {
    return ('is missing', diff);
  }
  if (want == null) {
    return ('belongs to no package', diff);
  }
  if (diff.isNotEmpty) {
    return ('differs', diff);
  }
  final a = have.split('\n');
  final b = want.split('\n');
  var line = 0;
  while (line < a.length && line < b.length && a[line] == b[line]) {
    line++;
  }
  return (
    'differs only in the order or spacing of its lines, from line ${line + 1}',
    diff,
  );
}

/// `<path> <what> (<n> line(s))`, without the count when no line differs.
String _headline(String path, String what, List<String> diff) =>
    '$path $what${diff.isEmpty ? '' : ' (${diff.length} line(s))'}';

/// The first 50 lines of [diff] of the file at [path], for the log.
void _report(StringSink err, String path, String what, List<String> diff) {
  err.writeln('${_headline(path, what, diff)}${diff.isEmpty ? '' : ':'}');
  const shown = 50;
  for (final line in diff.take(shown)) {
    err.writeln('  $line');
  }
  if (diff.length > shown) {
    err.writeln('  ... and ${diff.length - shown} more');
  }
}

/// The first 500 lines of [diff] of the file at [path], as Markdown for
/// the step summary.
void _summarize(StringSink md, String path, String what, List<String> diff) {
  const shown = 500;
  md
    ..writeln(
      '<details><summary><code>$path</code> $what'
      '${diff.isEmpty ? '' : ' (${diff.length} line(s))'}</summary>',
    )
    ..writeln();
  if (diff.isNotEmpty) {
    md
      ..writeln('````diff')
      ..writeAll([
        ...diff.take(shown),
        if (diff.length > shown) '... and ${diff.length - shown} more',
      ], '\n')
      ..writeln()
      ..writeln('````')
      ..writeln();
  }
  md
    ..writeln('</details>')
    ..writeln();
}
