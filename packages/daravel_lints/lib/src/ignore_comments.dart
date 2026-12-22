import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/token.dart';
import 'package:analyzer/dart/ast/visitor.dart';

/// The `daravel-lint-ignore:` comments of one parsed [source], for
/// `lintSource` and each pass of `fixSource` (a pass that edits the source
/// reads the comments of the edited source again).
///
/// Not exported by `package:daravel_lints`: the package's tests reach it
/// here.
final class IgnoreComments {
  /// The comments of [source], which [unit] was parsed from.
  IgnoreComments(this.source, this.unit);

  /// The text [unit] was parsed from.
  final String source;

  /// The parsed [source].
  final CompilationUnit unit;

  late final List<String> _lines = source.split('\n');

  /// Read from the unit by the first finding that the comments on its own
  /// line and on the line above do not silence.
  late final StatementHolders _holders = StatementHolders(unit);

  /// Whether a comment above the statement or declaration silences a rule
  /// there: the same for every finding the statement holds, so it is
  /// worked out once, however many comments stand above it.
  final Map<(AstNode, String), bool> _above = {};

  int _lineOf(int offset) => unit.lineInfo.getLocation(offset).lineNumber;

  /// Whether a `daravel-lint-ignore:` comment that names [rule] silences
  /// the finding at [offset]: one on the finding's own line or on the line
  /// above it (anywhere on that line), or a comment of its own line
  /// directly above the statement or declaration that holds the finding
  /// ([StatementHolders.of]). A declaration starts at its doc comment, at
  /// its first annotation and at its first token after them; the comment
  /// counts above each of the three.
  bool silences(int offset, String rule) {
    final ignore = RegExp(
      'daravel-lint-ignore:[^\\n]*\\b${RegExp.escape(rule)}\\b',
    );
    // Lines count from 1 and [_lines] from 0: `line - 1` is the line itself,
    // `line - 2` the one above it.
    bool mentions(int index) =>
        index >= 0 && index < _lines.length && ignore.hasMatch(_lines[index]);
    final line = _lineOf(offset);
    if (mentions(line - 1) || mentions(line - 2)) {
      return true;
    }
    final holder = _holders.of(offset);
    if (holder == null) {
      return false;
    }
    return _above[(holder, rule)] ??= <Token>[
      holder.beginToken,
      if (holder is AnnotatedNode) ...[
        ?holder.documentationComment?.beginToken,
        ?holder.metadata.beginToken,
        holder.firstTokenAfterCommentAndMetadata,
      ],
    ].any((start) => _isAbove(start, ignore));
  }

  /// Whether the line directly above [start] is a comment that begins with
  /// a match of [ignore] and silences what starts there: a `//` comment
  /// (not a `///` doc comment, not a block comment) with nothing but white
  /// space before it on its line. So a line that only holds the text does
  /// not count (a string, a doc comment that names the syntax, code that
  /// is commented out), nor does a comment at the end of the statement
  /// before, which is where `dart format` puts a trailing comment of a
  /// statement it splits.
  ///
  /// The comments between two tokens hang on the second one; [start] is
  /// that token, or the doc comment among them.
  bool _isAbove(Token start, RegExp ignore) {
    final line = _lineOf(start.offset);
    final Token? owner = start is CommentToken ? start.parent : start;
    for (
      Token? comment = owner?.precedingComments;
      comment != null && comment.offset < start.offset;
      comment = comment.next
    ) {
      final text = comment.lexeme;
      final commentLine = _lineOf(comment.offset);
      // After its two slashes and white space the comment is the marker, so
      // a third slash or other words before it do not match.
      if (commentLine == line - 1 &&
          text.startsWith('//') &&
          ignore.matchAsPrefix(text.substring(2).trimLeft()) != null &&
          source
              .substring(
                unit.lineInfo.getOffsetOfLine(commentLine - 1),
                comment.offset,
              )
              .trim()
              .isEmpty) {
        return true;
      }
    }
    return false;
  }
}

/// The statements and declarations of a unit that hold its findings, read
/// in one pass over the unit, so that [of] costs the same however deep the
/// code at an offset is nested.
///
/// Not exported by `package:daravel_lints`: the package's tests reach it
/// here.
final class StatementHolders extends UnifyingAstVisitor<void> {
  /// The statements and declarations of [unit].
  StatementHolders(CompilationUnit unit) {
    // Without recursion: the visitor only notes the children of the node it
    // is given ([visitNode]), so a chain of calls, which is as deep as it
    // is long, takes no stack here.
    _pending.add(unit);
    while (_pending.isNotEmpty) {
      final node = _pending.removeLast();
      if (node is Statement ||
          node is ClassMember ||
          node is EnumConstantDeclaration ||
          node is CompilationUnitMember ||
          node is Directive) {
        _found.add((offset: node.offset, end: node.end, node: node));
      }
      node.visitChildren(this);
    }
    // Outer before inner: by offset, the longer first, and of two with the
    // same range the one read first, which is the parent.
    final order = [for (var i = 0; i < _found.length; i++) i]
      ..sort((a, b) {
        final byOffset = _found[a].offset.compareTo(_found[b].offset);
        if (byOffset != 0) {
          return byOffset;
        }
        final byEnd = _found[b].end.compareTo(_found[a].end);
        return byEnd != 0 ? byEnd : a.compareTo(b);
      });
    // The ranges nest, so the innermost one changes only where one starts
    // or ends: [_from] holds those offsets in order and [_innermost] the
    // innermost range from each of them on.
    final open = <({int offset, int end, AstNode node})>[];
    void close(int? upTo) {
      while (open.isNotEmpty && (upTo == null || open.last.end <= upTo)) {
        _from.add(open.removeLast().end);
        _innermost.add(open.isEmpty ? null : open.last.node);
      }
    }

    for (final index in order) {
      final range = _found[index];
      close(range.offset);
      open.add(range);
      _from.add(range.offset);
      _innermost.add(range.node);
    }
    close(null);
  }

  final List<AstNode> _pending = [];
  final List<({int offset, int end, AstNode node})> _found = [];
  final List<int> _from = [];
  final List<AstNode?> _innermost = [];

  /// Notes [node] for the pass of the constructor, which reads it later:
  /// the visitor does not go into it.
  @override
  void visitNode(AstNode node) => _pending.add(node);

  /// The statement that holds [offset]: the nearest one, so a statement in
  /// a closure's body before the statement the closure is passed in, and
  /// the `if` itself for its condition. An offset in no statement (a
  /// field's or a top-level variable's initializer, a default value, an
  /// annotation, an expression body) is held by its class member, enum
  /// constant, top-level declaration or directive. A block is not a
  /// statement here: a comment above a method does not reach the
  /// statements of its body, and nothing holds an offset that is in a
  /// block and in none of its statements.
  AstNode? of(int offset) {
    // The last start or end at or before the offset.
    var low = 0;
    var high = _from.length;
    while (low < high) {
      final middle = (low + high) ~/ 2;
      if (_from[middle] <= offset) {
        low = middle + 1;
      } else {
        high = middle;
      }
    }
    final innermost = low == 0 ? null : _innermost[low - 1];
    return innermost is Block ? null : innermost;
  }
}
