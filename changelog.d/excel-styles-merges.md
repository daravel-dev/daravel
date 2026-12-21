### Added

- `daravel_excel`: `WithStyles` styles XLSX cells by row, column, cell or range with a `CellStyle` (bold, italic, underline, font size, name and colour, solid fill, border, alignment, wrapping, number format), as Laravel Excel's `WithStyles`; equal styles share one cell format (#711).
- `daravel_excel`: `WithMergeCells` merges ranges of an XLSX sheet, as `$sheet->mergeCells()` in Laravel Excel; overlapping ranges are refused (#711).
- `daravel_excel`: a bad style key, colour, font size or font name (1 to 31 characters) or merge range throws before the first byte of the export is written; a bad merge range is a `FormatException` (#711).

### Upgrade notes

- `CellStyle`, `BorderStyle`, `HorizontalAlignment`, `VerticalAlignment`, `WithStyles` and `WithMergeCells` are new public names of `package:daravel_excel/daravel_excel.dart`: a file that imports it and another library with one of those names has to `hide` one of the two (#711).
