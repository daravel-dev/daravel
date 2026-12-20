/// `dartisan build --include`: the checks on the paths and the copy into
/// the bundle. Not exported by `package:dartisan_cli`.
library;

import 'dart:io';

import 'package:path/path.dart' as p;

/// Whether [path] and [other] are the same file system object, as the
/// operating system decides: `LIB` is `lib` on Windows and on macOS (by
/// default), not on Linux. Tests pass their own to simulate a file system.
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
/// Not an identity: only the file system knows which names it opens as the
/// same object ([SameEntity] decides).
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

/// The project-wide facts every check of an include needs, read again for
/// each check: the project may change while the includes are copied.
typedef _Project = ({String realRoot, List<String> envFiles});

_Project _project(String root) => (
  realRoot: _realPath(root),
  envFiles: [
    if (Directory(root).existsSync())
      for (final entry in Directory(root).listSync(followLinks: false))
        if (_isEnvFile(p.basename(entry.path))) entry.path,
  ],
);

/// Why [include] cannot be copied from the project at [root] (null when it
/// can), and the path it resolves to: the path to copy from.
({String? error, String real}) _check(
  String root,
  String include,
  _Project project, {
  required List<String> outputs,
  required String? bundle,
  required SameEntity same,
}) {
  ({String? error, String real}) refuse(String why) => (error: why, real: '');
  if (_pathError(include) case final why?) {
    return refuse(why);
  }
  final relative = p.normalize(include);
  final first = p.split(relative).first;
  final source = p.normalize(p.absolute(root, relative));
  if (FileSystemEntity.typeSync(source) == FileSystemEntityType.notFound) {
    return refuse('not found in the project.');
  }
  final real = File(source).resolveSymbolicLinksSync();
  final realRoot = project.realRoot;
  if (p.equals(realRoot, real)) {
    return refuse('only paths inside the project.');
  }
  if (!p.isWithin(realRoot, real)) {
    return refuse('a symbolic link leads outside the project ($real).');
  }
  if (_bundleOwnDirectories.any(
    (own) =>
        same(p.join(root, first), p.join(root, own)) ||
        _inOrAt(_realPath(p.join(root, own)), real),
  )) {
    return refuse(_ownError);
  }
  if (p.split(p.relative(real, from: realRoot)).any(_isEnvFile) ||
      project.envFiles.any((env) => same(source, env))) {
    return refuse(_envError);
  }
  if (!const [
    FileSystemEntityType.file,
    FileSystemEntityType.directory,
  ].contains(FileStat.statSync(real).type)) {
    // A named pipe would block the copy forever.
    return refuse('not a regular file or directory.');
  }
  if (outputs.any((output) {
    final built = p.normalize(p.absolute(root, output));
    return _overlap(source, built) || _overlap(real, _realPath(built));
  })) {
    return refuse('holds or lies in the build output (${outputs.join(', ')}).');
  }
  if (bundle != null) {
    final target = p.join(bundle, relative);
    final realParent = _realPath(p.dirname(target));
    if (!p.isWithin(bundle, target) ||
        !_inOrAt(_realPath(bundle), realParent)) {
      return refuse('would be written outside the bundle.');
    }
    if (_bundleOwnDirectories.any((own) {
      final realOwn = _realPath(p.join(bundle, own));
      return same(p.join(bundle, first), p.join(bundle, own)) ||
          _inOrAt(realOwn, realParent) ||
          _inOrAt(realOwn, _realPath(target));
    })) {
      return refuse("would be written into the bundle's own bin/ or lib/.");
    }
  }
  return (error: null, real: real);
}

/// Why the `dartisan build --include` paths [includes] cannot be copied
/// from the project at [root]; empty when all of them can.
///
/// [outputs] are the directories the build writes (`--output`, relative to
/// [root] or absolute): a path that holds one or lies in one is refused. A
/// symbolic link on the way is followed, and refused when it leads outside
/// the project, to its `bin/`, `lib/` or a `.env` file. A path that is not
/// a regular file or a directory (a named pipe) is refused. With [bundle]
/// (the copy, after the build) a path whose top-level name the OS opens as
/// the bundle's own `bin/` or `lib/`, whose parent resolves into them or
/// out of the bundle, is refused too.
List<String> bundleIncludeErrors(
  String root,
  List<String> includes, {
  List<String> outputs = const [],
  String? bundle,
  SameEntity same = sameEntity,
}) {
  final project = _project(root);
  return [
    for (final include in includes)
      if (_check(
            root,
            include,
            project,
            outputs: outputs,
            bundle: bundle,
            same: same,
          ).error
          case final why?)
        '--include $include: $why',
  ];
}

bool _overlap(String a, String b) => _inOrAt(a, b) || p.isWithin(b, a);

/// Why [copyBundleIncludes] left an entry of an included directory out.
enum IncludeSkip {
  /// A symbolic link: it may lead out of the project, and `public/storage`
  /// from `storage:link` is created on the server.
  link,

  /// It resolved elsewhere when its turn came (swapped for a link) or was
  /// gone.
  moved,

  /// Not a regular file or a directory: a named pipe, a socket, a device.
  special,
}

/// What [copyBundleIncludes] did: the refusals and failures ([errors]),
/// the number of files copied, and what was left out ([skipped], relative
/// to the project).
typedef BundleIncludeCopy = ({
  List<String> errors,
  int files,
  List<({String path, IncludeSkip why})> skipped,
});

