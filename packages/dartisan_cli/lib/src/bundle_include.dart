/// `dartisan build --include`: the checks on the paths and the copy into
/// the bundle. Not exported by `package:dartisan_cli`.
library;

import 'dart:io';

import 'package:path/path.dart' as p;

/// Whether [path] and [other] are the same file system object, as the
/// operating system decides: `lıb` (dotless ı) is `lib` on NTFS, `LIB` is
/// `lib` on Windows and macOS. Tests pass their own to simulate such a
/// file system.
typedef SameEntity = bool Function(String path, String other);

/// The default [SameEntity]: both paths exist and, with their symbolic
/// links resolved, are one object (the same file id).
bool sameEntity(String path, String other) {
  try {
    return FileSystemEntity.identicalSync(
      File(path).resolveSymbolicLinksSync(),
      File(other).resolveSymbolicLinksSync(),
    );
  } on FileSystemException {
    return false; // One of them does not exist.
  }
}

/// Top-level bundle directories `--include` may not write into: they hold
/// the executables and their libraries.
const List<String> _bundleOwnDirectories = ['bin', 'lib'];

/// A cheap first pass before the identity checks: [name] lower-cased, with
/// the trailing dots and spaces Windows drops (`LIB.` is `lib` there).
/// Not an identity: NTFS folds more than ASCII ([SameEntity] decides).
String _nameKey(String name) =>
    name.toLowerCase().replaceFirst(RegExp(r'[. ]+$'), '');

/// Whether [name] is an environment file (`.env`, `.env.production`, ...),
/// which holds secrets and never goes into a bundle.
bool _isEnvFile(String name) {
  final key = _nameKey(name);
  return key == '.env' || key.startsWith('.env.');
}

const String _envError =
    '.env files hold secrets; put them on the server, not in the bundle.';
const String _ownError = 'bin/ and lib/ belong to the built bundle.';

/// Why [include] is not a plain relative path inside the project, read as
/// Windows and as POSIX paths so the answer is the same on every host;
/// null when it is one.
///
/// Each check runs on the normalized path: `./C:/app` and `x/../C:/app`
/// normalize to the absolute `C:\app` on Windows.
String? _pathError(String include) {
  for (final context in [p.windows, p.posix]) {
    final normal = context.normalize(include);
    final segments = context.split(normal);
    // A drive (C:public is relative to drive C's current directory), a
    // UNC share or a root; a colon elsewhere names an NTFS stream.
    if (context.isAbsolute(normal) ||
        context.rootPrefix(normal).isNotEmpty ||
        segments.any((segment) => segment.contains(':'))) {
      return 'use a path relative to the project.';
    }
    if (normal == '.' || segments.first == '..') {
      return 'only paths inside the project.';
    }
    if (_bundleOwnDirectories.contains(_nameKey(segments.first))) {
      return _ownError;
    }
    if (segments.any(_isEnvFile)) {
      return _envError;
    }
  }
  return null;
}

/// [path] with the symbolic links of its longest existing part resolved:
/// the build output may not exist yet.
String _realPath(String path) {
  final absolute = p.normalize(p.absolute(path));
  var existing = absolute;
  while (FileSystemEntity.typeSync(existing) == FileSystemEntityType.notFound) {
    final parent = p.dirname(existing);
    if (parent == existing) {
      return absolute;
    }
    existing = parent;
  }
  return p.normalize(
    p.join(
      File(existing).resolveSymbolicLinksSync(),
      p.relative(absolute, from: existing),
    ),
  );
}

bool _inOrAt(String parent, String path) =>
    p.equals(parent, path) || p.isWithin(parent, path);

