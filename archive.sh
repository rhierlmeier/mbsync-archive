#!/bin/bash
# mbsync-archive: mirror IMAP accounts into Dovecot-compatible Maildir++
# folders, one directory per account, and push them back for a restore.
#
#   archive loop                 mirror every ARCHIVE_INTERVAL seconds (default)
#   archive once                 mirror once, exit non-zero if any account failed
#   archive restore <user> [dir] upload a Maildir to <user> on the IMAP server
#                                (the Maildir must be writable, mbsync records
#                                UIDs in it)
#
# Mirroring is pull-only: the IMAP server is never modified. Messages and
# empty folders that disappear on the server are removed from the archive,
# so the archive is a mirror, not an ever-growing store. History is the job
# of whatever backs up ARCHIVE_ROOT (e.g. restic snapshots).
#
# Safety net against mirroring an empty or rebuilt server: each run first
# syncs without expunging, so messages gone on the server are only flagged
# T (trashed) in the archive. If more than ARCHIVE_MAX_EXPUNGE_PERCENT of
# the archived messages (and more than ARCHIVE_MAX_EXPUNGE_MIN) are flagged,
# the expunge is skipped and mbsync_archive_guard_tripped is set to 1. The
# files stay until the cause is cleared. (mbsync --dry-run would be the
# obvious tool, but it aborts as soon as a server folder is missing locally.)
#
# Configuration (environment):
#   IMAP_HOST                    required; must match the server certificate
#   IMAP_PORT                    993
#   IMAP_TLS                     IMAPS | STARTTLS | None
#   IMAP_CA_FILE                 optional CA bundle for a private CA
#   ACCOUNTS_FILE                /run/secrets/archive/accounts
#                                one "<user> <password>" per line, # comments
#   ARCHIVE_ROOT                 /archive
#   ARCHIVE_INTERVAL             3600 seconds between runs (loop mode)
#   ARCHIVE_INITIAL_DELAY        60 seconds before the first run (loop mode)
#   ARCHIVE_MAX_EXPUNGE_PERCENT  50
#   ARCHIVE_MAX_EXPUNGE_MIN      20
#   METRICS_PORT                 9102; 0 disables the HTTP endpoint
#   METRICS_DIR                  /tmp/metrics (served as /metrics)
#   STATE_DIR                    ARCHIVE_ROOT/.mbsync-state (must persist)
#   HOLD_FILE                    ARCHIVE_ROOT/.hold; while it exists, mirroring
#                                is paused (e.g. after restoring the archive,
#                                until the mail is pushed back to the server)
set -euo pipefail

IMAP_PORT="${IMAP_PORT:-993}"
IMAP_TLS="${IMAP_TLS:-IMAPS}"
IMAP_CA_FILE="${IMAP_CA_FILE:-}"
ACCOUNTS_FILE="${ACCOUNTS_FILE:-/run/secrets/archive/accounts}"
ARCHIVE_ROOT="${ARCHIVE_ROOT:-/archive}"
ARCHIVE_INTERVAL="${ARCHIVE_INTERVAL:-3600}"
ARCHIVE_INITIAL_DELAY="${ARCHIVE_INITIAL_DELAY:-60}"
ARCHIVE_MAX_EXPUNGE_PERCENT="${ARCHIVE_MAX_EXPUNGE_PERCENT:-50}"
ARCHIVE_MAX_EXPUNGE_MIN="${ARCHIVE_MAX_EXPUNGE_MIN:-20}"
METRICS_PORT="${METRICS_PORT:-9102}"
METRICS_DIR="${METRICS_DIR:-/tmp/metrics}"
WORK_DIR="${WORK_DIR:-/tmp/mbsync-archive}"
# Sync state must survive restarts and live next to the mail: without it
# mbsync downloads everything again and the archive holds duplicates.
STATE_DIR="${STATE_DIR:-${ARCHIVE_ROOT}/.mbsync-state}"
HOLD_FILE="${HOLD_FILE:-${ARCHIVE_ROOT}/.hold}"
START_TIME="$(date +%s)"

