### Fixed

- Activity log: `with_('causer')` and `with_('subject')` load the models of the application that asks. A second application in the isolate (the next test, say) got the models of the first.
