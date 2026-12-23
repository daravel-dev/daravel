/// Whether a model query is making models of the rows it read. Nothing else
/// holds those, so a model may keep the lists and maps in them; from any
/// other row `Model.hydrateFrom` takes copies.
bool makingModelsOfQueryRows = false;
