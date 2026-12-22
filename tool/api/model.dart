import 'dart:io';

import 'package:analyzer/dart/analysis/analysis_context_collection.dart';
import 'package:analyzer/dart/analysis/results.dart';
import 'package:analyzer/dart/element/element.dart';
import 'package:analyzer/dart/element/type.dart';

/// The public API of the package at [packageDir], one fact per line, sorted
/// (`api/<package>.txt`, written and checked by tool/api/surface.dart).
///
/// Each line starts with a key that no other line of the package has
/// ([surfaceKey]): a prefix and a qualified name. What follows the key is
/// what the fact says:
///
/// - `lib <library> <name>`: the top-level library `lib/<library>` exports
///   `<name>` (`<name>=` for a setter that is not a variable's), followed
///   by `(from <package>)` when it is declared in another package, whose
///   own file lists it. The key is the first three words.
/// - `type <name> <kind and modifiers> [extends|with|on|implements ...]`:
///   a class, mixin, enum, extension, extension type (with the type of its
///   representation, not its name) or typedef of this package. A supertype
///   the package does not export (a private one, or a public one no
///   top-level library exports) is replaced by its own supertypes, up to
///   types that are part of an API. The `on` and `implements` types are
///   sorted by name; the `with` types keep their order, which is part of
///   the API.
/// - `ctor <type>.<name> [const] generative|factory`: a constructor;
///   `<type>.new` for the unnamed one.
/// - `member <type>.<name> [static] [abstract] <kind> ...`: a field
///   (`field final int`), getter (`getter -> int`), setter (`<name>=` and
///   `setter int`), method (`method <T> -> T`), operator or enum value
///   (`value`) of a type. The members a type gets from a supertype the
///   package does not export are listed under the type, unless an
///   exported supertype of it gets them too: they are listed once, on the
///   nearest exported type. A field of such a supertype is a field line,
///   or a getter and a setter line when the type overrides one of them.
/// - `top <name> <kind> ...`: a top-level function (`function -> void`),
///   variable (`const int`), getter or setter (`top <name>= setter int`).
/// - `<key>(<index>) ...` and `<key>(<name>:) ...`, sorted right after the
///   line of the constructor, method, operator or function whose key is
///   `<key>`: one of its parameters, `required` or `optional`, then
///   `covariant`, its type and ` = <default>`. A positional parameter is
///   known by its index from 0, since its name is not part of the API; a
///   named parameter by its name. Indexes sort by number, before names
///   ([compareSurfaceLines]). A line break inside a default value,
///   with the spaces around it, becomes one space.
///
/// A line ends in ` [deprecated]` and ` [experimental]` when the
/// declaration has that annotation. Private names and declarations marked
/// `@internal` or `@visibleForTesting` (package:meta) are left out.
/// Inherited members of exported supertypes are listed under the
/// supertype, not repeated. Throws a [SurfaceException] when the lines have
/// a problem ([surfaceProblems]) or two libraries of the package export
/// two declarations of one name.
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

  final libraries = <String, LibraryElement>{};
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
    libraries[file] = result.element;
  }
  final surface = _Surface(name, libraries.values);
  for (final MapEntry(key: file, value: library) in libraries.entries) {
    surface.addLibrary(file, library);
  }
  final lines = surface.lines.toList()..sort(compareSurfaceLines);
  final problems = [...surface.problems, ...surfaceProblems(lines)];
  if (problems.isNotEmpty) {
    throw SurfaceException(name, problems);
  }
  return lines;
}

/// The API surface of [package] cannot be listed; [problems] says why.
class SurfaceException implements Exception {
  SurfaceException(this.package, this.problems);

  final String package;
  final List<String> problems;

  @override
  String toString() =>
      'package:$package: the API surface cannot be listed:\n'
      '${problems.map((p) => '  $p').join('\n')}';
}

/// The key of a [line] of the surface: its first three words for a `lib`
/// line, its first two otherwise (`ctor Response.webSocket`,
/// `member Request.queryInt(0)`).
String surfaceKey(String line) {
  final words = line.split(' ');
  return words.take(words.first == 'lib' ? 3 : 2).join(' ');
}

