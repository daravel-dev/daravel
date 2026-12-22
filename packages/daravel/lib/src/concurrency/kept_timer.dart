import 'dart:async';

/// Keeps a timer in this isolate, so that it never cancels its only one,
/// until the function it returns is called. Not exported.
///
/// When an isolate does, as a call that is answered before its timeout does,
/// Dart 3.14 can put the next timer of another isolate, an HTTP worker's for
/// one, behind a later one, and it fires seconds late
/// (https://github.com/dart-lang/sdk/issues/65320, open in December 2026).
///
/// The timer keeps the isolate running. One that may end by itself, with
/// nothing left to wait for, calls the returned function first: the timer
/// then ends within a second, as it fires, since cancelling it from outside
/// would do what this prevents.
void Function() keepTimer() {
  var kept = true;
  Timer.periodic(const Duration(seconds: 1), (timer) {
    if (!kept) {
      timer.cancel();
    }
  });
  return () => kept = false;
}
