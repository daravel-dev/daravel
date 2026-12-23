/// The row a model query is making a model of. Nothing else holds it, so
/// the model may keep the lists and maps in it; from any other row
/// `Model.hydrateFrom` takes copies of them.
Map<String, Object?>? queryRow;
