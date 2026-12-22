import 'package:daravel/daravel.dart';

void main() {
  final warnings = <String>[];
  AuthManager(const AuthConfig(), onWarning: warnings.add);
  AuthManager(const AuthConfig(), onWarning: print, appKey: 'key');
  AuthManager(const AuthConfig(), appKey: 'key', onWarning: print);
}