/// Copies each of [includes] from the project at [root] into [bundle] at
/// the same relative path.
///
/// [bundleIncludeErrors] runs again first, now with the built [bundle]: on
/// any refusal nothing is copied. Each include is then checked once more
/// right before its own copy (copying the ones before it takes time) and
/// copied from the path that check resolved, into a staging directory
/// inside [bundle]; it takes its place at the target only when the copy
/// succeeded, so a failed copy leaves no partial copy there. A failure is
/// an error, not an exception. Inside an included directory `.env` files
/// are skipped, and what [IncludeSkip] names is not copied. Empty
/// directories are kept.
///
/// [beforeListing], [beforeEntry] and [beforeSwap] are for tests: they run
/// before each directory is listed, before each listed entry is copied,
/// and after what was at the target moved aside, before the copy takes its
/// place.
BundleIncludeCopy copyBundleIncludes(
  String root,
  String bundle,
  List<String> includes, {
  List<String> outputs = const [],
  SameEntity same = sameEntity,
  void Function(String directory)? beforeListing,
  void Function(String entry)? beforeEntry,
  void Function(String fresh)? beforeSwap,
}) {
  final errors = bundleIncludeErrors(
    root,
    includes,
    outputs: outputs,
    bundle: bundle,
    same: same,
  );
  final skipped = <({String path, IncludeSkip why})>[];
  var files = 0;
  if (errors.isNotEmpty) {
    return (errors: errors, files: 0, skipped: skipped);
  }
  for (final include in includes) {
    final check = _check(
      root,
      include,
      _project(root),
      outputs: outputs,
      bundle: bundle,
      same: same,
    );
    if (check.error case final why?) {
      errors.add('--include $include: $why');
      continue;
    }
    final relative = p.normalize(include);
    final target = p.join(bundle, relative);
    // Checked above; kept here so no change above can make the copy write
    // or delete outside the bundle.
    if (!p.isWithin(bundle, target)) {
      throw StateError('--include $include: $target is outside $bundle.');
    }
    Directory? staging;
    var keepStaging = false;
    try {
      Directory(bundle).createSync(recursive: true);
      staging = Directory(bundle).createTempSync('.include-');
      final fresh = p.join(staging.path, 'new');
      final copy = _copyInto(
        check.real,
        fresh,
        relative,
        beforeListing,
        beforeEntry,
      );
      _swap(fresh, target, p.join(staging.path, 'old'), beforeSwap);
      files += copy.files;
      skipped.addAll(copy.skipped);
    } on _RestoreFailed catch (failure) {
      keepStaging = true;
      errors.add(
        '--include $include: copy failed (${_describe(failure.cause)}), and '
        'what was at $relative in the bundle could not be put back: it is '
        'in ${failure.old}.',
      );
    } on FileSystemException catch (error) {
      errors.add(
        '--include $include: copy failed (${_describe(error)}); no partial '
        'copy is left at $relative in the bundle.',
      );
    } finally {
      if (staging != null && !keepStaging) {
        try {
          staging.deleteSync(recursive: true);
        } on FileSystemException catch (error) {
          errors.add(
            '--include $include: the staging directory ${staging.path} '
            'could not be removed (${_describe(error)}).',
          );
        }
      }
    }
  }
  return (errors: errors, files: files, skipped: skipped);
}

String _describe(FileSystemException error) =>
    '${error.message}${error.path == null ? '' : ': ${error.path}'}';

/// Copies [source] (resolved, a file or a directory) to [destination], one
/// directory listing at a time; [relative] names it in `skipped`.
///
/// Each entry is resolved again when its turn comes and copied only when
/// that is its own path and it is a regular file or a directory: an entry
/// swapped for a link since the listing is skipped. A swap between that
/// check and the copy of the entry itself is not caught: `dart:io` copies
/// by path and cannot open a file without following a link (the project
/// is the user's own tree).
({int files, List<({String path, IncludeSkip why})> skipped}) _copyInto(
  String source,
  String destination,
  String relative,
  void Function(String directory)? beforeListing,
  void Function(String entry)? beforeEntry,
) {
  final skipped = <({String path, IncludeSkip why})>[];
  switch (FileStat.statSync(source).type) {
    case FileSystemEntityType.file:
      File(source).copySync(destination);
      return (files: 1, skipped: skipped);
    case FileSystemEntityType.directory:
      break;
    default:
      throw FileSystemException('Not a regular file or directory', source);
  }
  var files = 0;
  final pending = [source];
  while (pending.isNotEmpty) {
    final directory = pending.removeLast();
    Directory(p.join(destination, p.relative(directory, from: source)))
        .createSync(recursive: true);
    beforeListing?.call(directory);
    for (final entry in Directory(directory).listSync(followLinks: false)) {
      final name = p.relative(entry.path, from: source);
      void skip(IncludeSkip why) =>
          skipped.add((path: p.join(relative, name), why: why));
      beforeEntry?.call(entry.path);
      if (entry is Link) {
        skip(IncludeSkip.link);
      } else if (!p.equals(_resolved(entry.path), entry.path)) {
        skip(IncludeSkip.moved);
      } else {
        switch (FileStat.statSync(entry.path).type) {
          case FileSystemEntityType.directory:
            pending.add(entry.path);
          case FileSystemEntityType.file:
            if (!p.split(name).any(_isEnvFile)) {
              File(entry.path).copySync(p.join(destination, name));
              files++;
            }
          case FileSystemEntityType.notFound:
            skip(IncludeSkip.moved);
          default:
            skip(IncludeSkip.special);
        }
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

/// The copy did not take its place and what was at the target could not
/// be put back: it stays at [old].
final class _RestoreFailed implements Exception {
  _RestoreFailed(this.old, this.cause);

  final String old;
  final FileSystemException cause;
}

/// Puts [fresh] at [target], moving what is there to [old] first and back
/// when the move of [fresh] fails ([_RestoreFailed] when that fails too).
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
  } on FileSystemException catch (cause) {
    if (hadTarget) {
      try {
        _rename(old, target);
      } on FileSystemException {
        throw _RestoreFailed(old, cause);
      }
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
