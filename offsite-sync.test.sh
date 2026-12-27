#!/usr/bin/env bash
# Regression tests for offsite-sync.sh (offline). curl is a mock on PATH that records each request
# and replays canned responses. Proves: `contributor` creates the folder WITH all protections in
# the same request (never a bare folder fixed up later), keeping every overwritten version rather
# than the trash can's single copy; it re-protects an existing folder in place but refuses to move
# it, refuses a relative path (Syncthing would resolve it somewhere else), and refuses to guess when it cannot tell whether the folder exists; `verify` fails closed when
# any one protection is off; hostile device IDs / names / paths are refused before any request;
# the API key never appears on curl's command line; `lab-add` keeps the contributors already on
# the folder; and `lab-check` calls a contributor protected only when it is CONNECTED, its folder
# is live on its side, and Syncthing reports it is holding items the lab deleted. Live behaviour against real Syncthing (prune,
# overwrite twice, wipe, restore) was drilled separately; see README.md.
set -euo pipefail
IFS=$'\n\t'

here="$(cd "$(dirname "$0")" && pwd)"
SUT="$here/offsite-sync.sh"
pass=0; fail=0
ok()  { printf '  ok   - %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  FAIL - %s\n' "$1" >&2; fail=$((fail+1)); }
assert() { local d="$1"; shift; if "$@"; then ok "$d"; else bad "$d"; fi; }
refute() { local d="$1"; shift; if "$@"; then bad "$d"; else ok "$d"; fi; }

LAB="AAAAAAA-BBBBBBB-CCCCCCC-DDDDDDD-EEEEEEE-FFFFFFF-GGGGGGG-HHHHHHH"
NEW="2222222-3333333-4444444-5555555-6666666-7777777-AAAAAAA-BBBBBBB"
OLD="ZZZZZZZ-YYYYYYY-XXXXXXX-WWWWWWW-VVVVVVV-UUUUUUU-TTTTTTT-SSSSSSS"
TILDE='~'   # a literal tilde, as Syncthing stores it and as a user might quote it

TMPDIRS=()
cleanup() { if [ "${#TMPDIRS[@]}" -gt 0 ]; then rm -rf "${TMPDIRS[@]}"; fi; }
trap cleanup EXIT

make_env() {
  T="$(mktemp -d)"; TMPDIRS+=("$T"); CALLS="$T/curl.calls"; ARGV="$T/curl.argv"; : > "$CALLS"; : > "$ARGV"
  mkdir -p "$T/bin" "$T/copy"
  # Mock curl: logs "METHOD URL BODY" and its raw argv. A folder GET answers FOLDER_JSON, or the
  # literal 404 / 500 as that status; after a folder POST a 404 folder answers AFTER_JSON instead.
  cat > "$T/bin/curl" <<'CURL'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CURL_ARGV"
method=GET; out=/dev/null; body=""; url=""
while [ $# -gt 0 ]; do case "$1" in
  -X) method="$2"; shift 2 ;; -o) out="$2"; shift 2 ;; --data-binary) body="$2"; shift 2 ;;
  -H|-w) shift 2 ;; -*) shift ;; *) url="$1"; shift ;; esac; done
printf '%s %s %s\n' "$method" "$url" "$(printf '%s' "$body" | tr -d '\n')" >> "$CURL_CALLS"
code=200
case "$method $url" in
  "GET "*/rest/system/status) printf '{"myID": "%s"}' "$MY_ID" > "$out" ;;
  "POST "*/rest/config/folders) : > "$CURL_ARGV.created"; : > "$out" ;;
  "GET "*/rest/config/folders/*)
    f="$FOLDER_JSON"
    if [ "$f" = 404 ] && [ -e "$CURL_ARGV.created" ]; then f="$AFTER_JSON"; fi
    case "$f" in 404|500) code="$f"; printf 'nope' > "$out" ;; *) printf '%s' "$f" > "$out" ;; esac ;;
  "GET "*/rest/db/status*) printf '%s' "$DB_STATUS" > "$out" ;;
  "GET "*/rest/config/devices/*) printf '{"name": "tester", "paused": false}' > "$out" ;;
  "GET "*/rest/system/connections) printf '{"connections": {"%s": {"connected": %s}}}' "$OLD_ID" "$CONNECTED" > "$out" ;;
  "GET "*/rest/db/completion*) printf '{"completion": 95, "needDeletes": %s, "remoteState": "%s"}' "$NEED_DELETES" "$REMOTE_STATE" > "$out" ;;
  *) : > "$out" ;;
