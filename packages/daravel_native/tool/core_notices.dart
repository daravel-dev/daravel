import 'dart:convert';
import 'dart:io';

/// Checks that THIRD_PARTY_NOTICES.md is complete for the libraries of the
/// native core: whatever Rust links into them has its section there.
///
///     dart run tool/core_notices.dart
///
/// in this directory, with the `cargo` and `rustc` of
/// native/rust-toolchain.toml on the PATH. The list comes from them, not
/// from this program:
///
/// - the crates of native/Cargo.lock that a released target is built from,
///   each with the licence text its own package holds, word for word;
/// - the crates inside Rust's standard library, which is linked into every
///   library too. The compiler ships them compiled, without their licence
///   files, so that the text is there is checked, not which.
///
/// A section for something that is linked no more is a problem as well: a
/// version that moved leaves one behind.
Future<void> main() async {
  final native = Directory('native').path;
  final required = <Component>[];
  final version = RegExp(
    r'^channel = "(.*)"$',
    multiLine: true,
  ).firstMatch(File('$native/rust-toolchain.toml').readAsStringSync())![1]!;
  required.add(Component('Rust standard library', version));

  final crates = <String, Component>{};
  for (final target in releasedTriples) {
    final metadata = await _run('cargo', [
      'metadata',
      '--locked',
      '--format-version=1',
      '--filter-platform=$target',
    ], native);
    for (final crate in linkedCrates(
      jsonDecode(metadata) as Map<String, Object?>,
    )) {
      crates['$crate'] = crate;
    }
  }
  required.addAll(crates.values);

  final root = (await _run('rustc', ['--print', 'sysroot'], native)).trim();
  required.addAll(standardLibraryCrates(root));

  final problems = noticeProblems(
    File('THIRD_PARTY_NOTICES.md').readAsStringSync(),
    required,
  );
  if (problems.isEmpty) {
    stdout.writeln(
      'THIRD_PARTY_NOTICES.md has every one of: ${required.join(', ')}.',
    );
    return;
  }
  for (final problem in problems) {
    stderr.writeln('THIRD_PARTY_NOTICES.md: $problem');
  }
  exitCode = 1;
}

/// The Rust names of `CorePins.targets`.
const List<String> releasedTriples = [
  'x86_64-unknown-linux-gnu',
  'aarch64-unknown-linux-gnu',
  'aarch64-apple-darwin',
  'x86_64-apple-darwin',
];

/// The heading under which the sections are.
const String coreHeading = "## Daravel's own native core";

/// Something that is linked into the library.
final class Component {
  const Component(this.name, this.version, {this.texts});

  final String name;

  /// `null` when the compiled crate does not tell.
  final String? version;

  /// Its licence files, by name, one of which the notices have to hold;
  /// `null` when they are not on this machine.
  final Map<String, String>? texts;

  @override
  String toString() => version == null ? name : '$name $version';
}

/// The crates of cargo's [metadata] that end up in the library: what its
/// root depends on, and so on; not what only builds or tests it, which
/// Cargo.lock has too.
List<Component> linkedCrates(Map<String, Object?> metadata) {
  final resolve = metadata['resolve']! as Map<String, Object?>;
  final nodes = {
    for (final node in (resolve['nodes']! as List).cast<Map<String, Object?>>())
      node['id']! as String: node,
  };
  final packages = {
    for (final package
        in (metadata['packages']! as List).cast<Map<String, Object?>>())
      package['id']! as String: package,
  };
  final root = resolve['root']! as String;
  final seen = {root};
  final open = [root];
  while (open.isNotEmpty) {
    final node = nodes[open.removeLast()]!;
    for (final dep in (node['deps']! as List).cast<Map<String, Object?>>()) {
      final linked = (dep['dep_kinds']! as List)
          .cast<Map<String, Object?>>()
          .any((kind) => kind['kind'] == null);
      final id = dep['pkg']! as String;
      if (linked && seen.add(id)) open.add(id);
    }
  }
  return [
    for (final id in seen.skip(1))
      Component(
        packages[id]!['name']! as String,
        packages[id]!['version']! as String,
        texts: _licenceFiles(
          File(packages[id]!['manifest_path']! as String).parent,
        ),
      ),
  ];
}

