import 'dart:async';
import 'dart:io';

import 'package:meta/meta.dart';

import 'container.dart';
import 'one_line_error.dart';

/// Base class for every exception raised by the framework itself.
abstract class DaravelException implements Exception {
  /// An error with [message].
  const DaravelException(this.message);

  /// Human readable description of the failure.
  final String message;

  @override
  String toString() => '$runtimeType: $message';
}

/// The text `dartisan` writes to stderr, before it exits with code 1, for
/// [error] that a command threw: `Error: ` and one line for a framework
/// error (a [DaravelException]: configuration, a refused command), a query
/// that failed (`QueryException`: no such table, no server), a [StateError],
/// an [ArgumentError], a [TimeoutException] or a [SocketException] (the port
/// of a server is taken), followed by
/// [stackTrace] when [args] hold `--verbose` or `DARAVEL_DEBUG` is `true`
/// (in any case) in [environment] (default: the process's own). Null means
/// the error is not reported this way: it keeps its stack trace and the
/// VM's exit code. `DartisanRunner.execute`, `Application.serveWith` with
/// the arguments of `bin/server.dart`, and the `dartisan` of `daravel_test`
/// use it, so a test sees what the terminal shows.
String? commandFailureReport(
  Object error,
  StackTrace stackTrace,
  List<String> args, {
  Map<String, String>? environment,
}) {
  final message = switch (error) {
    DaravelException(:final message) => message,
    OneLineError(:final message) => message,
    TimeoutException(:final message) => message ?? '$error',
    StateError() ||
    ArgumentError() ||
    SocketException() => '$error'.replaceFirst(RegExp(r'^\w+: '), ''),
    _ => null,
  };
  if (message == null) {
    return null;
  }
  final verbose =
      args.contains('--verbose') ||
      ((environment ?? Platform.environment)['DARAVEL_DEBUG'] ?? '')
              .toLowerCase() ==
          'true';
  return verbose ? 'Error: $message\n$stackTrace' : 'Error: $message';
}

/// Thrown when [Container.make] cannot find a binding for the requested type.
final class BindingResolutionException extends DaravelException {
  /// Nothing is bound for [key] (in [scope], when given).
  BindingResolutionException(this.key, {this.scope})
    : super(
        'No binding registered for [$key]'
        '${scope == null ? '' : ' (active scope: $scope)'}.',
      );

  /// The binding asked for.
  final BindingKey key;

  /// The scope it was asked in.
  final String? scope;
}

/// Thrown when a `scoped` binding is resolved outside of an active [Scope],
/// or for a singleton, which outlives the scope.
final class ScopeRequiredException extends DaravelException {
  /// [key] is scoped and was asked for outside its scope, or, with
  /// [singleton], while that one was being built, through [path].
  ScopeRequiredException(
    this.key, {
    this.singleton,
    this.path = const <BindingKey>[],
  }) : super(
         singleton == null
             ? 'Binding [$key] is scoped and can only be resolved inside '
                   'Container.runScoped (request, job, command or test scope).'
             : 'The singleton [$singleton] asked for [$key] while it was '
                   'being built (${path.join(' -> ')}). [$key] belongs to '
                   'the request, job or command that runs now, and the '
                   'singleton would give it to every later one. Register '
                   '[$singleton] with scoped(), or let it keep the container '
                   'and ask for [$key] when it uses it. '
                   'singleton(..., keepsScoped: true) allows it.',
       ) {
    if (singleton != null) {
      askedAt = StackTrace.current;
    }
  }

  /// The binding asked for.
  final BindingKey key;

  /// The singleton that was being built, if one was.
  final BindingKey? singleton;

  /// What was being built, in order, from [singleton] to [key]; empty
  /// without a [singleton].
  final List<BindingKey> path;

  /// Where [key] was asked for, with a [singleton]: `dartisan doctor` says it.
  @internal
  StackTrace? askedAt;
}

/// Thrown when two factories depend on each other, directly or indirectly.
final class CircularDependencyException extends DaravelException {
  /// Resolving [path] came back to where it started.
  CircularDependencyException(this.path)
    : super('Circular dependency detected: ${path.join(' -> ')}');

  /// The bindings resolved, in order, ending with the repeated one.
  final List<BindingKey> path;
}

/// Raised by [Scope.dispose] when one or more dispose callbacks failed.
final class ScopeDisposeException extends DaravelException {
  /// Disposing the scope [scopeName] threw [errors].
  ScopeDisposeException(this.scopeName, this.errors)
    : super(
        '${errors.length} dispose callback(s) of scope "$scopeName" failed: '
        '${errors.join('; ')}',
      );

  /// The scope disposed.
  final String scopeName;

  /// The errors thrown.
  final List<Object> errors;
}

/// Raised for malformed `.env` files or missing/invalid environment values.
final class EnvException extends DaravelException {
  /// `.env` cannot be read or a value has the wrong type.
  const EnvException(super.message);
}

/// Raised for missing configuration keys/sections or type mismatches.
final class ConfigException extends DaravelException {
  /// The configuration is invalid.
  const ConfigException(super.message);
}
