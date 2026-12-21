import 'dart:io';

import 'package:path/path.dart' as p;

/// Whether [path], relative to the project root, is a Dart file of the
/// convention folder [folder] (`models`, `jobs`): under `lib/app/`, with a
/// folder named [folder] on its way. So `lib/app/models/user.dart`, a
/// subfolder of it (`lib/app/models/billing/invoice.dart`, as Laravel's
/// `make:model Billing/Invoice`), and the folder of a module
/// (`lib/app/billing/models/invoice.dart`) all count (#480). `/` and `\`
/// both separate folders. Names are matched as they are written, case
/// included (`lib/app/Models` is not a models folder), and a path with an
/// empty, `.` or `..` part is refused: it could lead out of `lib/app`.
bool inAppFolder(String path, String folder) {
  final parts = path.replaceAll(r'\', '/').split('/');
  if (parts.any((part) => part.isEmpty || part == '.' || part == '..')) {
    return false;
  }
  return parts.length >= 4 &&
      parts[0] == 'lib' &&
      parts[1] == 'app' &&
      parts.last.endsWith('.dart') &&
      parts.sublist(2, parts.length - 1).contains(folder);
}

/// The Dart files of the convention folder [folder] of the project at
/// [root] ([inAppFolder]), in path order: every `models` folder under
/// `lib/app`, at any depth, and what is under it. Links are not followed,
/// so a link to a folder above cannot make the walk loop.
List<File> appFolderFiles(String root, String folder) {
  final app = Directory(p.join(root, 'lib', 'app'));
  if (!app.existsSync()) {
    return const [];
  }
  return app
      .listSync(recursive: true, followLinks: false)
      .whereType<File>()
      .where((f) => inAppFolder(p.relative(f.path, from: root), folder))
      .toList()
    ..sort((a, b) => a.path.compareTo(b.path));
}

/// A model class: `class Invoice extends Model`, as `model:sync` reads it.
final RegExp _modelClass = RegExp(r'class\s+(\w+)\s+extends\s+Model\b');

/// The model classes that more than one of [files] declares, each with
/// those files in their order: two modules with an `Invoice` each. The
/// model registry and the models barrel import every model file, so such a
/// class is ambiguous there and the project does not compile.
Map<String, List<File>> duplicateModelClasses(Iterable<File> files) {
  final byClass = <String, List<File>>{};
  for (final file in files) {
    final source = file.readAsStringSync();
    for (final match in _modelClass.allMatches(source)) {
      (byClass[match[1]!] ??= []).add(file);
    }
  }
  return {
    for (final MapEntry(:key, :value) in byClass.entries)
      if (value.length > 1) key: value,
  };
}
