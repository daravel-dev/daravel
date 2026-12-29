import 'dart:io';

import 'package:path/path.dart' as p;

/// The directory a server process started from [program] runs in, after the
/// server itself was started from [startedFrom] in [startedIn]. All three are
/// absolute and without symbolic links.
///
/// A server started in the directory of its release (`/srv/app/releases/1`,
/// with `bin/server` below it) reads `.env`, `public/` and `storage/` from
/// there, so a program of another release runs at the same place of that
/// release. A directory that holds both programs, or that has nothing to do
/// with the first, is no release: it stays.
///
/// [context] is that of the paths, by default this system's.
String releaseDirectory({
  required String startedIn,
  required String startedFrom,
  required String program,
  p.Context? context,
}) {
  // A context of its own: the default one asks for the current directory,
  // which may be gone.
  final paths = context ?? p.Context(style: p.style, current: startedIn);
  if (!paths.isWithin(startedIn, startedFrom) ||
      paths.isWithin(startedIn, program)) {
    return startedIn;
  }
  final below = paths.relative(paths.dirname(startedFrom), from: startedIn);
  final names = below == '.' ? const <String>[] : paths.split(below);
  final parts = paths.split(paths.dirname(program));
  final depth = parts.length - names.length;
  if (depth < 1) {
    return bundleDirectory(program, context: paths);
  }
  for (final (i, name) in names.indexed) {
    if (!paths.equals(name, parts[depth + i])) {
      // Laid out in another way: its bundle is what is known of it.
      return bundleDirectory(program, context: paths);
    }
  }
  return paths.joinAll(parts.take(depth));
}

/// The absolute path of a program that was launched as the relative path
/// [launchedAs] in the directory [here].
///
/// After `cd /srv/app/current && ./bin/server` the system names the directory
/// without its links: the release that `current` led to then. [shell], the
/// `PWD` of the shell, names the way it went. That counts when it leads
/// [here] too: a program may be started in another directory than its shell.
String launchPath(
  String launchedAs, {
  required String here,
  required String? shell,
}) {
  final isHere =
      shell != null &&
      p.isAbsolute(shell) &&
      withoutLinks(shell) == withoutLinks(here);
  return p.join(isHere ? shell : here, launchedAs);
}

/// [path] with its symbolic links followed; as it is when nothing is there.
String withoutLinks(String path) {
  try {
    return File(path).resolveSymbolicLinksSync();
  } on FileSystemException {
    return path;
  }
}

/// The directory of the build bundle that holds [program] (`bin/server`).
String bundleDirectory(String program, {required p.Context context}) {
  final directory = context.dirname(program);
  return context.equals(context.basename(directory), 'bin')
      ? context.dirname(directory)
      : directory;
}