esac
printf '%s' "$code"
CURL
  chmod +x "$T/bin/curl"
}
# folder_json TYPE IGNOREDELETE VERSIONING KEEP CLEANOUT PAUSED PATH -> the folder as Syncthing prints it
folder_json() {
  printf '{"id": "fablab-offsite", "path": "%s", "type": "%s", "ignoreDelete": %s, "paused": %s, "versioning": {"type": "%s", "params": {"keep": "%s", "cleanoutDays": "%s"}}, "devices": [{"deviceID": "%s"}]}' \
    "$7" "$1" "$2" "$6" "$3" "$4" "$5" "$OLD"
}
good() { folder_json receiveonly true simple 100000 0 false "$T/copy"; }
FJ=""; ND=0; CONN=true; RS=valid   # per-case: folder GET answer (empty = good), needDeletes, connected, remoteState
DBS='{"state": "idle", "error": ""}'   # per-case: Syncthing's own status for the folder
run() {
  env PATH="$T/bin:$PATH" CURL_CALLS="$CALLS" CURL_ARGV="$ARGV" SYNCTHING_API_KEY=sekrit-test-key \
      MY_ID="$NEW" OLD_ID="$OLD" FOLDER_JSON="${FJ:-$(good)}" AFTER_JSON="$(good)" \
      NEED_DELETES="$ND" CONNECTED="$CONN" REMOTE_STATE="$RS" DB_STATUS="$DBS" HOME="$T/home" bash "$SUT" "$@" > "$T/log" 2>&1
}
folder_post() { grep -E '^POST .*/rest/config/folders ' "$CALLS"; }
post_has()    { local p; p="$(folder_post || true)"; printf '%s\n' "$p" | grep -qF -- "$1"; }
patch_has()   { local p; p="$(grep -E '^PATCH .*/rest/config/folders/fablab-offsite ' "$CALLS" || true)"; printf '%s\n' "$p" | grep -qF -- "$1"; }
posts()       { local p; p="$(folder_post || true)"; printf '%s' "$p" | grep -c . || true; }

echo "offsite-sync.sh"

make_env; FJ=404
assert "contributor on a fresh device exits 0" run contributor --lab-id "$LAB" --path "$T/copy"
assert "…creates the folder in ONE request" test "$(posts)" -eq 1
assert "…receive only"                     post_has '"type":"receiveonly"'
assert "…ignoreDelete on"                  post_has '"ignoreDelete":true'
assert "…simple versioning, 100000 kept, never expired" post_has '"versioning":{"type":"simple","params":{"keep":"100000","cleanoutDays":"0"}}'
refute "…not the one-copy trash can"       post_has 'trashcan'
assert "…shared with the lab only"         post_has "\"devices\":[{\"deviceID\":\"$LAB\"}]"
assert "…lab device added without auto-accept" grep -q '"autoAcceptFolders":false' "$CALLS"
assert "…prints this device's ID to send back" grep -q "$NEW" "$T/log"
refute "…the API key is never on curl's command line" grep -q 'sekrit-test-key' "$ARGV"

make_env; FJ=""
assert "re-running on the SAME path re-protects in place" run contributor --lab-id "$LAB" --path "$T/copy"
assert "…with one folder request" test "$(posts)" -eq 1
make_env; FJ=""
refute "re-running with a DIFFERENT path is refused" run contributor --lab-id "$LAB" --path "$T/elsewhere"
assert "…the folder is not touched" test "$(posts)" -eq 0
assert "…and it names where the copy lives" grep -q "$T/copy" "$T/log"
refute "…and no new empty directory was made" test -e "$T/elsewhere"
make_env; FJ=500
refute "an unreadable folder state is refused, not guessed as new" run contributor --lab-id "$LAB" --path "$T/copy"
assert "…the folder is not touched" test "$(posts)" -eq 0

make_env; FJ=404
refute "a relative --path is refused (Syncthing would resolve it elsewhere)" run contributor --lab-id "$LAB" --path "relcopy"
assert "…before any request" test ! -s "$CALLS"
refute "…and no directory was made here" test -e "relcopy"
make_env; FJ=404; mkdir -p "$T/home"
assert "a ~/ path is expanded to an absolute one" run contributor --lab-id "$LAB" --path "$TILDE/offsite"
assert "…the folder is created with the absolute path" post_has "\"path\":\"$T/home/offsite\""
refute "…and no literal ~ directory was made" test -e "./~"
make_env; FJ="$(folder_json receiveonly true simple 100000 0 false "$TILDE/copy")"; mkdir -p "$T/home/copy"
assert "an existing folder stored as ~/… matches its absolute path" run contributor --lab-id "$LAB" --path "$T/home/copy/"
make_env; FJ="$(folder_json receiveonly true simple 100000 0 false 'relcopy')"
refute "verify fails closed: folder path is relative" run verify
assert "…and sends the user to the web UI, not back to contributor" grep -q "it is 'relcopy'; give it an absolute path in the Syncthing web UI" "$T/log"
refute "…and an existing relative folder is not re-used by contributor" run contributor --lab-id "$LAB" --path "$T/copy"
assert "…with a message that names the stored path" grep -q "relative path ('relcopy')" "$T/log"

