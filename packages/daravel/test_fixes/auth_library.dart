import 'package:daravel/auth.dart';

void main() {
  AuthManager(const AuthConfig(), onWarning: print);
}
