import 'dart:io';

import 'package:analyzer/dart/analysis/analysis_context_collection.dart';
import 'package:analyzer/dart/analysis/results.dart';
import 'package:analyzer/dart/element/element.dart';
import 'package:analyzer/dart/element/type.dart';

/// The public API of the package at [packageDir], one fact per line, sorted
/// (`api/<package>.txt`, written and checked by tool/api/surface.dart):
///
/// - `lib <library> <name>`: the top-level library `lib/<library>` exports
///   `<name>`; ` (from <package>)` when it is declared in another package,
///   whose own file lists it.
/// - `type <name> <kind and modifiers> [extends|with|implements|on ...]`:
///   a class, mixin, enum, extension, extension type or typedef of this
///   package.
/// - `member <type>.<name> <kind> ...`: a constructor, field, getter,
///   setter, method, operator or enum value of a type. Members a public type
///   gets from a private supertype of the package are listed under it.
/// - `top <name> <kind> ...`: a top-level function, variable, getter or
///   setter.
///
/// A line ends in ` [deprecated]` and ` [experimental]` when the
/// declaration has that annotation. Private names and declarations marked
/// `@internal` or `@visibleForTesting` (package:meta) are left out.
/// Inherited members of public supertypes are listed under the supertype,
/// not repeated.
Future<List<String>> packageSurface(
  AnalysisContextCollection collection,
  String packageDir,
) async {
  final root = Directory(packageDir).absolute.uri.normalizePath();
  final name = packageName(File.fromUri(root.resolve('pubspec.yaml')));
  final libDir = Directory.fromUri(root.resolve('lib/'));
  final files = libDir.existsSync()
      ? [
          for (final f in libDir.listSync().whereType<File>())
            if (f.path.endsWith('.dart')) f.uri.pathSegments.last,
        ]
      : <String>[];
  files.sort();

  final surface = _Surface(name);
  for (final file in files) {
    final path = File.fromUri(root.resolve('lib/$file')).path;
    final result = await collection
        .contextFor(path)
        .currentSession
        .getLibraryByUri('package:$name/$file');
    if (result is NotLibraryButPartResult) {
      continue;
    }
    if (result is! LibraryElementResult) {
      throw StateError('package:$name/$file: cannot read it ($result)');
    }
    surface.addLibrary(file, result.element);
  }
  return surface.lines.toList()..sort();
}

/// The `name:` of the pubspec [file].
String packageName(File file) {
  final match = RegExp(
    r'^name:\s*([A-Za-z0-9_]+)\s*$',
    multiLine: true,
  ).firstMatch(file.readAsStringSync());
  if (match == null) {
    throw StateError('${file.path} has no name');
  }
  return match[1]!;
}

/// What changed from [before] to [after]: `- <line>` for a line only in
/// [before], `+ <line>` for a line only in [after], in the order of the
/// lines (a removed line before the line that replaces it).
List<String> surfaceDiff(List<String> before, List<String> after) {
  final old = before.toSet();
  final now = after.toSet();
  final changes = <(String, String)>[
    for (final l in old)
      if (!now.contains(l)) (l, '-'),
    for (final l in now)
      if (!old.contains(l)) (l, '+'),
  ];
  changes.sort((a, b) {
    final byLine = a.$1.compareTo(b.$1);
    return byLine != 0 ? byLine : a.$2.compareTo(b.$2);
  });
  return [for (final (line, sign) in changes) '$sign $line'];
}

class _Surface {
  _Surface(this.package);

  final String package;
  final Set<String> lines = {};

  /// The declarations listed so far, by their exported name.
  final Map<String, Element> _declared = {};

  void addLibrary(String file, LibraryElement library) {
    final names = library.exportNamespace.definedNames2;
    for (final MapEntry(key: name, value: element) in names.entries) {
      if (name.startsWith('_') || _hidden(element)) {
        continue;
      }
      // The setter of a variable or of a getter is listed with it.
      if (name.endsWith('=') &&
          names.containsKey(name.substring(0, name.length - 1))) {
        continue;
      }
      final from = _foreignPackage(element);
      lines.add('lib $file $name${from == null ? '' : ' (from $from)'}');
      if (from != null) {
        continue;
      }
      final seen = _declared[name];
      if (seen == null) {
        _declared[name] = element;
        _declare(name, element);
      } else if (seen != element) {
        throw StateError(
          'package:$package exports two declarations named $name '
          '(${seen.library?.uri} and ${element.library?.uri})',
        );
      }
    }
  }

