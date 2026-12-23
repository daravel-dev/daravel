import 'package:daravel/daravel.dart';

import 'query_filter.dart';

// laravel-teorion's exceptions, with its messages. Laravel answers them as
// 500 (RuntimeException); they come from the client's request, so Daravel
// answers 400.

/// A 400: `?sort=` names a column that may not be sorted.
final class DisallowedSortException extends HttpException {
  /// Sorting by [column] is not allowed.
  DisallowedSortException(String column)
    : super(400, 'Sort column [$column] is not in the allowed sorts list.');
}

/// A 400: `?pagination=cursor` came with a parameter that a cursor cannot
/// follow.
final class CursorPaginationException extends HttpException {
  /// Sorting by [column] is allowed, but not with a cursor: it orders by an
  /// expression, or by a value the rows do not hold.
  CursorPaginationException.sort(String column)
    : super(
        400,
        'Sort column [$column] cannot be used with cursor pagination.',
      );

  /// The parameter [name] orders by an expression.
  CursorPaginationException.parameter(String name)
    : super(400, 'Parameter [$name] cannot be used with cursor pagination.');

  /// The order that the application gives this list: [name] is the parameter
  /// that asked for the cursor, [value] its value.
  CursorPaginationException.list(String name, String value)
    : super(
        400,
        'Parameter [$name] cannot be [$value] for this list: a cursor cannot '
        'follow its order.',
      );
}

/// A 400: a scope that may not be applied.
final class DisallowedScopeException extends HttpException {
  /// The scope [scope] is not allowed.
  DisallowedScopeException(String scope)
    : super(400, 'Scope [$scope] is not in the allowed scopes list.');
}

/// A 400: `?with=` names a relation that may not be loaded.
final class DisallowedWithException extends HttpException {
  /// Loading [relation] is not allowed.
  DisallowedWithException(String relation)
    : super(400, 'Relation [$relation] is not in the allowed withs list.');
}

/// `?visibles[]=password` asked to see a hidden attribute outside
/// [QueryFilter.allowedVisibles] (a Daravel addition: laravel-teorion lets
/// a client un-hide any attribute).
final class DisallowedVisibleException extends HttpException {
  /// Showing [attribute] is not allowed.
  DisallowedVisibleException(String attribute)
    : super(400, 'Attribute [$attribute] is not in the allowed visibles list.');
}

/// `?withs[]=author:id,password` asked for a column outside
/// [QueryFilter.allowedWithColumns] (a Daravel addition: laravel-teorion
/// passes any column through).
final class DisallowedWithColumnsException extends HttpException {
  /// Selecting [column] of [relation] is not allowed.
  DisallowedWithColumnsException(String relation, String column)
    : super(
        400,
        'Column [$column] of relation [$relation] is not in the allowed '
        'with columns list.',
      );
}

/// A 400: a required filter is missing.
final class RequiredFilterMissingException extends HttpException {
  /// The filter [param] is required.
  RequiredFilterMissingException(String param)
    : super(
        400,
        'Required filter parameter [$param] is missing from the request.',
      );
}

/// A whitelisted scope the model does not define (strict mode).
final class ScopeMethodNotFoundException extends DaravelException {
  /// The scope [scope] does not exist on [table].
  ScopeMethodNotFoundException(String scope, String table)
    : super(
        'Scope [$scope] is whitelisted but [$table] defines no scope by that '
        'name.',
      );
}

/// No [QueryFilter] for a model.
final class QueryFilterNotFoundException extends DaravelException {
  /// No query filter is registered for [model].
  QueryFilterNotFoundException(Type model)
    : super(
        'QueryFilter could not be resolved for model [$model]. Register it '
        '(withQueryFilters({$model: ${model}QueryFilter.new})), mix '
        'Filterable into the model, or pass one.',
      );
}
