import 'package:dartisan_cli/src/project_commands.dart' show projectFrames;
import 'package:test/test.dart';

/// Which lines of a stack trace `doctor` names for a singleton: those of the
/// project.
void main() {
  test('the frames of the project, from its root', () {
    List<String> of(String trace, {String root = '/srv/demo'}) =>
        projectFrames(StackTrace.fromString(trace), root, 'demo');

    expect(
      of('''
#0      _SingletonBuild.refuse (package:daravel/src/foundation/container.dart:80:5)
#1      Container.call (package:daravel/src/foundation/container.dart:300:40)
#2      new Audit (package:demo/app/audit.dart:23:28)
#3      createApp.<anonymous closure>.<anonymous closure> (file:///srv/demo/bootstrap/app.dart:48:30)
#4      Container._build (package:daravel/src/foundation/container.dart:440:20)
#5      Container.buildSingletons (package:daravel/src/foundation/container.dart:510:24)
#6      main (file:///srv/demo/bin/dartisan.dart:9:3)
'''),
      ['lib/app/audit.dart:23', 'bootstrap/app.dart:48'],
    );
    expect(
      of(r'''
#0      new Audit (package:demo/app/audit.dart:23:28)
<asynchronous suspension>
#1      load (file:///C:/srv/demo/bootstrap/app.dart:7)
''', root: r'C:\srv\demo'),
      ['lib/app/audit.dart:23', 'bootstrap/app.dart:7'],
    );
    expect(of('no frames here'), isEmpty);
    expect(
      of('#0      f (package:other/src/f.dart:1:1)\n'),
      isEmpty,
      reason: 'not of the project',
    );
  });
}
