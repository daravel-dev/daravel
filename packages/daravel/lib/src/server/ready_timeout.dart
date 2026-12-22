/// [timeout] as the supervisors' messages about a worker that was not ready
/// in time name it: `30s`, and `0.5s` for half a second.
String readyTimeoutText(Duration timeout) {
  final seconds = timeout.inMilliseconds / Duration.millisecondsPerSecond;
  return seconds == timeout.inSeconds ? '${timeout.inSeconds}s' : '${seconds}s';
}
