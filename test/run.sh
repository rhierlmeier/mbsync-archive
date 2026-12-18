#!/bin/bash
# End-to-end test against a throw-away Dovecot. Needs docker and python3.
#
#   test/run.sh <image>
#
# 1. restore: push a fixture Maildir (INBOX + two folders) to the server
# 2. mirror:  pull it back into an empty archive
# 3. mirror:  server-side delete, new message and flag change reach the archive
# 4. guard:   emptying the server INBOX must not empty the archive
# 5. hold:    a hold file pauses mirroring
# 6. loop:    metrics endpoint answers
set -euo pipefail

IMAGE="${1:?usage: test/run.sh <image>}"
DOVECOT_IMAGE="${DOVECOT_IMAGE:-dovecot/dovecot:latest-dev}"
WORK="$(mktemp -d)"
PORT=31143
USER_NAME=alice
PASS=secret

cleanup() {
  docker rm -f mbsync-archive-dovecot mbsync-archive-loop >/dev/null 2>&1 || true
  rm -rf "${WORK}"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; docker logs mbsync-archive-dovecot 2>&1 | tail -30 >&2 || true; exit 1; }
pass() { echo "ok - $*"; }

# --- server -----------------------------------------------------------------------
# The test talks plain IMAP on localhost; the image itself defaults to IMAPS.
mkdir -p "${WORK}/conf"
cat > "${WORK}/conf/test.conf" <<'EOF'
auth_allow_cleartext = yes
EOF
docker run -d --name mbsync-archive-dovecot --network host \
  --cap-add SYS_CHROOT \
  -e USER_PASSWORD="${PASS}" \
  -v "${WORK}/conf/test.conf:/etc/dovecot/conf.d/99-test.conf:ro" \
  "${DOVECOT_IMAGE}" >/dev/null
for _ in $(seq 1 30); do
  python3 - "${PORT}" <<'EOF' && break || sleep 1
import imaplib, sys
imaplib.IMAP4("127.0.0.1", int(sys.argv[1])).logout()
EOF
done

imap() {  # imap <python statements using `m`>
  python3 - "${PORT}" "${USER_NAME}" "${PASS}" "$1" <<'EOF'
import imaplib, sys
m = imaplib.IMAP4("127.0.0.1", int(sys.argv[1]))
m.login(sys.argv[2], sys.argv[3])
exec(sys.argv[4])
m.logout()
EOF
}

# --- fixture ----------------------------------------------------------------------
msg() {  # msg <dir> <name> <subject> <flags>
  mkdir -p "$1/cur" "$1/new" "$1/tmp"
  printf 'From: a@example.org\r\nTo: %s@example.org\r\nSubject: %s\r\nMessage-ID: <%s@test>\r\nDate: Thu, 17 Dec 2026 10:00:00 +0000\r\n\r\nbody of %s\r\n' \
    "${USER_NAME}" "$3" "$2" "$3" > "$1/cur/$2:2,$4"
}
F="${WORK}/fixture"
for i in 1 2 3; do msg "${F}" "inbox${i}" "inbox ${i}" S; done
msg "${F}/.Sent" sent1 "sent 1" S
msg "${F}/.Archive.2026" arch1 "archived 1" FS
chmod -R a+rwX "${F}"

A="${WORK}/archive"; mkdir -p "${A}" "${WORK}/metrics"; chmod 0777 "${A}" "${WORK}/metrics"
printf '# test account\n%s %s\n' "${USER_NAME}" "${PASS}" > "${WORK}/accounts"
chmod 0644 "${WORK}/accounts"

run() {  # run <archive args...>
  docker run --rm --network host --user "$(id -u):$(id -g)" \
    -e IMAP_HOST=127.0.0.1 -e IMAP_PORT="${PORT}" -e IMAP_TLS=None \
    -e ARCHIVE_MAX_EXPUNGE_MIN=1 \
    -v "${WORK}/accounts:/run/secrets/archive/accounts:ro" \
    -v "${A}:/archive" -v "${F}:/fixture" -v "${WORK}/metrics:/tmp/metrics" \
    "${IMAGE}" archive "$@"
}
count() { find "${A}/${USER_NAME}" -type f \( -path '*/cur/*' -o -path '*/new/*' \) | wc -l; }

# --- 1. restore -------------------------------------------------------------------
run restore "${USER_NAME}" /fixture
n="$(imap '
import re
total = 0
for line in m.list()[1]:
    name = re.match(rb"\(.*?\) (?:\"(?:.)\"|NIL) (.*)", line).group(1).decode().strip("\"")
    typ, d = m.select("\"%s\"" % name, readonly=True)
    if typ == "OK": total += int(d[0])
