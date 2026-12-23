/// [timeout] as a message names it (a worker that was not ready in time, a
/// request over its limit): `30s`, and `0.5s` for half a second.
String readyTimeoutText(Duration timeout) {
  final seconds = timeout.inMilliseconds / Duration.millisecondsPerSecond;
  return seconds == timeout.inSeconds ? '${timeout.inSeconds}s' : '${seconds}s';
}
