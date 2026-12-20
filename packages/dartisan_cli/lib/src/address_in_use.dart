import 'dart:io';

/// Whether [error], from binding a server socket, says the address is
/// already in use (`EADDRINUSE`): errno 98 on Linux and Android, 48 on
/// macOS and iOS, 10048 (`WSAEADDRINUSE`) on Windows.
///
/// Without an errno, its message decides, as a last resort: a bind the
/// kernel refuses always carries one, so this is for an error raised
/// without it. Known limit: only the English messages match, not a
/// localized one, which then counts as another bind error (a warning).
///
/// Serves `doctor` only, so `package:dartisan_cli/dartisan_cli.dart` does
/// not export it: a name that general would clash with an application's
/// own.
bool addressInUse(SocketException error) {
  final os = error.osError;
  if (os != null && os.errorCode > 0) {
    return os.errorCode ==
        (Platform.isWindows
            ? 10048
            : Platform.isMacOS || Platform.isIOS
            ? 48
            : 98);
  }
  final message = '${os?.message ?? ''} ${error.message}'.toLowerCase();
  return message.contains('address already in use') ||
      // Windows: "Only one usage of each socket address ...".
      message.contains('only one usage of each socket address');
}
