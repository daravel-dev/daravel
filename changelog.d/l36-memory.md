### Changed

- The server, `queue:work`, `schedule:work` and `horizon` have glibc on Linux give the memory of large buffers back to the system once it is free. After clients had sent and fetched files of 30 MB a server held 400 to 450 MB, and holds 90 to 190 now, for the same processor time (uploads of 300 KB take about a tenth more). What `MALLOC_ARENA_MAX`, `MALLOC_MMAP_THRESHOLD_`, `MALLOC_TRIM_THRESHOLD_` or `GLIBC_TUNABLES` say in the environment of the process still holds, and `MEMORY_GIVE_BACK=false` leaves glibc as it is.
