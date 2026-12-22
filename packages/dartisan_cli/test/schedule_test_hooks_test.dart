import 'dart:io';

import 'package:analyzer/dart/analysis/analysis_context_collection.dart';
import 'package:analyzer/dart/analysis/results.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// How `schedule:run` and `schedule:work` stop (the signal handlers, the
/// drain, the cleanup, the forced exit) is replaced in tests only (#892):
/// the public constructors take the application and the runner, and the
/// test hooks are on a `@visibleForTesting` named constructor.
///
/// Each snippet is analyzed from `.dart_tool/` of this package, where
/// `package:dartisan_cli` resolves and which is no test folder, so a use of
/// a `@visibleForTesting` member is reported as it would be in an app.
const Map<String, String> snippets = {
  'plain.dart': '''
import 'package:dartisan_cli/dartisan_cli.dart';

void use(AppFactory createApp, DartisanRunner runner) {
  ScheduleRunCommand(createApp, runner);
  ScheduleWorkCommand(createApp, runner);
}
''',
  'hooks.dart': '''
import 'package:dartisan_cli/dartisan_cli.dart';

void use(AppFactory createApp, DartisanRunner runner) {
  ScheduleRunCommand.withHooks(createApp, runner, exitProcess: (_) {});
  ScheduleWorkCommand.withHooks(createApp, runner, drain: Duration.zero);
}
''',
  'public_hooks.dart': '''
import 'package:dartisan_cli/dartisan_cli.dart';

void use(AppFactory createApp, DartisanRunner runner) {
  ScheduleRunCommand(createApp, runner, exitProcess: (_) {});
  ScheduleWorkCommand(createApp, runner, drain: Duration.zero);
  ScheduleRunCommand(createApp, runner).exitProcess;
  ScheduleWorkCommand(createApp, runner).watchSignals;
}
''',
};

void main() {
  final target = Directory('.dart_tool/schedule_test_hooks');
  late final Map<String, List<(String, int)>> found;

  setUpAll(() async {
    if (target.existsSync()) {
      target.deleteSync(recursive: true);
    }
    target.createSync(recursive: true);
    for (final MapEntry(:key, :value) in snippets.entries) {
      File(p.join(target.path, key)).writeAsStringSync(value);
    }
    final root = p.normalize(target.absolute.path);
    final collection = AnalysisContextCollection(includedPaths: [root]);
    found = {};
    for (final name in snippets.keys) {
      final path = p.join(root, name);
      final result = await collection
          .contextFor(path)
          .currentSession
          .getErrors(path);
      if (result is! ErrorsResult) {
        fail('$name: not analyzed ($result)');
      }
      found[name] = [
        for (final d in result.diagnostics)
          (
            d.diagnosticCode.lowerCaseName,
            result.lineInfo.getLocation(d.offset).lineNumber,
          ),
      ];
    }
  });

  test('the public constructors take the application and the runner', () {
    expect(found['plain.dart'], isEmpty);
  });

  test('the test hooks are visible for testing only', () {
    expect(found['hooks.dart'], [
      ('invalid_use_of_visible_for_testing_member', 4),
      ('invalid_use_of_visible_for_testing_member', 5),
    ]);
  });

  test('neither the constructors nor the commands expose them', () {
    final lines = {for (final (_, line) in found['public_hooks.dart']!) line};
    expect(lines, {4, 5, 6, 7});
    expect(
      found['public_hooks.dart']!.where((d) => d.$2 < 6).map((d) => d.$1),
      everyElement('undefined_named_parameter'),
    );
  });
}
