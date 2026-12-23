import 'dart:convert';
import 'dart:io';

/// Checks that packages/daravel_native/THIRD_PARTY_NOTICES.md is complete
/// for the libraries of the native core: whatever Rust links into them has
/// its section there.
///
/// ```bash
/// dart run tool/native_notices.dart
/// ```
///
/// with the `cargo` and `rustc` of native/rust-toolchain.toml on the PATH,
/// after `cargo fetch --locked` in native/: it asks the network nothing. The
/// list comes from them, not from this program:
///
/// - the crates of native/Cargo.lock that a target of [coreTriples] is built
///   from, each with the licence text its own package holds, word for word;
/// - every other crate of Cargo.lock, by its name in the line that starts
///   with [notLinked], so that no crate comes in without somebody deciding
///   which of the two it is;
/// - the crates inside Rust's standard library, which is linked into every
///   library too, of the targets rustc has installed. The compiler ships
///   them compiled, without their licence files, so that the text is there
///   is checked, not which.
///
/// A section for something that is linked no more is a problem as well: a
/// version that moved leaves one behind.
Future<void> main() async {
  const package = 'packages/daravel_native';
  const native = '$package/native';
  final version = RegExp(
    r'^channel = "(.*)"$',
    multiLine: true,
  ).firstMatch(File('$native/rust-toolchain.toml').readAsStringSync())![1]!;

  Future<Map<String, Object?>> metadata([String? triple]) async {
    final json = await _run('cargo', [
      'metadata',
      '--locked',
      '--offline',
      '--format-version=1',
      if (triple != null) '--filter-platform=$triple',
    ], native);
    return jsonDecode(json) as Map<String, Object?>;
  }

  final crates = <String, Component>{};
  for (final triple in coreTriples) {
    for (final crate in linkedCrates(await metadata(triple))) {
      crates['$crate'] = crate;
    }
  }

  final root = (await _run('rustc', ['--print', 'sysroot'], native)).trim();
  final standard = <String, Component>{};
  for (final triple in coreTriples) {
    final libraries = Directory('$root/lib/rustlib/$triple/lib');
    if (!libraries.existsSync()) {
      stdout.writeln('Not looked at: the standard library of $triple.');
      continue;
    }
    for (final crate in standardLibraryCrates(libraries)) {
      standard['$crate'] = crate;
    }
  }
  if (standard.isEmpty) {
    throw StateError('$root has no compiled standard library.');
  }

  final required = [
    Component('Rust standard library', version),
    ...crates.values,
    ...standard.values,
  ];
  final problems = noticeProblems(
    File('$package/THIRD_PARTY_NOTICES.md').readAsStringSync(),
    required,
    unlinked: {
      for (final crate in lockedCrates(await metadata()))
        if (!crates.containsKey(crate)) crate,
    },
  );
  if (problems.isEmpty) {
    stdout.writeln(
      '$package/THIRD_PARTY_NOTICES.md has every one of: '
      '${required.join(', ')}.',
    );
    return;
  }
  for (final problem in problems) {
    stderr.writeln('$package/THIRD_PARTY_NOTICES.md: $problem');
  }
  exitCode = 1;
}

/// The Rust names of the targets native-core.yml builds, also of those that
/// are not released: whoever builds one of them has the notices with it.
const List<String> coreTriples = [
  'x86_64-unknown-linux-gnu',
  'aarch64-unknown-linux-gnu',
  'aarch64-apple-darwin',
  'x86_64-apple-darwin',
  'x86_64-unknown-linux-musl',
  'aarch64-unknown-linux-musl',
  'x86_64-pc-windows-msvc',
];

/// The heading under which the sections are.
const String coreHeading = "## Daravel's own native core";

/// The start of the line, under [coreHeading], that names the crates of
/// Cargo.lock no library is built from, each as `` `name version` ``.
const String notLinked = 'In Cargo.lock, but linked into no library:';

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

/// Every crate of cargo's [metadata] but its own root: with no platform
/// asked for, all that Cargo.lock names.
Set<String> lockedCrates(Map<String, Object?> metadata) {
  final root = (metadata['resolve']! as Map<String, Object?>)['root'];
  return {
    for (final package
        in (metadata['packages']! as List).cast<Map<String, Object?>>())
      if (package['id'] != root) '${package['name']} ${package['version']}',
  };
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

/// The crates of others in the compiled standard library in [libraries],
/// with the versions its debug paths name.
List<Component> standardLibraryCrates(Directory libraries) {
  final names = <String>{};
  final versions = <String, String>{};
  for (final file in libraries.listSync().whereType<File>()) {
    final name = RegExp(r'^lib(.+)-[0-9a-f]{16}\.rlib$')
        .firstMatch(file.uri.pathSegments.last)?[1];
    if (name == null) continue;
    if (!_rustItself.contains(name)) names.add(name);
    for (final match in RegExp(
      r'[/\\]rust[/\\]deps[/\\]([a-z0-9_-]+?)-(\d+\.\d+\.\d+)',
    ).allMatches(latin1.decode(file.readAsBytesSync()))) {
      versions[match[1]!.replaceAll('-', '_')] = match[2]!;
    }
  }
  return [
    for (final name in names.toList()..sort())
      Component(name.replaceAll('_', '-'), versions[name]),
  ];
}

/// What [notices] lack for [required], and what they have too much, in the
/// sections (`### <name> <version>`) under [coreHeading]; and which crates
/// of [unlinked] the line [notLinked] does not name.
List<String> noticeProblems(
  String notices,
  List<Component> required, {
  Set<String> unlinked = const {},
}) {
  final text = notices.replaceAll('\r\n', '\n');
  final start = text.indexOf('$coreHeading\n');
  if (start < 0) return ['no part "$coreHeading"'];
  final end = text.indexOf('\n## ', start + 1);
  final sections = <String, String>{};
  final parts = text
      .substring(start, end < 0 ? text.length : end)
      .split('\n### ');
  for (final part in parts.skip(1)) {
    final line = part.indexOf('\n');
    sections[_key(part.substring(0, line))] = part.substring(line);
  }

  final problems = <String>[];
  final paragraph = parts.first
      .split('\n\n')
      .firstWhere((text) => text.startsWith(notLinked), orElse: () => '');
  final named = {
    for (final match in RegExp('`([^`]+)`').allMatches(paragraph)) match[1]!,
  };
  for (final crate in unlinked.difference(named)) {
    problems.add('"$notLinked" does not name `$crate`');
  }
  for (final crate in named.difference(unlinked)) {
    problems.add('"$notLinked" names `$crate`, which is linked or gone');
  }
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
      problems.add('"### $key" is linked into no library');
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