  /// The package [element] is declared in, when that is not this one:
  /// `daravel`, or `dart:async` for the SDK.
  String? _foreignPackage(Element element) {
    final uri = element.library?.uri;
    if (uri == null) {
      return null;
    }
    if (uri.scheme == 'package') {
      final owner = uri.pathSegments.first;
      return owner == package ? null : owner;
    }
    return uri.scheme == 'dart' ? 'dart:${uri.pathSegments.first}' : '$uri';
  }

  void _declare(String name, Element element) {
    switch (element) {
      case InterfaceElement() || ExtensionElement() || TypeAliasElement():
        lines.add(_tagged('type $name ${_typeHeader(element)}', element));
        if (element is InstanceElement) {
          _members(name, element);
        }
      case TopLevelFunctionElement():
        lines.add(
          _tagged('top $name function ${_signature(element)}', element),
        );
      case GetterElement(isOriginVariable: true, :final variable):
        lines.add(_tagged('top $name ${_variable(variable)}', variable));
      case GetterElement():
        lines.add(
          _tagged('top $name getter -> ${_type(element.returnType)}', element),
        );
      case SetterElement():
        lines.add(
          _tagged(
            'top $name setter ${_parameters(element.formalParameters)}',
            element,
          ),
        );
      default:
        throw StateError(
          'package:$package exports $name, a ${element.kind.displayName} '
          'the API surface does not know',
        );
    }
  }

  /// The kind, modifiers and supertypes of a type.
  String _typeHeader(Element element) {
    final parameters = element is TypeParameterizedElement
        ? _typeParameters(element.typeParameters)
        : '';
    final header = switch (element) {
      ClassElement() => [
        if (element.isAbstract && !element.isSealed) 'abstract',
        if (element.isBase) 'base',
        if (element.isInterface) 'interface',
        if (element.isFinal) 'final',
        if (element.isSealed) 'sealed',
        if (element.isMixinClass) 'mixin',
        'class',
        ..._supertypes(element),
      ],
      MixinElement() => [
        if (element.isBase) 'base',
        'mixin',
        if (element.superclassConstraints.any((t) => !t.isDartCoreObject))
          'on ${_types(element.superclassConstraints)}',
        if (element.interfaces.isNotEmpty)
          'implements ${_types(element.interfaces)}',
      ],
      EnumElement() => ['enum', ..._supertypes(element)],
      ExtensionTypeElement() => [
        'extension type',
        if (element.primaryConstructor.isConst) 'const',
        '(${_type(element.representation.type)} '
            '${element.representation.name})',
        if (element.interfaces.isNotEmpty)
          'implements ${_types(element.interfaces)}',
      ],
      ExtensionElement() => ['extension on ${_type(element.extendedType)}'],
      TypeAliasElement() => ['typedef ${_type(element.aliasedType)}'],
      _ => throw StateError('not a type: $element'),
    };
    return '$parameters${parameters.isEmpty ? '' : ' '}${header.join(' ')}'
        .trimLeft();
  }

  List<String> _supertypes(InterfaceElement element) {
    final superclass = element.supertype;
    return [
      if (superclass != null &&
          !superclass.isDartCoreObject &&
          !(element is EnumElement && superclass.isDartCoreEnum))
        'extends ${_type(superclass)}',
      if (element.mixins.isNotEmpty) 'with ${_types(element.mixins)}',
      if (element.interfaces.isNotEmpty)
        'implements ${_types(element.interfaces)}',
    ];
  }

  /// The members [owner] declares, and those it gets from private
  /// supertypes of this package (`class A with _Helpers`).
  void _members(String owner, InstanceElement element) {
    if (element is InterfaceElement && element is! EnumElement) {
      for (final constructor in element.constructors) {
        if (!_listed(constructor)) {
          continue;
        }
        final kind = [
          if (constructor.isConst) 'const',
          if (constructor.isFactory) 'factory',
          'constructor',
        ].join(' ');
        lines.add(
          _tagged(
            'member $owner.${constructor.name} $kind '
            '${_parameters(constructor.formalParameters)}',
            constructor,
          ),
        );
      }
    }
    for (final field in element.fields) {
      if (field.isOriginGetterSetter ||
          field.isOriginEnumValues ||
          !_listed(field)) {
        continue;
      }
      if (field.isEnumConstant) {
        lines.add(_tagged('member $owner.${field.name} value', field));
      } else {
        lines.add(
          _tagged(
            'member $owner.${field.name} field ${_variable(field)}',
            field,
          ),
        );
      }
    }
    final executables = <ExecutableElement>[
      ...element.getters,
      ...element.setters,
      ...element.methods,
    ];
    if (element is InterfaceElement) {
      for (final member in element.interfaceMembers.values) {
        final from = member.enclosingElement;
        if (from is InstanceElement &&
            from != element &&
            from.isPrivate &&
            _foreignPackage(from) == null) {
          executables.add(member);
        }
      }
    }
    for (final member in executables) {
      if (!_listed(member)) {
        continue;
      }
      if (member is PropertyAccessorElement && member.isOriginVariable) {
        // A field of a private supertype, listed as a field here; the
        // declared fields were listed above.
        final variable = member.variable;
        if (member is GetterElement &&
            variable.enclosingElement != element &&
            _listed(variable)) {
          lines.add(
            _tagged(
              'member $owner.${variable.name} field ${_variable(variable)}',
              variable,
            ),
          );
        }
        continue;
      }
      lines.add(_tagged('member $owner.${_member(member)}', member));
    }
  }

