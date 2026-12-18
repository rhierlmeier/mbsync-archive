# mbsync-archive

Container image that mirrors IMAP accounts into Dovecot-compatible Maildir++
folders with [mbsync (isync)](https://isync.sourceforge.io/), and pushes them
back to an IMAP server for a restore.

The idea: a mail server's own storage format (a database, a proprietary
layout) is hard to back up consistently and ties the backup to that server.
A Maildir mirror is plain files, one per message, that any backup tool can
snapshot and that Dovecot-based servers can read directly or `mbsync` /
`imapsync` can upload to any IMAP server.

## Behaviour

- **Pull only.** The IMAP server is never modified while mirroring.
- **Mirror, not append.** Messages and empty folders deleted on the server
  are removed from the archive. Keep history in the backup of the archive
  directory (for example restic snapshots).
- **Guard.** Each run first syncs without expunging, so messages gone on
  the server are only flagged `T` in the archive. If they exceed
  `ARCHIVE_MAX_EXPUNGE_PERCENT` of the archive (and
  `ARCHIVE_MAX_EXPUNGE_MIN` messages), the expunge is skipped and
  `mbsync_archive_guard_tripped` is set; the files stay. This protects
  against mirroring an empty or rebuilt server. (`mbsync --dry-run` cannot
  do this: it aborts when a server folder does not exist locally yet.)
- **Layout.** `ARCHIVE_ROOT/<user>/` is a Maildir++ (INBOX at the root,
  folders as `.Folder.Sub`). mbsync's sync state lives in
  `ARCHIVE_ROOT/.mbsync-state/` and must be kept with the mail.

## Usage

```
archive loop                    # default: mirror every ARCHIVE_INTERVAL seconds
archive once                    # mirror once, non-zero exit on any failure
archive restore <user> [dir]    # upload a Maildir (default ARCHIVE_ROOT/<user>)
```

`restore` needs a writable Maildir: mbsync records UIDs in it
(`.uidvalidity`, `,U=` in file names) even when it only uploads.

Accounts come from `ACCOUNTS_FILE` (default
`/run/secrets/archive/accounts`), one `<user> <password>` per line. Use
dedicated, read-only-in-spirit app passwords where the server supports them.

| Variable | Default | |
|---|---|---|
| `IMAP_HOST` | (required) | must match the server certificate |
| `IMAP_PORT` | `993` | |
| `IMAP_TLS` | `IMAPS` | `IMAPS`, `STARTTLS` or `None` |
| `IMAP_CA_FILE` | | CA bundle for a private CA |
| `ARCHIVE_ROOT` | `/archive` | |
| `ARCHIVE_INTERVAL` | `3600` | seconds between runs |
| `ARCHIVE_INITIAL_DELAY` | `60` | seconds before the first run |
| `ARCHIVE_MAX_EXPUNGE_PERCENT` | `50` | guard threshold |
| `ARCHIVE_MAX_EXPUNGE_MIN` | `20` | guard ignores fewer expunges |
| `METRICS_PORT` | `9102` | `0` disables the endpoint |

The image runs as UID 65532 by default; any UID that can write
`ARCHIVE_ROOT` works.

## Metrics

Served at `:METRICS_PORT/metrics` in Prometheus text format, without a
matching `Content-Type` header (busybox httpd). With Prometheus 3 set
`fallbackScrapeProtocol: PrometheusText0.0.4` on the scrape config.

| Metric | |
|---|---|
| `mbsync_archive_last_success_timestamp_seconds{user}` | process start until the first successful run |
| `mbsync_archive_runs_total{user,result}` | `ok` / `error` |
| `mbsync_archive_guard_tripped{user}` | 1 if the last run was skipped |
| `mbsync_archive_messages{user}` | messages in the archive |
| `mbsync_archive_bytes{user}` | size of the archive directory |

## Restore after a server rebuild

A rebuilt server hands out new UIDs, so the existing sync state no longer
matches. Push the archive with `archive restore <user>`, check the result,
then move the old `ARCHIVE_ROOT/<user>/` and `ARCHIVE_ROOT/.mbsync-state/<user>/`
aside and let the next mirror run pull a fresh copy.

While `ARCHIVE_ROOT/.hold` exists, mirroring is paused
(`mbsync_archive_on_hold 1`). Create it right after restoring the archive
from backup, before the rebuilt server is reachable, and remove it when the
restore is done.

## Tests

`test/run.sh <image>` runs an end-to-end test against a throw-away Dovecot
container (restore, mirror, deletions and flag changes, guard, metrics).
CI runs it before every push to `ghcr.io`.