/// Why the `dartisan build --include` paths [includes] cannot be copied
/// from the project at [root]; empty when all of them can.
///
/// [outputs] are the directories the build writes (`--output`, relative to
/// [root] or absolute): a path that holds one or lies in one is refused. A
/// symbolic link on the way is followed, and refused when it leads outside
/// the project, to its `bin/`, `lib/` or a `.env` file. With [bundle] (the
/// copy, after the build) a path whose top-level name the OS opens as the
/// bundle's own `bin/` or `lib/`, or that would land outside the bundle, is
/// refused too.
List<String> bundleIncludeErrors(
  String root,
  List<String> includes, {
  List<String> outputs = const [],
  String? bundle,
  SameEntity same = sameEntity,
}) {
  final errors = <String>[];
  final realRoot = _realPath(root);
  final envFiles = [
    if (Directory(root).existsSync())
      for (final entry in Directory(root).listSync(followLinks: false))
        if (_isEnvFile(p.basename(entry.path))) entry.path,
  ];
  for (final include in includes) {
    void refuse(String why) => errors.add('--include $include: $why');
    if (_pathError(include) case final why?) {
      refuse(why);
      continue;
    }
    final relative = p.normalize(include);
    final first = p.split(relative).first;
    final source = p.normalize(p.absolute(root, relative));
    if (FileSystemEntity.typeSync(source) == FileSystemEntityType.notFound) {
      refuse('not found in the project.');
      continue;
    }
    final real = File(source).resolveSymbolicLinksSync();
    if (p.equals(realRoot, real)) {
      refuse('only paths inside the project.');
    } else if (!p.isWithin(realRoot, real)) {
      refuse('a symbolic link leads outside the project ($real).');
    } else if (_bundleOwnDirectories.any(
      (own) =>
          same(p.join(root, first), p.join(root, own)) ||
          _inOrAt(_realPath(p.join(root, own)), real),
    )) {
      refuse(_ownError);
    } else if (p.split(p.relative(real, from: realRoot)).any(_isEnvFile) ||
        envFiles.any((env) => same(source, env))) {
      refuse(_envError);
    } else if (outputs.any((output) {
      final built = p.normalize(p.absolute(root, output));
      return _overlap(source, built) || _overlap(real, _realPath(built));
    })) {
      refuse('holds or lies in the build output (${outputs.join(', ')}).');
    } else if (bundle != null) {
      final target = p.join(bundle, relative);
      if (!p.isWithin(bundle, target) ||
          !_inOrAt(_realPath(bundle), _realPath(p.dirname(target)))) {
        refuse('would be written outside the bundle.');
      } else if (_bundleOwnDirectories.any(
        (own) => same(p.join(bundle, first), p.join(bundle, own)),
      )) {
        refuse('would replace the bundle\'s own ${p.join(bundle, first)}.');
      }
    }
  }
  return errors;
}

bool _overlap(String a, String b) => _inOrAt(a, b) || p.isWithin(b, a);

/// What [copyBundleIncludes] did: the refusals and failures ([errors]),
/// the number of files copied, and what was left out ([skipped], relative
/// to the project).
typedef BundleIncludeCopy = ({
  List<String> errors,
  int files,
  List<String> skipped,
});

/// Copies each of [includes] from the project at [root] into [bundle] at
/// the same relative path.
///
/// [bundleIncludeErrors] runs again first, now with the built [bundle]: on
/// any refusal nothing is copied. Each path is copied into a staging
/// directory inside [bundle] and swapped in only when its copy succeeded,
/// so a failed copy keeps what an earlier build put there and an earlier
/// copy never lingers. Inside an included directory `.env` files are
/// skipped, and symbolic links are not copied: a link may lead out of the
/// project, and `public/storage` from `storage:link` is created on the
/// server. Empty directories are kept. [beforeListing] and [beforeSwap]
/// are for tests: they run before each directory is listed, and after the
/// earlier copy was moved aside, before the new one takes its place.
BundleIncludeCopy copyBundleIncludes(
  String root,
  String bundle,
  List<String> includes, {
  List<String> outputs = const [],
  SameEntity same = sameEntity,
  void Function(String directory)? beforeListing,
  void Function(String fresh)? beforeSwap,
}) {
  final errors = bundleIncludeErrors(
    root,
    includes,
    outputs: outputs,
    bundle: bundle,
    same: same,
  );
  final skipped = <String>[];
  var files = 0;
  if (errors.isNotEmpty) {
    return (errors: errors, files: 0, skipped: skipped);
  }
  Directory(bundle).createSync(recursive: true);
  for (final include in includes) {
    final relative = p.normalize(include);
    final target = p.join(bundle, relative);
    // Checked above; kept here so no change above can make the copy write
    // or delete outside the bundle.
    if (!p.isWithin(bundle, target)) {
      throw StateError('--include $include: $target is outside $bundle.');
    }
    final staging = Directory(bundle).createTempSync('.include-');
    try {
      // Resolved again, just after the check: the compile ran since the
      // first one.
      final source = File(p.join(root, relative)).resolveSymbolicLinksSync();
      final fresh = p.join(staging.path, 'new');
      final copy = _copyInto(source, fresh, relative, beforeListing);
      _swap(fresh, target, p.join(staging.path, 'old'), beforeSwap);
      files += copy.files;
      skipped.addAll(copy.skipped);
    } on FileSystemException catch (error) {
      errors.add(
        '--include $include: copy failed (${error.message}'
        '${error.path == null ? '' : ': ${error.path}'}); the bundle keeps '
        'its earlier copy.',
      );
    } finally {
      staging.deleteSync(recursive: true);
    }
  }
  return (errors: errors, files: files, skipped: skipped);
}

