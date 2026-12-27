### Added

- Logging: `LOG_CHANNEL` and `LOG_STACK` take every channel name of Laravel's `config/logging.php`, so its `.env.example` (`LOG_STACK=single`) boots as it is. `single` writes one file, `daravel.log` in `LOG_PATH`, as JSON lines and without rotation, `emergency` the same one, `stderr` and `errorlog` write every level to stderr. `slack`, `papertrail` and `syslog` do not exist in Daravel: beside another channel that writes they are left out, alone they become stderr, and one warning at boot says so. Such a name stopped the boot. `Log.channel` knows these names too.

### Upgrade notes

- `Log.channel('single')` and the other channel names of Laravel give a channel, where they threw a `ConfigException`. One that the application registered itself under such a name with `registerChannel` still wins.