Map<String, String> _licenceFiles(Directory directory) => {
  for (final file in directory.listSync().whereType<File>())
    if (RegExp(
      r'^(licen[cs]e|copying|unlicen[cs]e|notice)',
      caseSensitive: false,
    ).hasMatch(file.uri.pathSegments.last))
      file.uri.pathSegments.last: file.readAsStringSync(),
};

/// What of the compiler's libraries is Rust's own (its section covers
/// it), or is in no cdylib: the test harness, macros and the profiler.
const Set<String> _rustItself = {
  'alloc',
  'compiler_builtins',
  'core',
  'getopts',
  'panic_abort',
  'panic_unwind',
  'proc_macro',
  'profiler_builtins',
  'rustc_literal_escaper',
  'rustc_std_workspace_alloc',
  'rustc_std_workspace_core',
  'rustc_std_workspace_std',
  'std',
  'std_detect',
  'sysroot',
  'test',
  'unwind',
};

/// The crates of others in the standard library of the compiler at
/// [sysroot], with the versions its debug paths name.
List<Component> standardLibraryCrates(String sysroot) {
  final names = <String>{};
  final versions = <String, String>{};
  for (final target in Directory('$sysroot/lib/rustlib').listSync()) {
    final libraries = Directory('${target.path}/lib');
    if (!libraries.existsSync()) continue;
    for (final file in libraries.listSync().whereType<File>()) {
      final name = RegExp(r'^lib(.+)-[0-9a-f]{16}\.rlib$')
          .firstMatch(file.uri.pathSegments.last)?[1];
      if (name == null) continue;
      if (!_rustItself.contains(name)) names.add(name);
      for (final match in RegExp(
        r'/rust/deps/([a-z0-9_-]+?)-(\d+\.\d+\.\d+)',
      ).allMatches(latin1.decode(file.readAsBytesSync()))) {
        versions[match[1]!.replaceAll('-', '_')] = match[2]!;
      }
    }
  }
  if (names.isEmpty) {
    throw StateError('$sysroot has no compiled standard library.');
  }
  return [
    for (final name in names.toList()..sort())
      Component(name.replaceAll('_', '-'), versions[name]),
  ];
}

/// What [notices] lack for [required], and what they have too much, in the
/// sections (`### <name> <version>`) under [coreHeading].
List<String> noticeProblems(String notices, List<Component> required) {
  final text = notices.replaceAll('\r\n', '\n');
  final start = text.indexOf('$coreHeading\n');
  if (start < 0) return ['no part "$coreHeading"'];
  final end = text.indexOf('\n## ', start + 1);
  final sections = <String, String>{};
  for (final part
      in text
          .substring(start, end < 0 ? text.length : end)
          .split('\n### ')
          .skip(1)) {
    final line = part.indexOf('\n');
    sections[_key(part.substring(0, line))] = part.substring(line);
  }

  final problems = <String>[];
  final used = <String>{};
  for (final component in required) {
    final key = component.version != null
        ? _key('$component')
        : sections.keys
              .where((key) => key.startsWith('${_key(component.name)} '))
              .firstOrNull;
    final section = sections[key];
    if (key == null || section == null) {
      problems.add('no section "### $component"');
      continue;
    }
    used.add(key);
    final texts = component.texts;
    if (texts == null) {
      if (!section.contains('~~~~text\n')) {
        problems.add('"### $component" has no licence text');
      }
    } else if (!texts.values.any(
      (text) =>
          text.trim().isNotEmpty && _words(section).contains(_words(text)),
    )) {
      problems.add(
        '"### $component" holds none of its licence files whole: '
        '${texts.keys.join(', ')}',
      );
    }
  }
  for (final key in sections.keys) {
    if (!used.contains(key)) {
      problems.add('"### $key" is linked into no released library');
    }
  }
  return problems;
}

/// crates.io takes `-` and `_` for the same.
String _key(String heading) => heading.trim().replaceAll('_', '-');

String _words(String text) => text.trim().replaceAll(RegExp(r'\s+'), ' ');

Future<String> _run(
  String command,
  List<String> arguments,
  String directory,
) async {
  final result = await Process.run(
    command,
    arguments,
    workingDirectory: directory,
    stdoutEncoding: utf8,
  );
  if (result.exitCode != 0) {
    throw ProcessException(
      command,
      arguments,
      '${result.stderr}',
      result.exitCode,
    );
  }
  return result.stdout as String;
}
