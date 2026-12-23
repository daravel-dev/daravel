import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel_native/src/hook/core_library.dart';

/// A build that gets the released library, as a process of its own, held up
/// where a test wants it. Its arguments: the URL, the sum, the shared
/// directory, and what happens:
///
/// - `run`: nothing;
/// - `wait`: after it read the kept library it writes `read` into a line of
///   stdout, and goes on with the first line of stdin;
/// - `stop`: it ends, as a build that is killed, with half of the library
///   written.
Future<void> main(List<String> args) async {
  final library = await IOOverrides.runZoned(
    () => releasedLibrary(
      Uri.parse(args[0]),
      args[1],
      Directory(args[2]).absolute.uri,
    ),
    createFile: (path) => _File(path, args[3]),
  );
  stdout.writeln(library.toFilePath());
}

/// What `releasedLibrary` does with a file; anything else throws.
final class _File implements File {
  _File(this.path, this._what) : _file = Zone.root.run(() => File(path));

  @override
  final String path;
  final String _what;
  final File _file;

  @override
  Uri get uri => _file.uri;

  @override
  Directory get parent => _file.parent;

  @override
  bool existsSync() => _file.existsSync();

  @override
  void deleteSync({bool recursive = false}) => _file.deleteSync();

  @override
  File renameSync(String newPath) => _file.renameSync(newPath);

  @override
  Uint8List readAsBytesSync() {
    final bytes = _file.readAsBytesSync();
    if (_what == 'wait') {
      stdout.writeln('read');
      stdin.readLineSync();
    }
    return bytes;
  }

  @override
  void writeAsBytesSync(
    List<int> bytes, {
    FileMode mode = FileMode.write,
    bool flush = false,
  }) {
    if (_what != 'stop') return _file.writeAsBytesSync(bytes, flush: flush);
    _file.writeAsBytesSync(bytes.sublist(0, bytes.length ~/ 2), flush: true);
    exit(9);
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
