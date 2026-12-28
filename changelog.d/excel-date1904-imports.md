### Added

- `Excel.date1904(source)` in `daravel_excel` says whether a workbook counts its days from 1904, for rows that are used outside an import, such as those of `Excel.toArray` (#949).

### Upgrade notes

- `ExcelDate.toDateTime` and `ExcelDate.fromDateTime` without `date1904:` use the date system of the workbook within an import. An import that already adds the 1,462 days of a 1904 workbook itself must stop doing so, or pass `date1904: false`. `Excel.date1904` is new.

### Fixed

- An import of a workbook that counts its days from 1904 (an option of Excel for Mac) gets the right dates from `ExcelDate.toDateTime(value)`, as in Laravel Excel: they were four years and a day early, without an error. This holds for `.xlsx` and `.xls`, for models, collections, rows and rules, and for imports that run at the same time. An explicit `date1904:` still wins, and an export still writes the 1900 system (#949).
- `XlsxReader` takes `date1904="TRUE"` in an `.xlsx`, and a number other than `0`, for the 1904 date system, as PhpSpreadsheet does (#949).
