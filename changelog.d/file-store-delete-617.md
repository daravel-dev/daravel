### Fixed

- The `file` cache store on Windows: deleting an entry's file while another isolate or process had it open for a read failed for that moment (a sharing violation), and the store took it for "already gone". `forget` then answered true and left the entry, and the same happened to an expired entry removed on read and to a lock's file on release. Horizon's timeout mark, read by a poller while its worker removed it, stayed until it expired (#617). Such a delete is now tried again for up to five seconds, as the store's writes already were, and fails with the error after that.