log()  { echo "$(date -Is) INFO  $*"; }
warn() { echo "$(date -Is) WARN  $*" >&2; }
err()  { echo "$(date -Is) ERROR $*" >&2; }

: "${IMAP_HOST:?IMAP_HOST must be set}"
umask 077
mkdir -p "${WORK_DIR}" "${STATE_DIR}" "${METRICS_DIR}"

# --- accounts -----------------------------------------------------------------

# Prints "<user>" per configured account, in file order.
list_accounts() {
  [ -r "${ACCOUNTS_FILE}" ] || { err "accounts file ${ACCOUNTS_FILE} not readable"; return 1; }
  awk '!/^[[:space:]]*(#|$)/ {print $1}' "${ACCOUNTS_FILE}"
}

# Writes the password of <user> to <file>. Everything after the first run of
# whitespace is the password, so it may contain spaces but not leading ones.
write_password() {
  local user="$1" file="$2"
  awk -v u="${user}" '!/^[[:space:]]*(#|$)/ && $1 == u {
      sub(/^[[:space:]]*[^[:space:]]+[[:space:]]+/, ""); print; exit }' \
    "${ACCOUNTS_FILE}" > "${file}"
  [ -s "${file}" ] || { err "${user}: no password in ${ACCOUNTS_FILE}"; return 1; }
}

