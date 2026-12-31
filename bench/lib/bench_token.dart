/// The bearer token of scenario 14: user 1's, in Sanctum's `id|secret`
/// format, stored as `sha256(secret)` as Sanctum stores it. In a library of
/// its own, for the harness, which is not to load the framework.
const String benchTokenSecret = 'bench-session-token-0123456789abcdefghijk';

/// `Authorization` of scenario 14.
const String benchToken = '1|$benchTokenSecret';
