import 'dart:convert';
import 'dart:io';

import 'package:yaml/yaml.dart';

import 'guide_pages.dart';
import 'includes.dart';
import 'landing.dart';
import 'i18n.dart';
import 'site.dart';

/// Documentation site generator (BLUEPRINT_V2 §14.4, §11.3):
///
/// ```bash
/// dart run tool/docs/generate.dart                 # refresh docs/guide, build build/site
/// dart run tool/docs/generate.dart --check         # CI: fail when docs/guide is stale
/// dart run tool/docs/generate.dart --version=main --keep   # add a version to build/site
/// dart run tool/docs/generate.dart --stamp=id/routing.md   # a translation is up to date
/// dart run tool/docs/generate.dart --carry-stamps  # move stamps of before #873, then refresh
/// ```
///
/// 1. Renders `docs/guide/parity.md` from `parity.yaml` (side-by-side
///    Laravel ⇄ Daravel tables).
/// 2. Replaces every `<!-- include: path#region -->` … `<!-- /include -->`
///    block of the guide and of the READMEs ([includeReadmes]) with that
///    region of a compiled test file, so their snippets are the code the
///    test suite runs.
/// 3. Builds the site into `build/site`: the landing pages, and the guide
///    of this checkout as `docs/<version>/` (sidebar from
///    `docs/guide/navigation.yaml`, versions from `docs/versions.yaml`).
///    `--keep` adds to an existing build, so the docs workflow can build
///    every version from its own branch into one site.
void main(List<String> args) {
  final check = args.contains('--check');
  String? option(String name) {
    for (final arg in args) {
      if (arg.startsWith('--$name=')) {
        return arg.substring(name.length + 3);
      }
    }
    return null;
  }

  if (args.contains('--list-versions')) {
    // "<id> <branch>" per line, for the docs workflow.
    final versions =
        loadYaml(File('docs/versions.yaml').readAsStringSync()) as YamlMap;
    for (final v in versions['versions'] as YamlList) {
      stdout.writeln('${(v as YamlMap)['id']} ${v['branch']}');
    }
    return;
  }

  final guide = Directory('docs/guide');
  // `--stamp=id/routing.md`: the translation is up to date with its
  // English page again.
  final stamp = option('stamp');
  if (stamp != null) {
    try {
      stdout.writeln(stampTranslation(guide, stamp));
    } on ArgumentError catch (e) {
      stderr.writeln(e.message);
      exitCode = 1;
    }
    return;
  }
  // `--carry-stamps`: a branch of before #873, with main merged into it,
  // gets its translations' stamps moved to their companion files; the
  // generated files are refreshed below.
  if (args.contains('--carry-stamps')) {
    for (final line in carryStamps(guide, englishAt: _gitShow)) {
      stdout.writeln(line);
    }
  }
  final changed = <String>[];

  void write(File file, String content) {
    final current = file.existsSync() ? file.readAsStringSync() : null;
    if (current == content) {
      return;
    }
    changed.add(file.path);
    if (!check) {
      file.parent.createSync(recursive: true);
      file.writeAsStringSync(content);
    }
  }

  // The include blocks of [file] expanded; a region or a file that is not
  // there is reported once every file was read, without a stack trace.
  final broken = <String>[];
  String expanded(File file) {
    final text = file.readAsStringSync();
    try {
      return expandIncludes(text);
    } on StateError catch (error) {
      broken.add('${file.path}: ${error.message}');
    } on FileSystemException catch (error) {
      broken.add('${file.path}: ${error.message} (${error.path})');
    }
    return text;
  }

  final parity = renderParity(File('parity.yaml'));
  write(File('docs/guide/parity.md'), parity);
  final guidePages = <String, String>{};
  for (final file in _markdownFiles(guide)) {
    final content = file.path.endsWith('parity.md') ? parity : expanded(file);
    write(file, content);
    final relative = file.path
        .substring(guide.path.length + 1)
        .replaceAll(r'\', '/');
    // The English pages and the Indonesian translations (`id/`).
    if (!relative.contains('/') || relative.startsWith('id/')) {
      guidePages[relative] = content;
    }
  }
  // The READMEs: their include blocks (the code of `packages/daravel`'s
  // README is tested, as the guide's is), and the release number of the
  // repository's (`<!-- release -->`), so the status line cannot fall
  // behind the packages again.
  final release = _releaseVersion();
  for (final path in includeReadmes()) {
    final readme = File(path);
    write(
      readme,
      expanded(
        readme,
      ).replaceAll(releaseMarker, '<!-- release -->$release<!-- /release -->'),
    );
  }
  if (broken.isNotEmpty) {
    stderr.writeln(
      'Include blocks that cannot be filled:\n  ${broken.join('\n  ')}',
    );
    exitCode = 1;
    return;
  }
  // The guide, searched by `dartisan mcp:serve` (docs_search): one file per
  // page and an index (Blueprint #142, F2). A page file left from a page
  // that is gone is removed (stale in --check).
  checkGuidePageNames(guidePages.keys);
  final pageFiles = <String>{};
  for (final MapEntry(key: page, value: content) in guidePages.entries) {
    final name = guidePageFile(page);
    pageFiles.add(name);
    write(File('$guidePagesDirectory/$name'), renderGuidePage(page, content));
  }
  final pagesDir = Directory(guidePagesDirectory);
  if (pagesDir.existsSync()) {
    for (final file in pagesDir.listSync().whereType<File>()) {
      if (!pageFiles.contains(file.uri.pathSegments.last)) {
        changed.add(file.path);
        if (!check) {
          file.deleteSync();
        }
      }
    }
  }
  write(File(guidePagesIndex), renderGuidePagesIndex(guidePages.keys));
  // Translations: a stale or unstamped one fails the check; pages without
  // one are listed (the site shows them in English with a notice).
  final translations = checkTranslations(guide);
  for (final page in translations.unstamped) {
    translations.stale.add(
      '$page has no source marker; run '
      '`dart run tool/docs/generate.dart --stamp=$page`',
    );
  }
  if (translations.missing.isNotEmpty) {
    stdout.writeln(
      'Not translated yet: ${translations.missing.length} page(s): '
      '${translations.missing.join(', ')}',
    );
  }
  if (translations.stale.isNotEmpty) {
    stderr.writeln(
      'Translations to update:\n  ${translations.stale.join('\n  ')}',
    );
    if (check) {
      exitCode = 1;
      return;
    }
  }
  // The landing page shows regions of tests (landing.dart): the code tabs
  // and the panel "Strings or typed". Each region is there.
  try {
    landingCode();
    waysCode();
  } on StateError catch (error) {
    stderr.writeln('The landing page: ${error.message}');
    exitCode = 1;
    return;
  }
  final localNav = readNavigation(File('docs/guide/navigation.yaml'));
  final problems = checkNavigation(guide, localNav);
  if (problems.isNotEmpty) {
    stderr.writeln(problems.join('\n'));
    exitCode = 1;
    return;
  }

  // `--guide=<dir>`: the guide of another branch (the docs workflow builds
  // every version with this generator). Its navigation is used when it has
  // one; otherwise this one, without missing pages and with extra pages at
  // the end, so an older branch still builds.
  final source = option('guide');
  final siteGuide = source == null ? guide : Directory(source);
  var nav = localNav;
  if (source != null) {
    final own = File('$source/navigation.yaml');
    nav = reconcileNavigation(
      siteGuide,
      own.existsSync() ? readNavigation(own) : localNav,
    );
  }

  if (check) {
    if (changed.isNotEmpty) {
      stderr.writeln(
        'Stale documentation (run `dart run tool/docs/generate.dart`):\n'
        '  ${changed.join('\n  ')}',
      );
      exitCode = 1;
    } else {
      stdout.writeln('docs/guide is up to date.');
    }
    return;
  }
  final (defaultVersion, versions) = readVersions(File('docs/versions.yaml'));
  final version = option('version') ?? defaultVersion;
  final out = Directory(option('out') ?? 'build/site');
  final pages = buildSite(
    guide: siteGuide,
    out: out,
    version: version,
    defaultVersion: defaultVersion,
    versions: versions,
    nav: nav,
    releaseVersion: release,
    clean: !args.contains('--keep'),
  );
  stdout.writeln(
    'Updated ${changed.length} guide file(s); built $pages pages of '
    '$version in ${out.path}.',
  );
}

/// [path] at the commit [ref] names, or null when there is none.
String? _gitShow(String ref, String path) {
  try {
    final result = Process.runSync('git', [
      'show',
      '$ref:$path',
    ], stdoutEncoding: utf8);
    return result.exitCode == 0 ? result.stdout as String : null;
  } on ProcessException {
    return null;
  }
}

String _releaseVersion() =>
    RegExp(r"daravelVersion = '([^']+)'")
        .firstMatch(
          File('packages/daravel/lib/src/foundation/version.dart')
              .readAsStringSync(),
        )
        ?.group(1) ??
    'dev';

Iterable<File> _markdownFiles(Directory dir) =>
    dir
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.endsWith('.md'))
        .toList()
      ..sort((a, b) => a.path.compareTo(b.path));

