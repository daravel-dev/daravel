import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

/// Runs [install] and, unless it ends with 0, puts the files it may have
/// changed under [root] back: [named] and the registries in `bootstrap/`.
///
/// It calls the function it is given in front of each step that takes long. A
/// file that has changed since was not changed by it, and is left alone; but
/// `pubspec.lock`, which pub writes.
///
/// `dart pub get` comes last, when the bootstrap imports the new package
/// already. If it fails (no network, or a release whose packages are not
/// all on pub.dev yet), an application left like that does not compile, and
/// with it no `dartisan` command that could mend it.
Future<int> undoUnlessInstalled(
  String root,
  Iterable<String> named,
  Future<int> Function(void Function() written) install,
) async {
  final bootstrap = Directory(p.join(root, 'bootstrap'));
  final paths = {
    'pubspec.yaml',
    'pubspec.lock',
    '.env.example',
    ...named,
    if (bootstrap.existsSync())
      for (final file in bootstrap.listSync().whereType<File>())
        if (p.extension(file.path) == '.dart')
          p.join('bootstrap', p.basename(file.path)),
  };
  Map<String, Uint8List?> read() => {
    for (final path in paths) path: _read(root, path),
  };
  final before = read();
  Map<String, Uint8List?>? installed;

  void undo() {
    final restored = <String>[];
    final left = <String>[];
    for (final MapEntry(key: path, value: bytes) in before.entries) {
      final now = _read(root, path);
      if (_same(bytes, now)) {
        continue;
      }
      if (installed case final installed?
          when path != 'pubspec.lock' && !_same(installed[path], now)) {
        if (!_same(installed[path], bytes)) {
          left.add(path);
        }
        continue;
      }
      final file = File(p.join(root, path));
      if (bytes == null) {
        file.deleteSync();
      } else {
        file.writeAsBytesSync(bytes);
      }
      restored.add(path);
    }
    if (restored.isNotEmpty) {
      stderr.writeln(
        'Nothing installed: ${restored.join(', ')} restored. When pub finds '
        'no matching version of a Daravel package, a release may be on its '
        'way: it reaches pub.dev package by package, so try again later.',
      );
    }
    if (left.isNotEmpty) {
      stderr.writeln(
        '${left.join(', ')}: changed meanwhile, so left as it is. Take out '
        'what the installation had added to it.',
      );
    }
  }

  final int code;
  try {
    code = await install(() => installed = read());
  } catch (_) {
    undo();
    rethrow;
  }
  if (code != 0) {
    undo();
  }
  return code;
}

Uint8List? _read(String root, String path) {
  final file = File(p.join(root, path));
  return file.existsSync() ? file.readAsBytesSync() : null;
}

bool _same(Uint8List? a, Uint8List? b) {
  if (a == null || b == null) {
    return a == b;
  }
  if (a.length != b.length) {
    return false;
  }
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) {
      return false;
    }
  }
  return true;
}
