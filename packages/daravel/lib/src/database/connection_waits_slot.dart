import 'package:meta/meta.dart';

/// Where the zone of a request keeps the `ConnectionWaits` of its handler,
/// for as long as the handler runs: the zone may live on for hours, with a
/// WebSocket or a streamed body.
@internal
final class ConnectionWaitsSlot {
  /// An empty one, for the zone value [key].
  ConnectionWaitsSlot() {
    isUsed = true;
  }

  /// The zone value of a slot, or of a `ConnectionWaits` itself.
  static final Object key = Object();

  /// Whether any zone may have that value: until then nobody needs to look
  /// through every zone around a query.
  static bool isUsed = false;

  /// The `ConnectionWaits` of the handler that runs now.
  Object? waits;
}
