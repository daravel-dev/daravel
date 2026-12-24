### Fixed

- Excel: one row of an `.xlsx` sheet is read up to 256 MiB of XML (`XlsxReader.maxPartBytes`), as the shared strings are, and a larger one is a `ZipFormatException`. That counts all that the reader holds at once: the text of a cell, the cells of a row, an attribute, a comment. A sheet may still have any size.
- Excel: the time to read a very long attribute, comment or text of an `.xlsx` grows with its length, no longer with the square of it, and a row with one cell in a far column is read faster.
- Excel: only the rows in the `<sheetData>` of an `.xlsx` sheet are read. Cells and text that are in no row are ignored, and so is a `<row>` elsewhere, such as in the anchor of a form control.
- Excel: an `.xlsx` with what no spreadsheet program writes is a `ZipFormatException`: a document type declaration (`<!DOCTYPE`, which Office Open XML does not allow), more than 1,024 attributes in a tag, an XML declaration with `?>` within quotes, rows inside a row that never ends, two sheets that are the same part, entries of the ZIP that overlap.
- Excel: `daravel_excel` needs `xml` 7.2.0 or later, which reads a text with many `&` in a time that grows with its length.
