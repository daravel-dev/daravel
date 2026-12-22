/// Where `CompressResponseMiddleware` reports a body it left uncompressed.
/// The application binds one that counts in `AppMetrics`, which this module
/// does not import; without one (the middleware alone) nothing is counted.
final class CompressionMetrics {
  /// Reports to [onUncompressed].
  const CompressionMetrics(this.onUncompressed);

  /// The reason when no worker was free within the wait.
  static const String wait = 'wait';

  /// The reason when the queue of the pool was full.
  static const String queueFull = 'queue_full';

  /// Called with [wait] or [queueFull] for each body left uncompressed.
  final void Function(String reason) onUncompressed;
}
