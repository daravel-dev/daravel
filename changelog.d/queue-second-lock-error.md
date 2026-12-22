### Fixed

- An error of the lock store while a unique job was pushed, or while `WithoutOverlapping` took its lock, could leave the key of that lock behind when the store had taken it and only its answer was lost. Later pushes of that unique job were skipped for `uniqueFor` (a year when it is not set), and a job without overlapping was released or dropped until `expiresAfter`. The key is now given back.
