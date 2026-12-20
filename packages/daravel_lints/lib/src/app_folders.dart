import 'dart:io';

import 'package:path/path.dart' as p;

/// Whether [path], relative to the project root, is a Dart file of the
/// convention folder [folder] (`models`, `jobs`): under `lib/app/`, with a
/// folder named [folder] on its way. So `lib/app/models/user.dart`, a
/// subfolder of it (`lib/app/models/billing/invoice.dart`, as Laravel's
/// `make:model Billing/Invoice`), and the folder of a module
/// (`lib/app/billing/models/invoice.dart`) all count (#480). `/` and `\`
/// both separate folders.
bool inAppFolder(String path, String folder) {
  final parts = path.replaceAll(r'\', '/').split('/');
  return parts.length >= 4 &&
      parts[0] == 'lib' &&
      parts[1] == 'app' &&
      parts.last.endsWith('.dart') &&
      parts.sublist(2, parts.length - 1).contains(folder);
}

/// The Dart files of the convention folder [folder] of the project at
/// [root] ([inAppFolder]), in path order: every `models` folder under
/// `lib/app`, at any depth, and what is under it.
List<File> appFolderFiles(String root, String folder) {
  final app = Directory(p.join(root, 'lib', 'app'));
  if (!app.existsSync()) {
    return const [];
  }
  return app
      .listSync(recursive: true)
      .whereType<File>()
      .where((f) => inAppFolder(p.relative(f.path, from: root), folder))
      .toList()
    ..sort((a, b) => a.path.compareTo(b.path));
}