print(total)
' || true)"
[ "${n}" = 5 ] || fail "restore: expected 5 messages on the server, got '${n}'"
pass "restore uploaded 5 messages into 3 folders"

# --- 2. mirror --------------------------------------------------------------------
run once
[ "$(count)" = 5 ] || fail "mirror: expected 5 archived messages, got $(count)"
[ -d "${A}/${USER_NAME}/.Sent/cur" ] && [ -d "${A}/${USER_NAME}/.Archive.2026/cur" ] \
  || fail "mirror: Maildir++ folders missing: $(ls -a "${A}/${USER_NAME}")"
ls "${A}/${USER_NAME}/.Archive.2026/cur/" | grep -q ':2,FS$' || fail "mirror: flags of archived message lost"
grep -q 'mbsync_archive_messages{user="alice"} 5' "${WORK}/metrics/metrics" || fail "mirror: metrics wrong: $(cat "${WORK}/metrics/metrics")"
pass "mirror pulled 5 messages in Maildir++ layout with flags"

run once
[ "$(count)" = 5 ] || fail "second mirror run changed the count to $(count) (duplicates?)"
pass "second run is idempotent"

# --- 3. changes -------------------------------------------------------------------
imap '
m.select("INBOX")
m.store("1", "+FLAGS", "\\Deleted"); m.expunge()
m.store("1", "+FLAGS", "\\Flagged")
m.append("INBOX", None, None, b"From: b@example.org\r\nSubject: new\r\nMessage-ID: <new@test>\r\n\r\nnew\r\n")
'
run once
[ "$(count)" = 5 ] || fail "changes: expected 5 messages (1 deleted, 1 new), got $(count)"
ls "${A}/${USER_NAME}/cur/" "${A}/${USER_NAME}/new/" | grep -q ':2,FS$' || fail "changes: flag change not mirrored"
[ -z "$(grep -rl 'Subject: inbox 1' "${A}/${USER_NAME}/cur" "${A}/${USER_NAME}/new" || true)" ] || fail "changes: deleted message still archived"
grep -rqs 'Subject: new' "${A}/${USER_NAME}/cur" "${A}/${USER_NAME}/new" || fail "changes: new message missing"
pass "deletion, new message and flag change mirrored"

# --- 4. guard ---------------------------------------------------------------------
# INBOX holds 3 of 5 archived messages: expunging them exceeds 50 %.
imap '
m.select("INBOX")
m.store("1:*", "+FLAGS", "\\Deleted"); m.expunge()
'
if run once; then fail "guard: run should have failed"; fi
[ "$(count)" = 5 ] || fail "guard: archive changed to $(count) messages"
grep -q 'mbsync_archive_guard_tripped{user="alice"} 1' "${WORK}/metrics/metrics" || fail "guard: metric not set"
grep -q 'mbsync_archive_runs_total{user="alice",result="error"} 1' "${WORK}/metrics/metrics" || fail "guard: error not counted"
pass "guard kept the archive when the server INBOX was emptied"

# --- 5. hold ----------------------------------------------------------------------
touch "${A}/.hold"
run once
grep -q '^mbsync_archive_on_hold 1' "${WORK}/metrics/metrics" || fail "hold: metric not set"
rm -f "${A}/.hold"
pass "hold file pauses mirroring"

# --- 6. loop + metrics endpoint ---------------------------------------------------
docker run -d --name mbsync-archive-loop --network host --user "$(id -u):$(id -g)" \
  -e IMAP_HOST=127.0.0.1 -e IMAP_PORT="${PORT}" -e IMAP_TLS=None \
  -e ARCHIVE_INITIAL_DELAY=3600 -e METRICS_PORT=19102 \
  -v "${WORK}/accounts:/run/secrets/archive/accounts:ro" -v "${A}:/archive" \
  "${IMAGE}" >/dev/null
for _ in $(seq 1 20); do
  body="$(curl -fsS http://127.0.0.1:19102/metrics 2>/dev/null || true)"
  [ -n "${body}" ] && break; sleep 0.5
done
printf '%s\n' "${body}" | grep -q '^mbsync_archive_last_success_timestamp_seconds{user="alice"} [0-9]' \
  || fail "loop: metrics endpoint: ${body}"
pass "metrics endpoint serves the counters"

echo "all tests passed"