make_env; FJ=404
refute "a bogus lab ID is refused" run contributor --lab-id "not-an-id" --path "$T/copy"
assert "…before any request" test ! -s "$CALLS"
refute "a valid ID followed by a second line is refused" run contributor --lab-id "$LAB"$'\n''"}x' --path "$T/copy"
assert "…before any request" test ! -s "$CALLS"
refute "a path with a quote is refused" run contributor --lab-id "$LAB" --path "$T/co\"py"
refute "a path with a newline is refused" run contributor --lab-id "$LAB" --path "$T/co"$'\n'"py"
assert "…and no folder was created" test "$(posts)" -eq 0

make_env
for case in \
  "two-way folder|sendreceive true simple 100000 0 false" \
  "ignoreDelete off|receiveonly false simple 100000 0 false" \
  "trash can (one copy per name)|receiveonly true trashcan 100000 0 false" \
  "no versioning|receiveonly true  100000 0 false" \
  "only 5 versions kept|receiveonly true simple 5 0 false" \
  "versions expire after 30 days|receiveonly true simple 100000 30 false" \
  "folder paused|receiveonly true simple 100000 0 true"
do
  IFS=' ' read -r a b c d e f <<< "${case#*|}"
  FJ="$(folder_json "$a" "$b" "$c" "$d" "$e" "$f" "$T/copy")"
  refute "verify fails closed: ${case%%|*}" run verify
done
FJ="$(folder_json receiveonly true simple 100000 0 false "$T/gone")"
refute "verify fails closed: folder directory missing" run verify
FJ=""
DBS='{"state": "error", "error": "folder path missing"}'
refute "verify fails closed: Syncthing reports the folder in error (e.g. the path does not exist where Syncthing runs)" run verify
assert "…and shows Syncthing's reason" grep -q 'folder path missing' "$T/log"
DBS='{"state": "idle", "error": ""}'
assert "verify passes when every protection is on" run verify

make_env; : > "$T/copy/config"
refute "lab-folder refuses a relative --path" run lab-folder --path "copy"
assert "…before any folder request" test "$(posts)" -eq 0
assert "lab-folder accepts the absolute path of a repo" run lab-folder --path "$T/copy"
assert "…send only, marker = restic's config file" post_has '"type":"sendonly","markerName":"config"'

make_env
FJ="{\"id\":\"fablab-offsite\",\"devices\":[{\"deviceID\":\"$OLD\"}]}"
assert "lab-add exits 0" run lab-add --device-id "$NEW" --name tester
assert "…keeps the existing contributor on the folder" patch_has "$OLD"
assert "…and adds the new one" patch_has "$NEW"
make_env
refute "lab-add refuses a name with a quote" run lab-add --device-id "$NEW" --name 'te"ster'

FJ="{\"id\":\"fablab-offsite\",\"devices\":[{\"deviceID\":\"$OLD\"},{\"deviceID\":\"$NEW\"}]}"
make_env; ND=3; CONN=true
assert "lab-check exits 0" run lab-check
assert "…connected and holding deleted items is PROTECTED" grep -q 'tester .*PROTECTED: holding 3 item' "$T/log"
assert "…and this device is not listed as its own contributor" test "$(grep -c 'connected=' "$T/log")" -eq 1
make_env; ND=0; CONN=true
assert "lab-check exits 0 with nothing held" run lab-check
assert "…reported as NO PROOF" grep -q 'tester .*NO PROOF' "$T/log"
refute "…never as protected" grep -q 'PROTECTED' "$T/log"
make_env; ND=3; CONN=false
assert "lab-check exits 0 for an offline contributor" run lab-check
assert "…reported as UNKNOWN" grep -q 'tester .*connected=no .*UNKNOWN' "$T/log"
refute "…never as protected, whatever it last announced" grep -q 'PROTECTED' "$T/log"
for RS in paused notSharing unknown; do   # the values Syncthing documents besides "valid"
  make_env; ND=3; CONN=true
  assert "lab-check exits 0 when their folder is $RS" run lab-check
  assert "…reported as UNKNOWN with the state" grep -q "tester .*UNKNOWN: their folder is not live (remote state: $RS)" "$T/log"
  refute "…never as protected" grep -q 'PROTECTED' "$T/log"
done
FJ=""; ND=0; CONN=true; RS=valid

make_env
hostile_folder_id() { env FOLDER_ID='x"y' PATH="$T/bin:$PATH" SYNCTHING_API_KEY=k bash "$SUT" verify > "$T/log" 2>&1; }
refute "a hostile FOLDER_ID is refused" hostile_folder_id
assert "…before any request" test ! -s "$CALLS"

printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