valid_user() {
  case "$1" in
    ""|.*|*/*|*[[:space:]]*) return 1 ;;
  esac
}

# --- mbsync configuration -------------------------------------------------------

# write_config <rcfile> <user> <maildir> <passfile> mark|pull|restore
write_config() {
  local rc="$1" user="$2" maildir="$3" pass="$4" mode="$5"
  {
    echo "IMAPAccount far"
    echo "Host ${IMAP_HOST}"
    echo "Port ${IMAP_PORT}"
    echo "User ${user}"
    echo "PassCmd \"cat ${pass}\""
    echo "TLSType ${IMAP_TLS}"
    [ -n "${IMAP_CA_FILE}" ] && echo "CertificateFile ${IMAP_CA_FILE}"
    echo "Timeout 120"
    echo
    echo "IMAPStore far"
    echo "Account far"
    echo
    # Maildir++ is the Dovecot layout: INBOX at the root, other folders as
    # dot-directories below it. mbsync rejects Path in this mode.
    echo "MaildirStore near"
    echo "Inbox ${maildir}"
    echo "SubFolders Maildir++"
    echo
    echo "Channel archive"
    echo "Far :far:"
    echo "Near :near:"
    echo "Patterns *"
    if [ "${mode}" = mark ] || [ "${mode}" = pull ]; then
      # Pull only: new messages, flag changes and deletions travel from the
      # server to the archive, never back. "mark" leaves deletions as T
      # flags for the guard; "pull" then expunges them and drops folders
      # that are gone and empty.
      echo "Sync Pull"
      echo "Create Near"
      if [ "${mode}" = pull ]; then
        echo "Remove Near"
        echo "Expunge Near"
      fi
      echo "CopyArrivalDate yes"
      echo "SyncState ${STATE_DIR}/${user}/"
    else
      # Restore: upload new messages and their flags, create missing
      # folders, never delete anything on the server. Separate, throw-away
      # state so the mirror's own state is not touched. "Create Both"
      # because servers come with folders (Drafts, Junk, Trash) the Maildir
      # may lack; mbsync aborts on a box it cannot open on either side, so
      # they are created as empty folders in the Maildir.
      echo "Sync PushNew PushFlags"
      echo "Create Both"
      echo "CopyArrivalDate yes"
      echo "SyncState ${WORK_DIR}/restore-${user}/"
    fi
  } > "${rc}"
}

# Number of archived messages (files in cur/ and new/ of all folders).
count_messages() {
  local maildir="$1"
  [ -d "${maildir}" ] || { echo 0; return; }
  find "${maildir}" -type f \( -path '*/cur/*' -o -path '*/new/*' \) | wc -l
}

archive_bytes() {
  local maildir="$1"
  [ -d "${maildir}" ] || { echo 0; return; }
  du -sb "${maildir}" | cut -f1
}

# --- metrics ----------------------------------------------------------------------

declare -A M_LAST_SUCCESS M_RUNS_OK M_RUNS_ERROR M_GUARD M_MESSAGES M_BYTES
M_ON_HOLD=0

metric_label() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }

write_metrics() {
  local tmp="${METRICS_DIR}/.metrics.tmp" u l
  {
    echo "# HELP mbsync_archive_last_success_timestamp_seconds End of the last successful mirror run (process start until the first one)."
    echo "# TYPE mbsync_archive_last_success_timestamp_seconds gauge"
    for u in "${!M_LAST_SUCCESS[@]}"; do l="$(metric_label "$u")"
      echo "mbsync_archive_last_success_timestamp_seconds{user=\"${l}\"} ${M_LAST_SUCCESS[$u]}"; done
    echo "# HELP mbsync_archive_runs_total Mirror runs by result."
    echo "# TYPE mbsync_archive_runs_total counter"
    for u in "${!M_RUNS_OK[@]}"; do l="$(metric_label "$u")"
      echo "mbsync_archive_runs_total{user=\"${l}\",result=\"ok\"} ${M_RUNS_OK[$u]}"
      echo "mbsync_archive_runs_total{user=\"${l}\",result=\"error\"} ${M_RUNS_ERROR[$u]}"; done
    echo "# HELP mbsync_archive_guard_tripped 1 if the last run was skipped because it would have expunged too much."
    echo "# TYPE mbsync_archive_guard_tripped gauge"
    for u in "${!M_GUARD[@]}"; do l="$(metric_label "$u")"
      echo "mbsync_archive_guard_tripped{user=\"${l}\"} ${M_GUARD[$u]}"; done
    echo "# HELP mbsync_archive_on_hold 1 while HOLD_FILE exists and mirroring is paused."
    echo "# TYPE mbsync_archive_on_hold gauge"
    echo "mbsync_archive_on_hold ${M_ON_HOLD}"
    echo "# HELP mbsync_archive_messages Messages in the archive after the last run."
    echo "# TYPE mbsync_archive_messages gauge"
    for u in "${!M_MESSAGES[@]}"; do l="$(metric_label "$u")"
      echo "mbsync_archive_messages{user=\"${l}\"} ${M_MESSAGES[$u]}"; done
    echo "# HELP mbsync_archive_bytes Size of the archive directory after the last run."
    echo "# TYPE mbsync_archive_bytes gauge"
    for u in "${!M_BYTES[@]}"; do l="$(metric_label "$u")"
      echo "mbsync_archive_bytes{user=\"${l}\"} ${M_BYTES[$u]}"; done
  } > "${tmp}"
  mv -f "${tmp}" "${METRICS_DIR}/metrics"
}

init_metrics() {
  local u
  while read -r u; do
    M_LAST_SUCCESS[$u]="${START_TIME}"
    M_RUNS_OK[$u]=0
    M_RUNS_ERROR[$u]=0
    M_GUARD[$u]=0
    M_MESSAGES[$u]="$(count_messages "${ARCHIVE_ROOT}/${u}")"
    M_BYTES[$u]="$(archive_bytes "${ARCHIVE_ROOT}/${u}")"
  done < <(list_accounts)
  write_metrics
}

start_metrics_server() {
  [ "${METRICS_PORT}" != 0 ] || return 0
  # busybox httpd serves METRICS_DIR; the file "metrics" has no extension,
  # so scrapers must accept text without a matching Content-Type.
  busybox-extras httpd -f -p "${METRICS_PORT}" -h "${METRICS_DIR}" &
  log "metrics on :${METRICS_PORT}/metrics"
}

# --- mirror -------------------------------------------------------------------------

# Messages flagged T (trashed) in the archive, i.e. what "Expunge Near"
# would delete. Maildir flags follow ":2," in the file name.
count_trashed() {
  local maildir="$1"
  find "${maildir}" -type f -path '*/cur/*' -name '*:2,*T*' | wc -l
}

mirror_account() {
  local user="$1" maildir="${ARCHIVE_ROOT}/$1" dir="${WORK_DIR}/$1"
  local rc="${dir}/mbsyncrc" rc_mark="${dir}/mbsyncrc-mark" pass="${dir}/pass"
  local before expunges limit
  valid_user "${user}" || { err "invalid account name '${user}'"; return 1; }
  mkdir -p "${dir}" "${maildir}" "${STATE_DIR}/${user}"
  write_password "${user}" "${pass}" || return 1
  write_config "${rc_mark}" "${user}" "${maildir}" "${pass}" mark
  write_config "${rc}" "${user}" "${maildir}" "${pass}" pull

  if ! mbsync -q -c "${rc_mark}" archive; then
    err "${user}: mbsync failed"
    return 1
  fi
  before="$(count_messages "${maildir}")"
  expunges="$(count_trashed "${maildir}")"
  limit=$(( before * ARCHIVE_MAX_EXPUNGE_PERCENT / 100 ))
  if [ "${expunges}" -gt "${ARCHIVE_MAX_EXPUNGE_MIN}" ] && [ "${expunges}" -gt "${limit}" ]; then
    err "${user}: would expunge ${expunges} of ${before} archived messages; skipped (guard)"
    M_GUARD[$user]=1
    return 1
  fi
  M_GUARD[$user]=0

  if ! mbsync -q -c "${rc}" archive; then
    err "${user}: mbsync failed"
    return 1
  fi
  M_MESSAGES[$user]="$(count_messages "${maildir}")"
  M_BYTES[$user]="$(archive_bytes "${maildir}")"
  log "${user}: ${M_MESSAGES[$user]} messages archived (expunged ${expunges})"
}

mirror_all() {
  local user failed=0
  if [ -e "${HOLD_FILE}" ]; then
    M_ON_HOLD=1
    write_metrics
    warn "${HOLD_FILE} exists, mirroring paused"
    return 0
  fi
  M_ON_HOLD=0
  while read -r user; do
    if mirror_account "${user}"; then
      M_LAST_SUCCESS[$user]="$(date +%s)"
      M_RUNS_OK[$user]=$(( ${M_RUNS_OK[$user]:-0} + 1 ))
    else
      M_RUNS_ERROR[$user]=$(( ${M_RUNS_ERROR[$user]:-0} + 1 ))
      failed=1
    fi
    rm -f "${WORK_DIR}/${user}/pass"
  done < <(list_accounts)
  write_metrics
  return "${failed}"
}

# --- restore -------------------------------------------------------------------------

restore_account() {
  local user="$1" maildir="${2:-${ARCHIVE_ROOT}/$1}" dir="${WORK_DIR}/restore-work-$1"
  local rc="${dir}/mbsyncrc" pass="${dir}/pass"
  valid_user "${user}" || { err "invalid account name '${user}'"; return 1; }
  [ -d "${maildir}/cur" ] || { err "${maildir} is not a Maildir (no cur/)"; return 1; }
  mkdir -p "${dir}" "${WORK_DIR}/restore-${user}"
  write_password "${user}" "${pass}"
  write_config "${rc}" "${user}" "${maildir}" "${pass}" restore
  log "${user}: uploading $(count_messages "${maildir}") messages from ${maildir}"
  mbsync -c "${rc}" archive
  rm -f "${pass}"
  log "${user}: restore finished"
}

# --- main ----------------------------------------------------------------------------

case "${1:-loop}" in
  loop)
    init_metrics
    start_metrics_server
    sleep "${ARCHIVE_INITIAL_DELAY}"
    while :; do
      mirror_all || warn "run finished with errors"
      sleep "${ARCHIVE_INTERVAL}"
    done
    ;;
  once)
    init_metrics
    mirror_all
    ;;
  restore)
    [ -n "${2:-}" ] || { err "usage: archive restore <user> [maildir]"; exit 64; }
    restore_account "$2" "${3:-}"
    ;;
  *)
    err "usage: archive loop | once | restore <user> [maildir]"
    exit 64
    ;;
esac
