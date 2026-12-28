### Added

- `Excel.date1904(source)` in `daravel_excel` says whether a workbook counts its days from 1904, for rows that are used outside an import, such as those of `Excel.toArray` (#949).

### Upgrade notes

- Within an import of a workbook that counts its days from 1904, `ExcelDate.toDateTime` and `ExcelDate.fromDateTime` without `date1904:` now use the 1904 system. An import that adds the missing 1,462 days itself must stop doing so. Other imports, and jobs that an import dispatches, are not changed. `Excel.date1904` is new.
- Two cases were right before in such an import and now need `date1904: false`. The first is a date of another workbook that the import reads with `Excel.toArray`: write `ExcelDate.toDateTime(value, date1904: false)`, or pass `await Excel.date1904(other)` if that workbook may be of either system.
- The second is a number that the import makes of a date and then gives to an export or to an `XlsxWriter`: write `ExcelDate.fromDateTime(day, date1904: false)`, or give the `DateTime` itself. A number that the export makes while it runs, for example in its `map`, is right without it.

### Fixed

- An import of a workbook that counts its days from 1904 (an option of Excel for Mac) gets the right dates from `ExcelDate.toDateTime(value)`, as in Laravel Excel: they were four years and a day early, without an error. This holds for `.xlsx` and `.xls`, for models, collections, rows and rules, and for imports that run at the same time. An explicit `date1904:` still wins, and an export still writes the 1900 system (#949).
- `XlsxReader` takes `date1904="TRUE"` in an `.xlsx`, and a number other than `0`, for the 1904 date system, as PhpSpreadsheet does (#949).
