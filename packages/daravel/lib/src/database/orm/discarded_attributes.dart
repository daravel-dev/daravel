import '../../foundation/container.dart';

/// Says which attributes mass assignment dropped, once per model and
/// attribute. An application registers one in debug mode and with
/// `APP_ENV=testing`; without it `Model.fill` drops them silently, as
/// Laravel does.
final class DiscardedAttributes {
  /// Gives each report to [_report].
  DiscardedAttributes(this._report);

  final void Function(String message) _report;
  final Set<(Type, String)> _reported = <(Type, String)>{};

  /// The keys come from the input, so what is remembered has a bound; past
  /// it everything is forgotten, and reported again.
  static const int _remembered = 1000;
  static const int _named = 10;
  static const int _keyLength = 64;

  /// The one of the running application, if it reports.
  static DiscardedAttributes? get current {
    final container = Container.currentOrNull;
    return container != null && container.bound<DiscardedAttributes>()
        ? container.make<DiscardedAttributes>()
        : null;
  }

  /// Reports the [keys] that `fill` dropped on a [model]; [fillable] says
  /// whether its definition lists `fillable` rather than `guarded`.
  void report(Type model, List<String> keys, {required bool fillable}) {
    final news = <String>[];
    for (final key in keys) {
      // Fields of every HTML form, never columns.
      if (key == '_token' || key == '_method') {
        continue;
      }
      if (_reported.length >= _remembered) {
        _reported.clear();
      }
      final short = key.length > _keyLength
          ? '${key.substring(0, _keyLength)}...'
          : key;
      if (_reported.add((model, short))) {
        news.add(short);
      }
    }
    if (news.isEmpty) {
      return;
    }
    final names = news.take(_named).map((key) => '"$key"').join(', ');
    final more = news.length > _named
        ? ' and ${news.length - _named} more'
        : '';
    final variable = '$model'.replaceFirstMapped(
      RegExp('^[A-Z]'),
      (match) => match[0]!.toLowerCase(),
    );
    _report(
      '$model: mass assignment ignored $names$more, which '
      '${fillable ? 'its `fillable` does not list. If a request may set '
                'them, add them there' : 'its `guarded` holds back (or which '
                'are no plain column names). If a request may set them, take '
                'them out of it'}; '
      "if only your code does, assign them (`$variable['${news.first}'] = "
      '...`) or use forceFill(). '
      'Model.preventSilentlyDiscardingAttributes = true throws instead.',
    );
  }
}
