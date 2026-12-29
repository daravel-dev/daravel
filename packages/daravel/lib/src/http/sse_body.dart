import 'dart:async';

/// The stream of `sseStream`, with what the engine has to know of it to end
/// the connection of a client that was cut off for being slow.
final class SseBody extends StreamView<List<int>> {
  /// The body that [stream] gives.
  SseBody(super.stream);

  /// Called once the client was cut off: what is left is the rest of the
  /// event it is taking and the reconnect delay.
  void Function()? onCutOff;

  /// How many chunks the response has taken.
  int taken = 0;
}
