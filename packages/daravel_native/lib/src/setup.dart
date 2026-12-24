// ignore_for_file: experimental_member_use

import 'dart:io';

import 'package:daravel/daravel.dart';

import 'core/core.dart';
import 'core/transport.dart';
import 'native_transport.dart';

/// `withNativeEngine()` on the application builder.
extension NativeEngineApplicationBuilder on ApplicationBuilder {
  /// Registers the native engine (experimental) under `native`: with
  /// `DARAVEL_ENGINE=native` the server serves through a native library
  /// instead of `dart:io`. Where that cannot run (a platform it has no
  /// library for, musl, glibc older than 2.28, a CPU without the
  /// instructions its library is compiled for), the server logs a warning
  /// once and serves with `dart:io`.
  ///
  /// Its settings come from the application's environment:
  /// `HTTP_NATIVE_INLINE_BODY`, `HTTP_NATIVE_MAX_CONNECTIONS`, for `relic`
  /// alone `HTTP_NATIVE_CHUNKED_BODIES`, and for `core` alone
  /// `HTTP_NATIVE_SEND_TIMEOUT`.
  ///
  /// `HTTP_NATIVE_BACKEND` names the library: `core`, Daravel's own, or
  /// `relic`, that of Serverpod's `relic_native`. Without it the core serves
  /// where the build has its library, and relic elsewhere; the start of the
  /// server and `dartisan doctor` say which, and why. With the core, the
  /// plain connections of the MySQL and PostgreSQL drivers are on the same
  /// event loop as HTTP; those with TLS stay with `dart:io`.
  ApplicationBuilder withNativeEngine() => withHttpEngine(
    NativeTransport.engineName,
    nativeTransport,
  ).withProviders(const [_NativeSockets()]);
}

/// The transport `HTTP_NATIVE_BACKEND` names in [env], or without it the
/// core where this build has its library, and relic elsewhere.
ServerTransport nativeTransport(Env env) => switch (_usesCore(env)) {
  (true, named: true) => CoreTransport.fromEnv(env),
  (true, named: false) => CoreTransport.fromEnv(
    env,
    note:
        "HTTP_NATIVE_BACKEND is not set: the native engine takes Daravel's own "
        'core, since this build has its library. HTTP_NATIVE_BACKEND=relic '
        'goes back to relic_native.',
  ),
  (false, named: true) => NativeTransport.fromEnv(env),
  (false, named: false) => NativeTransport.fromEnv(
    env,
    note:
        'HTTP_NATIVE_BACKEND is not set: the native engine takes relic_native, '
        'since ${CoreTransport.missing(loadError: NativeCore.loadError)}',
  ),
};

/// Whether the core serves, and whether that was named.
(bool, {bool named}) _usesCore(Env env) =>
    switch (env.string('HTTP_NATIVE_BACKEND', '').trim()) {
      'core' => (true, named: true),
      'relic' => (false, named: true),
      '' => (NativeCore.isInBuild, named: false),
      final other => throw ConfigException(
        'HTTP_NATIVE_BACKEND "$other" is not a backend of the native engine: '
        "use core or relic, or leave it out: Daravel's own core then serves "
        'where the build has its library, and relic elsewhere.',
      ),
    };

/// Puts the database connections on the native loop, before anything opens
/// one.
final class _NativeSockets extends ServiceProvider {
  const _NativeSockets();

  @override
  void register(Container container) {
    final env = container.make<Env>();
    final engine =
        Platform.environment['DARAVEL_ENGINE'] ??
        env.string('DARAVEL_ENGINE', '');
    if (engine.trim() != NativeTransport.engineName || !_usesCore(env).$1) {
      return;
    }
    CoreTransport.useForClients(log: container.make<Logger>().info);
  }
}