  /// `<name> <modifiers> <kind> <signature>` of a getter, setter or method.
  String _member(ExecutableElement member) {
    final modifiers = [
      if (member.isStatic) 'static',
      if (member.isAbstract) 'abstract',
    ];
    final String kind;
    final String signature;
    final String name;
    switch (member) {
      case GetterElement():
        name = member.name!;
        kind = 'getter';
        signature = '-> ${_type(member.returnType)}';
      case SetterElement():
        name = '${member.name}=';
        kind = 'setter';
        signature = _parameters(member.formalParameters);
      default:
        name = member.name!;
        kind = _isOperator(name) ? 'operator' : 'method';
        signature = _signature(member);
    }
    return [name, ...modifiers, kind, signature].join(' ');
  }

  /// `<type parameters>(<parameters>) -> <return type>`.
  String _signature(ExecutableElement element) =>
      '${_typeParameters(element.typeParameters)}'
      '${_parameters(element.formalParameters)} -> '
      '${_type(element.returnType)}';

  /// `const int`, `final T`, `late final T`, `late T` or `var T`, after
  /// `static` for a static field.
  String _variable(PropertyInducingElement variable) {
    final kind = variable.isConst
        ? 'const'
        : variable.isLate
        ? (variable.isFinal ? 'late final' : 'late')
        : (variable.isFinal ? 'final' : 'var');
    final static = variable is FieldElement && variable.isStatic
        ? 'static '
        : '';
    return '$static$kind ${_type(variable.type)}';
  }

  /// Whether [element] is part of the API: public and neither `@internal`
  /// nor `@visibleForTesting`.
  bool _listed(Element element) => element.isPublic && !_hidden(element);

  String _tagged(String line, Element element) {
    final metadata = _metadata(element);
    return [
      line,
      if (metadata.hasDeprecated) '[deprecated]',
      if (metadata.hasExperimental) '[experimental]',
    ].join(' ');
  }
}

/// Whether [element] is marked `@internal` or `@visibleForTesting`.
bool _hidden(Element element) {
  final metadata = _metadata(element);
  return metadata.hasInternal || metadata.hasVisibleForTesting;
}

/// The annotations of [element]; those of its variable for the getter or
/// setter of a variable.
Metadata _metadata(Element element) =>
    element is PropertyAccessorElement && element.isOriginVariable
    ? element.variable.metadata
    : element.metadata;

String _typeParameters(List<TypeParameterElement> parameters) {
  if (parameters.isEmpty) {
    return '';
  }
  return '<${parameters.map((p) {
    final bound = p.bound;
    return bound == null ? '${p.name}' : '${p.name} extends ${_type(bound)}';
  }).join(', ')}>';
}

/// `(int a, [int b = 1], {required String c, String d = 'x'})`, in the
/// order of the declaration.
String _parameters(List<FormalParameterElement> parameters) {
  final positional = <String>[];
  final optional = <String>[];
  final named = <String>[];
  for (final p in parameters) {
    final text = [
      if (p.isCovariant) 'covariant',
      if (p.isRequiredNamed) 'required',
      _type(p.type),
      if (p.name case final name? when name.isNotEmpty) name,
      if (p.hasDefaultValue && p.defaultValueCode != null)
        '= ${p.defaultValueCode}',
    ].join(' ');
    if (p.isNamed) {
      named.add(text);
    } else if (p.isOptionalPositional) {
      optional.add(text);
    } else {
      positional.add(text);
    }
  }
  return '(${[...positional, if (optional.isNotEmpty) '[${optional.join(', ')}]', if (named.isNotEmpty) '{${named.join(', ')}}'].join(', ')})';
}

String _type(DartType type) => type.getDisplayString();

String _types(List<DartType> types) => types.map(_type).join(', ');

bool _isOperator(String name) => !RegExp(r'^[A-Za-z_$]').hasMatch(name);
