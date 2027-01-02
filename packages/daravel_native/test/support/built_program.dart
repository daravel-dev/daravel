import 'dart:io';

/// The `BuildProgram` of a server on this package's engine: [script] built
/// into [directory] by `dart build cli`, with the native library beside it. A
/// kernel file has none, and from source every process compiles Daravel anew.
Future<List<String>> builtProgram(String script, Directory directory) async {
  final result = await Process.run(Platform.resolvedExecutable, [
    ...['build', 'cli', '-t', script, '-o', '${directory.path}/built'],
  ]);
  if (result.exitCode != 0) {
    throw StateError(
      'Could not build $script: ${result.stdout}${result.stderr}',
    );
  }
  final name = Uri.file(script).pathSegments.last.replaceAll('.dart', '');
  return ['${directory.path}/built/bundle/bin/$name'];
}
