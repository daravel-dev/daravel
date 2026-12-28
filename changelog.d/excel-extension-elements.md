### Upgrade notes

- `XlsxReader`, `Excel.import` and `Excel.toArray` throw a `ZipFormatException` for a sheet in which an element of an extension is not closed, since rows after it would be missing, and for a part of a workbook that gives the namespace of its elements more than 64 prefixes.

### Fixed

- `XlsxReader` told the elements of an `.xlsx` apart by their name without its namespace, so one of an extension was taken for one of the workbook. Excel 2013 and later write `<x15:workbookPr>` as a rule, and a workbook that counts its days from 1904 was then read as one of the 1900 system: its dates were four years and a day early. 1.35.0 and the releases before it have this fault too. Sheets, relationships, shared strings, rows and cells of an extension are now left out as well, and so are attributes with a prefix. Elements without a namespace, as some programs write them, are read as before (#949).
- `XlsxReader` added how an inline text is spoken, such as the furigana of a Japanese name, to the text of its cell. It is left out, as in a shared string.
