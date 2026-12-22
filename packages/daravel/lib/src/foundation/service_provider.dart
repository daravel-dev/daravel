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

  /// Stops what [boot] started (a timer, a loop, a subscription): called
  /// when the application shuts down, and when a later provider, or a later
  /// step of the boot, fails.
  ///
  /// Called once, for a provider whose [boot] completed, in the reverse
  /// order of [boot]: a provider that used another one is released before
  /// it. The providers come first, before every hook of
  /// `ApplicationBuilder.withShutdown`: they stop what produces work, then
  /// the hooks write out what is left of it. So the facades and the clients
  /// (the database, the cache, Redis, the HTTP client, the logger) still
  /// work here, and a client that a hook may need is not closed here but
  /// with `withShutdown(..., phase: ShutdownPhase.close)`. So is what a
  /// binding opens when it is first resolved: a hook also runs when this
  /// provider never booted.
  ///
  /// A failure is reported and does not keep the others from being released.
  /// What this provider keeps in a field belongs to one application: create
  /// it where the application is built, rather than sharing it.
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
