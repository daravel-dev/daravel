import 'package:daravel/daravel.dart';
import 'package:daravel_log_viewer/daravel_log_viewer.dart';
import 'package:test/test.dart';

void main() {
  test('an empty LOG_VIEWER_PATH is the default one, and / is the root', () {
    String path(String value) =>
        LogViewerConfig.fromEnv(Env.fromMap({'LOG_VIEWER_PATH': value})).path;
    for (final blank in ['', '  ', 'null', '(null)']) {
      expect(path(blank), '/log-viewer', reason: '"$blank"');
    }
    expect(path('/'), '/');
  });
}
