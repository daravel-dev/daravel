### Fixed

- Excel: a row of an import costs what its own cells cost, not the width of the sheet. With a heading in the last column, each row below it took room for 16,384 columns, also an empty one; and so did a row with one cell there. That holds for `ToModel`, `ToCollection`, `OnEachRow`, chunks, batch inserts, validation, `Excel.toArray` and `XlsxReader.rows`. What an application gets is the same: a map with a key for each column in their order, `null` where the row has no cell, which it may change.
- Excel: a CSV given as bytes is read a part at a time, as a file is, and no longer made into rows all at once.
- Excel: a CSV row of more than 268,435,456 characters, such as after a quote that is never closed in a very large file, is a `FormatException`. A workbook with more than 65,536 relationships is a `ZipFormatException`.
