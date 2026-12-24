import 'dart:async';

import 'package:daravel/src/foundation/start_stop.dart';

/// A child of `APP_PROCESSES` that serves, for parent_gone_test.dart: its
/// stop, once its parent is gone, does what the argument says, and a timer
/// keeps the process running. With `guarded` as well, a zone around it takes
/// the errors that nothing catches.
void main(List<String> arguments) {
  void serve() {
    Timer.periodic(const Duration(seconds: 1), (_) {});
    StartStop(
        stop: (_) {},
        within: () => const Duration(seconds: 1),
        onOverdue: (_) async {},
      )
      ..watchParent(const {'DARAVEL_PROCESS_WATCH_PARENT': 'stdin'})
      ..onParentGone = () async {
        switch (arguments.first) {
          case 'fails':
            throw StateError('the stop failed');
          case 'strays':
            unawaited(Future<void>.error(StateError('the stop failed')));
            await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        print('stopped');
      };
    print('serving');
  }

  if (arguments.contains('guarded')) {
    runZonedGuarded(serve, (error, _) => print('guarded: $error'));
  } else {
    serve();
  }
}
