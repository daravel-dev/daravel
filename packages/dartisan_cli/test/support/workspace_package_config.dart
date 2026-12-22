import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Writes `.dart_tool/package_config.json` into the project at [root]
/// with the packages of this workspace (absolute URIs), so `dart analyze`
/// resolves `package:daravel` there without `pub get`.
void workspacePackageConfig(String root) {
  final workspace = p.normalize(p.join(Directory.current.path, '..', '..'));
  final source = File(p.join(workspace, '.dart_tool', 'package_config.json'));
  final config = jsonDecode(source.readAsStringSync()) as Map<String, Object?>;
  final base = Uri.directory(p.join(workspace, '.dart_tool'));
  final packages = [
    for (final package
        in (config['packages']! as List<Object?>).cast<Map<String, Object?>>())
      {
        ...package,
        'rootUri': base.resolve(package['rootUri']! as String).toString(),
      },
  ];
  File(p.join(root, '.dart_tool', 'package_config.json'))
    ..createSync(recursive: true)
    ..writeAsStringSync(jsonEncode({...config, 'packages': packages}));
}
