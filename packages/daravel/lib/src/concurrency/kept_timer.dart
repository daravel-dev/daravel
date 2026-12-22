import 'dart:async';

/// Keeps a timer in this isolate for good, so that it never cancels its
/// only one. Not exported.
///
/// When an isolate does, as a call that is answered before its timeout does,
/// Dart 3.14 can put the next timer of another isolate, an HTTP worker's for
/// one, behind a later one, and it fires seconds late
/// (https://github.com/dart-lang/sdk/issues/65320, open in December 2026).
///
/// For an isolate that is killed or ends with `Isolate.exit`: the timer
/// keeps it running otherwise.
void keepTimer() => Timer.periodic(const Duration(hours: 1), (_) {});
