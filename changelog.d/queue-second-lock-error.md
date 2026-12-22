### Fixed

- An error of the lock store while a unique job was pushed, or while `WithoutOverlapping` took its lock, could leave a key of that lock behind, and later pushes of that job were skipped. The key of the previous release, taken first, stayed for up to an hour, and Laravel's key, when the store had taken it and only its answer was lost, for `uniqueFor` (a year when it is not set). A job without overlapping was released or dropped until `expiresAfter`. Both keys are now given back.