/// What is wrong with the surface [lines]: two lines with one key, a line
/// break inside a line, a type the analyzer could not resolve (the name
/// `InvalidType` outside a string literal: no `dart pub get`, or an error
/// in the source), or a private name outside a string literal (the
/// interpolations of a literal count as outside: [_withoutStrings]). Empty
/// when nothing is.
List<String> surfaceProblems(List<String> lines) {
  final problems = <String>[];
  final byKey = <String, String>{};
  for (final line in lines) {
    final shown = line.replaceAll('\r', r'\r').replaceAll('\n', r'\n');
    if (line.contains('\n') || line.contains('\r')) {
      problems.add('a line break inside one fact: $shown');
    }
    if (_invalidType.hasMatch(_withoutStrings(line))) {
      problems.add(
        'a type the analyzer could not resolve (run dart pub get, and '
        'check that the package analyzes): $shown',
      );
    }
    final private = _privateName.firstMatch(_withoutStrings(line));
    if (private != null) {
      problems.add('the private name ${private[1]}: $shown');
    }
    final key = surfaceKey(line);
    final other = byKey[key];
    if (other == null) {
      byKey[key] = line;
    } else {
      problems.add('two facts with the key "$key": $other | $shown');
    }
  }
  return problems;
}

final RegExp _privateName = RegExp(r'(?:^|[^A-Za-z0-9_$])(_[A-Za-z0-9_$]+)');

/// How the analyzer prints a type it could not resolve, as a whole name.
final RegExp _invalidType = RegExp(
  r'(?:^|[^A-Za-z0-9_$])InvalidType(?![A-Za-z0-9_$])',
);

/// [line] with the text of its Dart string literals left out: each literal
/// becomes `''`, and what its interpolations hold (`$name`, `${...}`) is
/// kept, between spaces, as code. A literal is `'...'` or `"..."`, triple
/// quoted or not, raw (`r'...'`: no escape, no interpolation) or not; an
/// interpolation can hold braces and strings of its own.
///
/// What an interpolation holds counts as code, so a private name or
/// `InvalidType` there is a problem: in a default value, which is
/// constant, an interpolation can only name a constant, and that name is
/// part of the default as much as one outside a string.
String _withoutStrings(String line) =>
    (_CodeScanner(line)..code()).out.toString();

/// Reads a line of Dart source for [_withoutStrings].
class _CodeScanner {
  _CodeScanner(this.source);

  final String source;
  final StringBuffer out = StringBuffer();
  int at = 0;

  /// Code up to the end of the line, or, in an interpolation
  /// ([interpolation]), up to and past the `}` that closes it.
  void code({bool interpolation = false}) {
    var depth = 0;
    while (at < source.length) {
      final c = source[at];
      if (c == "'" || c == '"') {
        _string(raw: false);
      } else if (c == 'r' &&
          at + 1 < source.length &&
          (source[at + 1] == "'" || source[at + 1] == '"')) {
        at++;
        _string(raw: true);
      } else if (interpolation && c == '}' && depth == 0) {
        at++;
        return;
      } else {
        if (interpolation && c == '{') {
          depth++;
        } else if (interpolation && c == '}') {
          depth--;
        }
        out.write(c);
        at++;
      }
    }
  }

  /// A string literal whose opening quote is at [at]; leaves [at] after
  /// its closing quote, or at the end of an unterminated one.
  void _string({required bool raw}) {
    final quote = source[at];
    final close = source.startsWith('$quote$quote$quote', at)
        ? '$quote$quote$quote'
        : quote;
    at += close.length;
    out.write("''");
    while (at < source.length) {
      if (source.startsWith(close, at)) {
        at += close.length;
        return;
      }
      final c = source[at];
      final name = !raw && c == r'$'
          ? _simpleInterpolation.matchAsPrefix(source, at + 1)
          : null;
      if (!raw && c == r'\') {
        at += 2;
      } else if (!raw && source.startsWith(r'${', at)) {
        at += 2;
        out.write(' ');
        code(interpolation: true);
        out.write(' ');
      } else if (name != null) {
        out.write(' ${name[0]} ');
        at = name.end;
      } else {
        at++;
      }
    }
  }
}

/// The identifier after the `$` of an interpolation without braces.
final RegExp _simpleInterpolation = RegExp(r'[A-Za-z_][A-Za-z0-9_]*');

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
/// [before], `+ <line>` for a line only in [after], in the order of their
/// keys ([surfaceKey], as [compareSurfaceLines] sorts them), and for one
/// key the removed line before the line that replaces it.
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
    final byKey = compareSurfaceLines(surfaceKey(a.$1), surfaceKey(b.$1));
    if (byKey != 0) {
      return byKey;
    }
    if (a.$2 != b.$2) {
      return a.$2 == '-' ? -1 : 1;
    }
    return a.$1.compareTo(b.$1);
  });
  return [for (final (line, sign) in changes) '$sign $line'];
}

