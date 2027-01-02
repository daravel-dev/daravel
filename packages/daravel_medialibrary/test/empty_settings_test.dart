import 'package:daravel/daravel.dart';
import 'package:daravel_medialibrary/daravel_medialibrary.dart';
import 'package:test/test.dart';

void main() {
  test('an empty MEDIA_DISK is the default one', () {
    for (final blank in ['', '  ', 'null', '(null)']) {
      final env = Env.fromMap({'MEDIA_DISK': blank});
      expect(MediaLibraryConfig.fromEnv(env).diskName, 'public');
    }
  });
}
