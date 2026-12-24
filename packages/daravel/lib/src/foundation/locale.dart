import 'package:meta/meta.dart';

import 'container.dart';

/// The application's keyed translation lines, for the modules below
/// `translation` (validation messages, paginator labels).
abstract interface class TranslationLines {
  /// The line for [key] in [locale] (the current one by default), or `null`;
  /// with [fallback] also in the fallback locale.
  String? line(String key, {String? locale, bool fallback = true});
}

/// [TranslationLines.line] of the active application; `null` outside one.
String? translationLine(String key, {String? locale, bool fallback = true}) =>
    Container.currentOrNull?.tryMake<TranslationLines>()?.line(
      key,
      locale: locale,
      fallback: fallback,
    );

final class _ActiveLocale {
  _ActiveLocale(this.value);
  final String value;
}

/// Per isolate, like the container root.
final _ApplicationLocale _application = _ApplicationLocale();

final class _ApplicationLocale {
  String value = 'en';

  /// Whether a scope of this isolate ever chose a locale of its own.
  bool isChosenInScope = false;
}

/// Refuses where [currentLocale] would, for who has no use for the locale
/// yet: the factory of a singleton may not see the one its scope chose. Where
/// no scope ever chose one there is nothing to refuse.
@internal
void checkCurrentLocale() {
  if (_application.isChosenInScope) {
    currentLocale();
  }
}

Scope? _scope() {
  try {
    return Container.current.currentScope;
  } on StateError {
    return null;
  }
}

/// The locale of the current request, job or command: the one set with
/// [setCurrentLocale] in this scope, else the application's (`APP_LOCALE`).
/// Translations and validation messages follow it.
String currentLocale() {
  final scope = _scope();
  if (scope?.record<_ActiveLocale>() == null) {
    return _application.value;
  }
  // One this scope chose: `get`, which refuses it to a singleton.
  return scope!.get<_ActiveLocale>()!.value;
}

/// Sets the locale of the current scope (Laravel's `App::setLocale`), so
/// concurrent requests never see each other's; outside any scope, the
/// application's.
void setCurrentLocale(String locale) {
  final scope = _scope();
  if (scope != null) {
    _application.isChosenInScope = true;
    scope.put<_ActiveLocale>(_ActiveLocale(locale));
  } else {
    Scope.ensureNotLeftBySingleton('setCurrentLocale');
    _application.value = locale;
  }
}

/// Sets the application locale (`APP_LOCALE`, at boot).
void setApplicationLocale(String locale) => _application.value = locale;