/// The order of the lines of a surface: by their text, except that the
/// index of a positional parameter sorts by number (`f(2)` before `f(10)`).
int compareSurfaceLines(String a, String b) {
  final bySortKey = _sortable(a).compareTo(_sortable(b));
  return bySortKey != 0 ? bySortKey : a.compareTo(b);
}

/// The key of a positional parameter's line, `<prefix> <name>(<index>)`.
final RegExp _parameterIndex = RegExp(r'^(\S+ \S*)\((\d+)\)(?= |$)');

/// [line] with the index of a positional parameter padded with zeros, so
/// that text order is number order.
String _sortable(String line) => line.replaceFirstMapped(
  _parameterIndex,
  (m) => '${m[1]}(${m[2]!.padLeft(9, '0')})',
);

class _Surface {
  _Surface(this.package, Iterable<LibraryElement> libraries) {
    for (final library in libraries) {
      for (final element in library.exportNamespace.definedNames2.values) {
        if (element.isPublic &&
            !_hidden(element) &&
            _foreignPackage(element) == null) {
          _exported.add(element);
        }
      }
    }
  }

  final String package;
  final Set<String> lines = {};

  /// What keeps the surface from being listed, besides what
  /// [surfaceProblems] finds in the lines.
  final List<String> problems = [];

  /// The declarations listed so far, by their exported name.
  final Map<String, Element> _declared = {};

  /// The declarations of this package that its top-level libraries export.
  final Set<Element> _exported = {};