/// Copies [source] (resolved, a file or a directory) to [destination], one
/// directory listing at a time; [relative] names it in [skipped].
///
/// Each entry is resolved again and copied only when it is still inside
/// [source]: a directory swapped for a link to elsewhere since the check
/// is skipped. A swap between that resolution and the copy of the entry
/// itself is not caught (the race a path-based copy leaves; the project is
/// the user's own tree).
({int files, List<String> skipped}) _copyInto(
  String source,
  String destination,
  String relative,
  void Function(String directory)? beforeListing,
) {
  if (!FileSystemEntity.isDirectorySync(source)) {
    File(source).copySync(destination);
    return (files: 1, skipped: const []);
  }
  var files = 0;
  final skipped = <String>[];
  final pending = [source];
  while (pending.isNotEmpty) {
    final directory = pending.removeLast();
    Directory(p.join(destination, p.relative(directory, from: source)))
        .createSync(recursive: true);
    beforeListing?.call(directory);
    for (final entry in Directory(directory).listSync(followLinks: false)) {
      final name = p.relative(entry.path, from: source);
      if (entry is Link || !_inOrAt(source, _resolved(entry.path))) {
        skipped.add(p.join(relative, name));
      } else if (entry is Directory) {
        pending.add(entry.path);
      } else if (entry is File && !p.split(name).any(_isEnvFile)) {
        entry.copySync(p.join(destination, name));
        files++;
      }
    }
  }
  return (files: files, skipped: skipped);
}

/// [path] resolved, or itself when it vanished since it was listed.
String _resolved(String path) {
  try {
    return File(path).resolveSymbolicLinksSync();
  } on FileSystemException {
    return path;
  }
}

/// Puts [fresh] at [target], moving what is there to [old] first (it goes
/// with the staging directory) and back when the move of [fresh] fails.
void _swap(
  String fresh,
  String target,
  String old,
  void Function(String fresh)? beforeSwap,
) {
  Directory(p.dirname(target)).createSync(recursive: true);
  final hadTarget =
      FileSystemEntity.typeSync(target, followLinks: false) !=
      FileSystemEntityType.notFound;
  if (hadTarget) {
    _rename(target, old);
  }
  try {
    beforeSwap?.call(fresh);
    _rename(fresh, target);
  } on FileSystemException {
    if (hadTarget) {
      _rename(old, target);
    }
    rethrow;
  }
}

void _rename(String from, String to) {
  switch (FileSystemEntity.typeSync(from, followLinks: false)) {
    case FileSystemEntityType.directory:
      Directory(from).renameSync(to);
    case FileSystemEntityType.link:
      Link(from).renameSync(to);
    default:
      File(from).renameSync(to);
  }
}

/// A reminder when the project has a `public/` directory that [includes]
/// leaves out: the bundled server would answer 404 for its files. An
/// include whose top-level name the OS opens as `public/` (`Public` on
/// Windows and macOS) covers it.
String? bundleIncludeHint(
  String root,
  List<String> includes, {
  SameEntity same = sameEntity,
}) {
  final public = p.join(root, 'public');
  if (!Directory(public).existsSync()) {
    return null;
  }
  final covered = includes.any(
    (include) =>
        _pathError(include) == null &&
        same(p.join(root, p.split(p.normalize(include)).first), public),
  );
  return covered
      ? null
      : 'public/ is not in the bundle; add --include public if the server '
            'serves its files.';
}
