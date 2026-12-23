### Upgrade notes

- Breaking: an application with `withS3(disk: 'media')` and `FILESYSTEM_DISK=media` no longer boots while the key, the secret or the bucket is missing, or `AWS_VISIBILITY` is not `private` or `public`. That held for the name `s3` only; with another one the error came at the first use of the disk. Set the `AWS_*` values, or another `FILESYSTEM_DISK` where the bucket is not used.
