### Changed

- Collection `pluck` splits a dotted path once per call. Both `pluck` and `dataGet` avoid a second map lookup for non-null values.
