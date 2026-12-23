import 'exception_handler.dart';
import 'http_exceptions.dart';
import 'request.dart';
import 'response.dart';

/// The body limit a request arrived with ([Request.bodyLimitArrival]), kept
/// apart from "never recorded": the limit itself may be `null` (no limit).
final class BodyLimitArrival {
  /// Arrived with a limit of [bytes]; `null` means no limit.
  const BodyLimitArrival(this.bytes);

  /// The limit the request arrived with.
  final int? bytes;
}

/// Keeps the body limit [request] has now as the one it arrived with: what
/// the engine set from `HTTP_MAX_BODY`, or what a synthetic request
/// carries. The kernel calls it before it gives JSON and form bodies their
/// own limit, once at the start of each pass of a request through it.
///
/// Every call starts afresh: it replaces what an earlier call kept and
/// clears the mark of [deferBodyRefusal], so a request handed to a kernel a
/// second time has the ceiling it carries then and no refusal left over
/// from the first pass.
void recordArrivedBodyLimit(Request request) {
  request
    ..bodyLimitArrival = BodyLimitArrival(request.maxBodyBytes)
    ..bodyRefusalAwaitsRoute = false;
}

/// The body limit [request] arrived with ([recordArrivedBodyLimit]), the
/// ceiling of `BodyLimitsMiddleware`; `null` means no limit. For a request
/// the kernel never saw it is the limit the request has now.
int? arrivedBodyLimit(Request request) {
  final arrived = request.bodyLimitArrival;
  return arrived == null ? request.maxBodyBytes : arrived.bytes;
}

/// Leaves the refusal of [request] to the kernel: `BodyLimitsMiddleware` ran
/// as global middleware, the body is over the limit (as declared, or as
/// already read), and only the route can tell whether its `bodyLimit`
/// allows the body.
void deferBodyRefusal(Request request) => request.bodyRefusalAwaitsRoute = true;

/// Whether `BodyLimitsMiddleware` left the refusal of [request] to the
/// kernel ([deferBodyRefusal]).
bool bodyRefusalDeferred(Request request) => request.bodyRefusalAwaitsRoute;

/// The `413` of a body over the limit: Laravel's `ValidatePostSize`
/// message; the limit is not disclosed.
Response payloadTooLargeResponse() => laravelErrorResponse(<String, Object?>{
  'message': const PayloadTooLargeHttpException().message,
}, status: 413);