/// `docs/guide/parity.md` from `parity.yaml`.
String renderParity(File source) {
  final parity = loadYaml(source.readAsStringSync()) as YamlMap;
  String cell(Object? value) =>
      '`${'$value'.replaceAll('|', r'\|').replaceAll('`', "'")}`';
  final out = StringBuffer()
    ..writeln('<!-- GENERATED from parity.yaml by tool/docs/generate.dart. -->')
    ..writeln()
    ..writeln('# Laravel ⇄ Daravel parity')
    ..writeln()
    ..writeln(
      'Laravel ${parity['laravel']} on the left, Daravel ${parity['daravel']} '
      'on the right. Every Daravel symbol below is checked against the source '
      'by `packages/daravel/test/parity_test.dart`, so this table cannot drift '
      'from the code. **async** marks calls you `await`.',
    );
  for (final section in (parity['sections'] as YamlList).cast<YamlMap>()) {
    out
      ..writeln()
      ..writeln('## ${section['name']}')
      ..writeln()
      ..writeln('| Laravel | Daravel | Notes |')
      ..writeln('| :-- | :-- | :-- |');
    for (final entry in (section['symbols'] as YamlList).cast<YamlMap>()) {
      final notes = [
        if (entry['async'] == true) '**async**',
        if (entry['throws'] != null) 'throws `${entry['throws']}`',
        if (entry['note'] != null) '${entry['note']}',
      ].join('; ');
      out.writeln(
        '| ${cell(entry['php'])} | ${cell(entry['dart'])} | $notes |',
      );
    }
  }
  final aliases = parity['middlewareAliases'] as YamlMap;
  out
    ..writeln()
    ..writeln('## Middleware aliases')
    ..writeln()
    ..writeln('| Laravel | Daravel |')
    ..writeln('| :-- | :-- |');
  aliases.forEach((php, dart) => out.writeln('| `$php` | `$dart` |'));
  out
    ..writeln()
    ..writeln('## Not available yet')
    ..writeln()
    ..writeln('| Laravel | Plan |')
    ..writeln('| :-- | :-- |');
  for (final entry in (parity['missing'] as YamlList).cast<YamlMap>()) {
    out.writeln('| ${entry['php']} | ${entry['plan']} |');
  }
  return out.toString();
}
