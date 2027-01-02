import 'dart:io';

/// Compiles the Dart program [script] once, into [directory], and returns
/// the path of the result, which `dart` runs like the script itself.
///
/// For a test whose program has to be up in time: from source every process
/// compiles Daravel anew, some 4 seconds of processor time each, and on a
/// busy machine that alone passes the 30 seconds a server's processes have
/// to listen. A kernel file starts in a fraction of a second.
///
/// The result keeps the name of [script], `.dart` included: a supervisor
/// starts its children from a script only when it is called that.
Future<String> compileProgram(String script, Directory directory) async {
  final compiled = '${directory.path}/${Uri.file(script).pathSegments.last}';
  final result = await Process.run(Platform.resolvedExecutable, [
    'compile',
    'kernel',
    script,
    '-o',
    compiled,
  ]);
  if (result.exitCode != 0) {
    throw StateError(
      'Could not compile $script: ${result.stdout}${result.stderr}',
    );
  }
  return compiled;
}

/// How a test builds the server program [script] into [directory]: what it
/// starts it with. Compiled by [compileProgram] unless a package whose build
/// hook has a library builds it another way.
typedef BuildProgram = Future<List<String>> Function(
  String script,
  Directory directory,
);

/// The [BuildProgram] of a script without a library of its own.
Future<List<String>> kernelProgram(String script, Directory directory) async =>
    [Platform.resolvedExecutable, await compileProgram(script, directory)];
