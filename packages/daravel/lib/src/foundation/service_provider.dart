import 'dart:async';

import 'container.dart';

/// Registers and boots services, mirroring Laravel's two-phase providers.
///
/// All [register] methods run before any [boot] method. Both may be
/// asynchronous. What [boot] starts, [shutdown] stops. Providers receive the
/// application's [Container]; the `Application`, `ConfigRepository`, `Env`,
/// `Router` and other core services are already bound when [register] is
/// called.
abstract class ServiceProvider {
  /// Providers are usually const.
  const ServiceProvider();

  /// Bind services into the container. Do not resolve other services here.
  FutureOr<void> register(Container container) {}

  /// Called after every provider has registered; safe to resolve services.
  ///
  /// When it throws, the application does not boot: the providers that
  /// booted before this one are shut down and what they opened is closed,
  /// but not what this call started itself before it threw.
  FutureOr<void> boot(Container container) {}

  /// Releases what [boot] started (a timer, a connection, a subscription):
  /// called when the application shuts down, and when a later provider, or
  /// a later step of the boot, fails.
  ///
  /// Called once, for a provider whose [boot] completed, in the reverse
  /// order of [boot]: a provider that used another one is released before
  /// it. The facades and the services of the framework (the database, the
  /// cache, the HTTP client, the logger) still work here; they close after
  /// every provider. A failure is reported and does not keep the others
  /// from being released. What only a binding opens, when it is first
  /// resolved, is closed with `ApplicationBuilder.withShutdown`, which also
  /// runs when this provider never booted.
  FutureOr<void> shutdown(Container container) {}
}

/// A provider whose bindings are registered lazily, the first time one of
/// the types in [provides] is resolved from the container (Laravel's
/// `DeferrableProvider`). Registration must be synchronous because
/// `Container.make` is synchronous; [boot] and [shutdown] are not invoked
/// for deferred providers.
abstract class DeferredServiceProvider extends ServiceProvider {
  /// Providers are usually const.
  const DeferredServiceProvider();

  /// The types this provider binds.
  List<Type> get provides;

  /// Synchronously binds the services listed in [provides].
  void registerDeferred(Container container);

  @override
  void register(Container container) =>
      container.deferred(provides, registerDeferred);
}