  void addLibrary(String file, LibraryElement library) {
    final names = library.exportNamespace.definedNames2;
    for (final MapEntry(key: name, value: element) in names.entries) {
      if (name.startsWith('_') || _hidden(element)) {
        continue;
      }
      // The setter of a variable is listed with the variable.
      if (element is SetterElement && element.isOriginVariable) {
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
        // Legal Dart (two libraries of the package), but one name cannot
        // have two sets of lines.
        problems.add(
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

  /// Whether [element] is part of an API: exported by this package, or a
  /// public declaration of another package or of the SDK.
  bool _visible(Element element) =>
      _exported.contains(element) ||
      (element.isPublic && _foreignPackage(element) != null);

  void _declare(String name, Element element) {
    switch (element) {
      case InterfaceElement() || ExtensionElement() || TypeAliasElement():
        lines.add(_tagged('type $name ${_typeHeader(element)}', element));
        if (element is InstanceElement) {
          _members(name, element);
        }
      case TopLevelFunctionElement():
        _withParameters('top $name', 'function ${_shape(element)}', element);
      case GetterElement(isOriginVariable: true, :final variable):
        lines.add(_tagged('top $name ${_variable(variable)}', variable));
      case GetterElement():
        lines.add(
          _tagged('top $name getter -> ${_type(element.returnType)}', element),
        );
      case SetterElement():
        lines.add(_tagged('top $name setter ${_setterType(element)}', element));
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
        ..._classSupertypes(element),
      ],
      MixinElement() => [
        if (element.isBase) 'base',
        'mixin',
        ..._clauses(
          on: _public(element.superclassConstraints),
          implements: _public(element.interfaces),
        ),
      ],
      EnumElement() => ['enum', ..._classSupertypes(element)],
      ExtensionTypeElement() => [
        'extension type',
        '(${_type(element.representation.type)})',
        ..._clauses(implements: _public(element.interfaces, object: true)),
      ],
      ExtensionElement() => ['extension on ${_type(element.extendedType)}'],
      TypeAliasElement() => ['typedef ${_type(element.aliasedType)}'],
      _ => throw StateError('not a type: $element'),
    };
    return '$parameters${parameters.isEmpty ? '' : ' '}${header.join(' ')}'
        .trimLeft();
  }

  /// The `extends`, `with` and `implements` clauses of a class or enum,
  /// with each supertype this package does not export replaced by its own:
  /// the first exported superclass up the chain, the exported mixins of the
  /// superclasses passed over and of the class, in that order, and every
  /// other supertype as an interface.
  List<String> _classSupertypes(InterfaceElement element) {
    final passedOver = <List<InterfaceType>>[];
    final interfaces = <InterfaceType>[];
    var superclass = element.supertype;
    while (superclass != null &&
        !superclass.isDartCoreObject &&
        !_visible(superclass.element)) {
      passedOver.add(superclass.mixins);
      interfaces.addAll(superclass.interfaces);
      superclass = superclass.superclass;
    }
    final mixins = <InterfaceType>[];
    for (final level in [...passedOver.reversed, element.mixins]) {
      for (final mixin in level) {
        (_visible(mixin.element) ? mixins : interfaces).add(mixin);
      }
    }
    interfaces.addAll(element.interfaces);
    final extended =
        superclass == null ||
            superclass.isDartCoreObject ||
            (element is EnumElement && superclass.isDartCoreEnum)
        ? null
        : superclass;
    return _clauses(
      extended: extended,
      mixins: mixins,
      implements: _public(
        interfaces,
        besides: [
          ?extended,
          ...mixins,
          if (element is EnumElement) ?element.supertype,
        ],
      ),
    );
  }

  /// [types] with each one this package does not export replaced by its
  /// own supertypes (the `on` types of a mixin included), recursively;
  /// without repeats, the types in [besides] and `Object` (kept with
  /// [object], for an extension type that implements it).
  List<InterfaceType> _public(
    List<InterfaceType> types, {
    List<InterfaceType> besides = const [],
    bool object = false,
  }) {
    final seen = {for (final t in besides) _type(t)};
    final result = <InterfaceType>[];
    void add(InterfaceType type) {
      if (type.isDartCoreObject && !object) {
        return;
      }
      if (_visible(type.element)) {
        if (seen.add(_type(type))) {
          result.add(type);
        }
        return;
      }
      if (type.superclass case final superclass?) {
        add(superclass);
      }
      type.superclassConstraints.forEach(add);
      type.mixins.forEach(add);
      type.interfaces.forEach(add);
    }

    types.forEach(add);
    return result;
  }

  /// The constructors and members [owner] declares, and the members it
  /// gets from supertypes this package does not export (`class A with
  /// _Helpers`).
  void _members(String owner, InstanceElement element) {
    if (element is InterfaceElement && element is! EnumElement) {
      for (final constructor in element.constructors) {
        if (!_listed(constructor)) {
          continue;
        }
        final kind = [
          if (constructor.isConst) 'const',
          constructor.isFactory ? 'factory' : 'generative',
        ].join(' ');
        final key = 'ctor $owner.${constructor.name}';
        lines.add(_tagged('$key $kind', constructor));
        _parameterLines(key, constructor.formalParameters);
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
    final getters = <String, ExecutableElement>{};
    final setters = <String, ExecutableElement>{};
    if (element is InterfaceElement) {
      final listedAbove = _listedOnExportedSupertypes(element);
      for (final member in element.interfaceMembers.values) {
        switch (member) {
          case GetterElement(:final name?):
            getters[name] = member;
          case SetterElement(:final name?):
            setters[name] = member;
        }
        final from = member.enclosingElement;
        if (from is InstanceElement &&
            from != element &&
            !_visible(from) &&
            _foreignPackage(from) == null &&
            !listedAbove.contains(member.baseElement)) {
          executables.add(member);
        }
      }
    }

    /// Whether the interface of [element] has [variable]'s getter, and its
    /// setter when it has one (no setter otherwise): none overridden.
    bool whole(PropertyInducingElement variable) {
      bool fromVariable(ExecutableElement? accessor) =>
          accessor is PropertyAccessorElement &&
          accessor.isOriginVariable &&
          accessor.variable.baseElement == variable.baseElement;
      final setter = setters[variable.name];
      return fromVariable(getters[variable.name]) &&
          (variable.setter == null ? setter == null : fromVariable(setter));
    }

    for (final member in executables) {
      if (!_listed(member)) {
        continue;
      }
      if (member is PropertyAccessorElement && member.isOriginVariable) {
        final variable = member.variable;
        if (variable.enclosingElement == element) {
          // A declared field, listed above.
          continue;
        }
        if (whole(variable)) {
          // A field of a supertype, listed as a field here.
          if (member is GetterElement && _listed(variable)) {
            lines.add(
              _tagged(
                'member $owner.${variable.name} field ${_variable(variable)}',
                variable,
              ),
            );
          }
          continue;
        }
        // The type overrides the getter or the setter of the field: the
        // other one is listed as a getter or setter of its own.
      }
      _member(owner, member);
    }
  }

  /// The members (their declarations) that the exported supertypes of
  /// [element] in this package have, each listed under that supertype or
  /// one of its own: not listed again under [element].
  Set<Element> _listedOnExportedSupertypes(InterfaceElement element) => {
    for (final supertype in element.allSupertypes)
      if (_exported.contains(supertype.element))
        for (final member in supertype.element.interfaceMembers.values)
          member.baseElement,
  };

  /// The line of a getter, setter, method or operator of [owner], and those
  /// of the parameters of a method or operator.
  void _member(String owner, ExecutableElement member) {
    final modifiers = [
      if (member.isStatic) 'static',
      if (member.isAbstract) 'abstract',
    ];
    switch (member) {
      case GetterElement():
        final rest = [...modifiers, 'getter', '-> ${_type(member.returnType)}'];
        lines.add(
          _tagged('member $owner.${member.name} ${rest.join(' ')}', member),
        );
      case SetterElement():
        final rest = [...modifiers, 'setter', _setterType(member)];
        lines.add(
          _tagged('member $owner.${member.name}= ${rest.join(' ')}', member),
        );
      default:
        final name = member.name!;
        final kind = _isOperator(name) ? 'operator' : 'method';
        _withParameters(
          'member $owner.$name',
          [...modifiers, kind, _shape(member)].join(' '),
          member,
        );
    }
  }

  /// `<key> <rest>` for [element], then a line for each of its parameters.
  void _withParameters(String key, String rest, ExecutableElement element) {
    lines.add(_tagged('$key $rest', element));
    _parameterLines(key, element.formalParameters);
  }

  /// `<key>(0) required int`, `<key>(name:) optional String = 'x'`: a line
  /// for each of [parameters].
  void _parameterLines(String key, List<FormalParameterElement> parameters) {
    var index = 0;
    for (final p in parameters) {
      final id = p.isNamed ? '${p.name}:' : '${index++}';
      final line = [
        '$key($id)',
        p.isRequiredPositional || p.isRequiredNamed ? 'required' : 'optional',
        if (p.isCovariant) 'covariant',
        _type(p.type),
        if (p.hasDefaultValue && p.defaultValueCode != null)
          '= ${_oneLine(p.defaultValueCode!)}',
      ].join(' ');
      lines.add(_tagged(line, p));
    }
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

/// `extends A with B, C on D implements E, F`, each clause when it has a
/// type. The `on` and `implements` types are sorted by name, since their
/// order is not part of the API; the `with` types stay in declaration
/// order, which is (it decides which mixin's member wins).
List<String> _clauses({
  InterfaceType? extended,
  List<InterfaceType> mixins = const [],
  List<InterfaceType> on = const [],
  List<InterfaceType> implements = const [],
}) => [
  if (extended != null) 'extends ${_type(extended)}',
  if (mixins.isNotEmpty) 'with ${_types(mixins)}',
  if (on.isNotEmpty) 'on ${_sorted(on)}',
  if (implements.isNotEmpty) 'implements ${_sorted(implements)}',
];

/// [types] sorted by name, for a clause whose order is not part of the API.
String _sorted(List<DartType> types) =>
    (types.map(_type).toList()..sort()).join(', ');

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

/// `<type parameters> -> <return type>` of a function, method or operator;
/// its parameters have lines of their own.
String _shape(ExecutableElement element) {
  final parameters = _typeParameters(element.typeParameters);
  return '$parameters${parameters.isEmpty ? '' : ' '}'
      '-> ${_type(element.returnType)}';
}

/// The type of the value of a setter, after `covariant` for a covariant
/// one.
String _setterType(SetterElement setter) {
  final value = setter.formalParameters.single;
  return '${value.isCovariant ? 'covariant ' : ''}${_type(value.type)}';
}

/// `const int`, `final T`, `late final T`, `late T` or `var T`, after
/// `static` for a static field.
String _variable(PropertyInducingElement variable) {
  final kind = variable.isConst
      ? 'const'
      : variable.isLate
      ? (variable.isFinal ? 'late final' : 'late')
      : (variable.isFinal ? 'final' : 'var');
  final static = variable is FieldElement && variable.isStatic ? 'static ' : '';
  return '$static$kind ${_type(variable.type)}';
}

/// The source [code] of a default value on one line: each line break, with
/// the spaces around it, becomes one space.
String _oneLine(String code) => code.replaceAll(RegExp(r'\s*[\r\n]\s*'), ' ');

String _type(DartType type) => type.getDisplayString();

String _types(List<DartType> types) => types.map(_type).join(', ');

bool _isOperator(String name) => !RegExp(r'^[A-Za-z_$]').hasMatch(name);
