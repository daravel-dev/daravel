/// The parts of a column name as the grammar writes it: without a JSON
/// path (`meta->a.b` is `meta`), split at `.` (`app.posts.id` is
/// `[app, posts, id]`), each part trimmed. The last part is the column.
List<String> columnNameParts(String name) {
  final arrow = name.indexOf('->');
  final column = arrow < 0 ? name : name.substring(0, arrow);
  return [for (final part in column.split('.')) part.trim()];
}
