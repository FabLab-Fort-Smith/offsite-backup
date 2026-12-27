#!/usr/bin/env bash
# Off-site backup sharing over Syncthing. One script, both ends (see README.md).
#
#   lab: restic repo, SEND ONLY  ==Syncthing==>  contributor: RECEIVE ONLY copy
#
# A contributor holds ciphertext only: the repo is restic-encrypted and every file inside it is
# age-encrypted before restic ever sees it. They need no key, no account and no open port.
#
# ONE-WAY IS NOT ENOUGH ON ITS OWN. A Receive Only folder still applies deletions and overwrites
# that come from the sender, so wiping the lab copy would wipe every remote. Three settings stop
# that, and `contributor` sets all three on the CONTRIBUTOR's side where the lab cannot undo them:
#   ignoreDelete = true          deletions from the lab are ignored
#   versioning   = simple        EVERY version the lab overwrites is kept in .stversions, never
#                                expired. Not the trash can: that keeps one old copy per file
#                                name, so a second overwrite would destroy the original.
#   type         = receiveonly   nothing the contributor does flows back to the lab
# On the lab side the folder's marker is restic's own `config` file, so a wiped repo directory
# stops the folder with an error instead of announcing deletions at all.
#
# Usage:
#   offsite-sync.sh contributor --lab-id <LAB-DEVICE-ID> [--path DIR]    # on the contributor's machine
#   offsite-sync.sh verify                                               # contributor: prove the settings
#   offsite-sync.sh lab-folder --path <restic repo directory>            # lab, once
#   offsite-sync.sh lab-add --device-id <ID> --name <who>                # lab, per contributor
#   offsite-sync.sh lab-check                                            # lab: who is provably protected
#   offsite-sync.sh my-id
#
# Talks to the local Syncthing over its REST API. The API key is read with `syncthing cli`; set
# SYNCTHING_API_KEY / SYNCTHING_URL to override (a Docker install, a non-default port).
set -euo pipefail
IFS=$'\n\t'

FOLDER_ID="${FOLDER_ID:-fablab-offsite}"
FOLDER_LABEL="${FOLDER_LABEL:-FabLab off-site backup}"
SYNCTHING_URL="${SYNCTHING_URL:-http://127.0.0.1:8384}"
SYNCTHING="${SYNCTHING:-syncthing}"
# Old versions kept per file. Nothing in a restic repo is ever legitimately rewritten, so a version
# only exists if the lab overwrote something; the number just has to be out of reach.
VERSIONS_KEEP="${VERSIONS_KEEP:-100000}"
VERSIONS_KEEP_MIN=1000        # `verify` fails below this

die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
note() { printf '%s\n' "$*"; }

command -v curl >/dev/null || die "curl is required"

# Values go into JSON by hand (no jq on a contributor's machine), so refuse anything that could
# break out of a string instead of trying to escape it. [[ =~ ]] matches the WHOLE value, newlines
# included; a line-by-line grep would pass a good first line followed by a hostile second one.
valid_device_id() { [[ "$1" =~ ^([A-Z2-7]{7}-){7}[A-Z2-7]{7}$ ]]; }
json_safe()       { local re='^[^"\[:cntrl:]]*$'; [[ "$1" =~ $re ]]; }
[[ "$FOLDER_ID" =~ ^[A-Za-z0-9._-]+$ ]] || die "FOLDER_ID may only contain letters, digits, dot, dash, underscore"
json_safe "$FOLDER_LABEL" || die "FOLDER_LABEL contains a quote, backslash or control character"
[[ "$VERSIONS_KEEP" =~ ^[0-9]+$ ]] || die "VERSIONS_KEEP must be a number"

api_key() {
  if [ -n "${SYNCTHING_API_KEY:-}" ]; then printf '%s' "$SYNCTHING_API_KEY"; return; fi
  local k; local -a home=()
  if [ -n "${SYNCTHING_HOME:-}" ]; then home=(--home="$SYNCTHING_HOME"); fi
  k="$("$SYNCTHING" cli "${home[@]}" config gui apikey get 2>/dev/null || true)"
  [ -n "$k" ] || die "could not read the Syncthing API key. Is Syncthing running for this user? Otherwise set SYNCTHING_API_KEY (Actions > Settings > GUI in the web UI)."
  printf '%s' "$k"
}

# The key goes to curl in a 0600 header file, never on its command line (visible in `ps`).
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK:?}"' EXIT
HDR="$WORK/headers"

# api METHOD PATH [JSON-BODY] -> response body on stdout; non-2xx is fatal.
# API_ALLOW_404=1 turns a 404 into exit status 4 with no output (used to ask "does it exist").
api() {
  local method="$1" path="$2" body="${3:-}" out="$WORK/response" code
  local -a data=()
  if [ -n "$body" ]; then data=(--data-binary "$body"); fi
  code="$(curl -sS -o "$out" -w '%{http_code}' -X "$method" -H "@$HDR" "${data[@]}" "$SYNCTHING_URL$path")" \
    || die "cannot reach Syncthing at $SYNCTHING_URL"
  case "$code" in
    2*) cat "$out" ;;
    404) if [ "${API_ALLOW_404:-0}" = 1 ]; then return 4; fi
         die "$method $path -> HTTP 404: $(head -c 300 "$out")" ;;
    *)  die "$method $path -> HTTP $code: $(head -c 300 "$out")" ;;
  esac
}

# Syncthing resolves a relative folder path against ITS OWN working directory, and a leading ~
# against its own home, not this shell's. A relative --path would have this script create and
# check one directory while Syncthing fills another, with every check still passing. So paths are
# made absolute here, the same way on both sides of every comparison. (~ is expanded with this
# user's HOME: right whenever the script runs as the user Syncthing runs as, which is the normal case.)
norm_path() {  # norm_path PATH -> absolute, ~ expanded, no trailing slash; non-zero if relative
  local p="$1"
  case "$p" in
    \~)   p="$HOME" ;;
    \~/*) p="$HOME/${p#\~/}" ;;
  esac
  while [ "${#p}" -gt 1 ] && [ "${p%/}" != "$p" ]; do p="${p%/}"; done
  case "$p" in /*) printf '%s' "$p" ;; *) return 1 ;; esac
}

my_id() { api GET /rest/system/status | grep -Eo '"myID":[[:space:]]*"[A-Z2-7-]+"' | grep -Eo '([A-Z2-7]{7}-){7}[A-Z2-7]{7}'; }

# json_string KEY <json on stdin> -> first string value of KEY (no escapes: values we wrote are json_safe).
json_string() { grep -Eo "\"$1\":[[:space:]]*\"[^\"]*\"" | head -n1 | sed -E 's/^[^:]*:[[:space:]]*"(.*)"$/\1/'; }

add_device() {  # add_device ID NAME [ADDRESS]
  local id="$1" name="$2" addr="${3:-dynamic}"
  valid_device_id "$id" || die "that is not a Syncthing device ID"
  json_safe "$name" || die "device name contains a quote, backslash or control character"
  json_safe "$addr" || die "address contains a quote, backslash or control character"
  api POST /rest/config/devices \
    "{\"deviceID\":\"$id\",\"name\":\"$name\",\"addresses\":[\"$addr\"],\"autoAcceptFolders\":false}" >/dev/null
}

cmd_contributor() {
  local lab_id="" path="$HOME/fablab-offsite-backup" addr="dynamic" existing="" have="" have_abs=""
  while [ $# -gt 0 ]; do case "$1" in
    --lab-id)  lab_id="${2:?}"; shift 2 ;;
    --path)    path="${2:?}"; shift 2 ;;
    --address) addr="${2:?}"; shift 2 ;;
    *) die "unknown option: $1" ;;
  esac; done
  [ -n "$lab_id" ] || die "--lab-id <the lab's device ID> is required"
  valid_device_id "$lab_id" || die "that is not a Syncthing device ID"
  path="$(norm_path "$path")" || die "--path must be an absolute path (starting with / or ~/): Syncthing would resolve a relative one somewhere else"
  json_safe "$path" || die "path contains a quote, backslash or control character"

  # Creating the folder REPLACES an existing one of the same ID. Re-running with another --path
  # would point it at a new empty directory and strand every file kept so far, with `verify`
  # still passing. So an existing folder may be re-protected in place, never moved.
  # Only a clean 404 means "no such folder". Any other failure stops here: guessing "new" on a
  # transient error is exactly the replace-and-strand case.
  local rc=0
  existing="$(API_ALLOW_404=1 api GET "/rest/config/folders/$FOLDER_ID")" || rc=$?
  case "$rc" in
    0) ;;
    4) existing="" ;;
    *) die "could not tell whether '$FOLDER_ID' already exists on this device; nothing was changed" ;;
  esac
  if [ -n "$existing" ]; then
    have="$(printf '%s' "$existing" | json_string path)"
    have_abs="$(norm_path "$have")" || die "this device already has '$FOLDER_ID' with a relative path ('$have'); give it an absolute path in the Syncthing web UI first"
    [ "$have_abs" = "$path" ] || die "this device already keeps '$FOLDER_ID' in '$have_abs'. Re-run with --path '$have_abs' (moving the copy is a manual job: stop Syncthing, move the directory, then re-run)."
  fi
  mkdir -p "$path"

  add_device "$lab_id" "FabLab backup" "$addr"
  # The folder is created HERE, with the protections already on, before the lab shares anything.
  # Accepting the share in the web UI instead would create it without them.
  api POST /rest/config/folders "{
    \"id\":\"$FOLDER_ID\",\"label\":\"$FOLDER_LABEL\",\"path\":\"$path\",
    \"type\":\"receiveonly\",\"ignoreDelete\":true,\"paused\":false,
    \"versioning\":{\"type\":\"simple\",\"params\":{\"keep\":\"$VERSIONS_KEEP\",\"cleanoutDays\":\"0\"}},
    \"devices\":[{\"deviceID\":\"$lab_id\"}]}" >/dev/null

  cmd_verify
  note ""
  note "Send this device ID to the lab so they can share the folder with you:"
  note "  $(my_id)"
}

cmd_verify() {
  local f st ok=1 keep path raw_path
  f="$(api GET "/rest/config/folders/$FOLDER_ID")"
  st="$(api GET "/rest/db/status?folder=$FOLDER_ID")"
  pass() { note "  PASS  $1"; }
  fail() { note "  FAIL  $1"; ok=0; }
  check() { if printf '%s' "$f" | grep -Eq "$2"; then pass "$1"; else fail "$1"; fi; }  # check LABEL REGEX
  note "Folder '$FOLDER_ID' on this device:"
  check "receive only (nothing here flows back to the lab)" '"type":[[:space:]]*"receiveonly"'
  check "ignoreDelete on (a wipe at the lab cannot delete this copy)" '"ignoreDelete":[[:space:]]*true'
  check "simple versioning (every overwritten version is kept)" '"type":[[:space:]]*"simple"'
  keep="$(printf '%s' "$f" | json_string keep)"
  if [[ "$keep" =~ ^[0-9]+$ ]] && [ "$keep" -ge "$VERSIONS_KEEP_MIN" ]; then
    pass "keeps $keep versions per file"
  else
    fail "keeps at least $VERSIONS_KEEP_MIN versions per file (found: ${keep:-none})"
  fi
  check "old versions never expire" '"cleanoutDays":[[:space:]]*"0"'
  check "folder is not paused" '"paused":[[:space:]]*false'
  # Syncthing's own view of the folder. It catches a folder Syncthing has put in error (marker or
  # path gone, disk full). It cannot catch a fresh folder created on the wrong side of a container
  # mount: Syncthing creates a missing path itself, so that folder looks healthy. Only mounting the
  # directory at the same absolute path on both sides prevents that (README.md).
  if printf '%s' "$st" | grep -Eq '"state":[[:space:]]*"error"'; then
    fail "Syncthing reports the folder in error: $(printf '%s' "$st" | json_string error)"
  else
    pass "Syncthing reports the folder healthy"
  fi
  raw_path="$(printf '%s' "$f" | json_string path)"
  if ! path="$(norm_path "$raw_path")"; then
    fail "folder path is absolute (it is '$raw_path'; give it an absolute path in the Syncthing web UI)"
  elif [ -d "$path" ]; then
    pass "copy lives in $path"
  else
    fail "folder directory exists here ($path)"
  fi
  [ "$ok" -eq 1 ] || die "this copy is NOT protected. Fix the FAIL lines above; for the settings, re-run: offsite-sync.sh contributor --lab-id <ID> --path <the same directory>"
  note "All protections are on."
}

cmd_lab_folder() {
  local path=""
  while [ $# -gt 0 ]; do case "$1" in
    --path) path="${2:?}"; shift 2 ;;
    *) die "unknown option: $1" ;;
  esac; done
  [ -n "$path" ] || die "--path <restic repo directory> is required"
  path="$(norm_path "$path")" || die "--path must be an absolute path: Syncthing would resolve a relative one somewhere else"
  json_safe "$path" || die "path contains a quote, backslash or control character"
  [ -r "$path/config" ] || die "$path/config is not readable: not a restic repo, or this user is not in its group"
  # markerName=config: restic's config file is always present in a live repo and gone from a wiped
  # one, so a wipe stops the folder ("folder marker missing") rather than syncing deletions. It also
  # means Syncthing never needs to write into the repo. ignorePerms: modes are the contributor's own.
  api POST /rest/config/folders "{
    \"id\":\"$FOLDER_ID\",\"label\":\"$FOLDER_LABEL\",\"path\":\"$path\",
    \"type\":\"sendonly\",\"markerName\":\"config\",\"ignorePerms\":true,
    \"fsWatcherEnabled\":true,\"rescanIntervalS\":3600}" >/dev/null
  note "Lab folder '$FOLDER_ID' -> $path (send only). This device's ID, for contributors:"
  note "  $(my_id)"
}

cmd_lab_add() {
  local id="" name="" addr="dynamic"
  while [ $# -gt 0 ]; do case "$1" in
    --device-id) id="${2:?}"; shift 2 ;;
    --name)      name="${2:?}"; shift 2 ;;
    --address)   addr="${2:?}"; shift 2 ;;
    *) die "unknown option: $1" ;;
  esac; done
  if [ -z "$id" ] || [ -z "$name" ]; then die "--device-id and --name are required"; fi
  command -v python3 >/dev/null || die "python3 is required on the lab side"
  add_device "$id" "$name" "$addr"
  # Append to the folder's device list without dropping the contributors already on it.
  local merged
  merged="$(api GET "/rest/config/folders/$FOLDER_ID" | NEW_ID="$id" python3 -c '
import json, os, sys
f = json.load(sys.stdin)
ids = [d["deviceID"] for d in f.get("devices", [])]
if os.environ["NEW_ID"] not in ids:
    ids.append(os.environ["NEW_ID"])
print(json.dumps({"devices": [{"deviceID": i} for i in ids]}))')"
  api PATCH "/rest/config/folders/$FOLDER_ID" "$merged" >/dev/null
  note "Shared '$FOLDER_ID' with $name."
  note "Check that their copy holds with: offsite-sync.sh lab-check (README.md, \"How the lab checks a copy\")."
}

# The lab cannot read a contributor's settings, but it can see their effect: a contributor that
# ignores deletes keeps announcing files the lab has deleted, and Syncthing reports that here as
# needDeletes > 0 for their device. A contributor applying deletes sits at 0. So after the lab has
# deleted anything (a prune, or a test file added and then deleted), this is evidence, not trust.
# Only for a contributor that is CONNECTED and whose folder is live on their side (remoteState
# "valid"): an offline device, or one whose folder is paused or no longer shared, still shows
# whatever it last announced, which says nothing about what it would do with a deletion today.
# (Syncthing does not report a remote folder that is in error; their own `verify` shows that.)
# Turning ignoreDelete off later applies every delete it had been ignoring and the count drops
# back to 0, so a protected contributor going to 0 is itself the alarm.
cmd_lab_check() {
  command -v python3 >/dev/null || die "python3 is required on the lab side"
  local me ids id comp name conns
  me="$(my_id)"
  conns="$(api GET /rest/system/connections)"
  ids="$(api GET "/rest/config/folders/$FOLDER_ID" | python3 -c '
import json, sys
for d in json.load(sys.stdin).get("devices", []): print(d["deviceID"])')"
  note "Contributors on '$FOLDER_ID':"
  for id in $ids; do
    [ "$id" = "$me" ] && continue
    name="$(api GET "/rest/config/devices/$id")"
    comp="$(api GET "/rest/db/completion?folder=$FOLDER_ID&device=$id")"
    DEV_ID="$id" DEV="$name" COMP="$comp" CONNS="$conns" python3 -c '
import json, os
dev, comp = json.loads(os.environ["DEV"]), json.loads(os.environ["COMP"])
conn = json.loads(os.environ["CONNS"]).get("connections", {}).get(os.environ["DEV_ID"], {})
held = int(comp.get("needDeletes", 0))
connected = bool(conn.get("connected")) and not conn.get("paused") and not dev.get("paused")
state = comp.get("remoteState", "unknown")
if not connected:
    verdict = "UNKNOWN: not connected (last announced: holding %d deleted item(s)). Check again when they are online." % held
elif state != "valid":
    verdict = "UNKNOWN: their folder is not live (remote state: %s). Paused or no longer shared; ask them." % state
elif held > 0:
    verdict = "PROTECTED: holding %d item(s) the lab has deleted" % held
else:
    verdict = "NO PROOF: nothing deleted since they joined, or deletes are being applied. Add a test file, let it sync, delete it here, then check again."
print("  %-20s connected=%-3s in-sync=%3d%%  %s" % (dev.get("name") or os.environ["DEV_ID"][:7],
      "yes" if connected else "no", int(comp.get("completion", 0)), verdict))'
  done
}

[ $# -gt 0 ] || die "usage: offsite-sync.sh contributor|verify|lab-folder|lab-add|lab-check|my-id (see the header of this file)"
sub="$1"; shift
KEY="$(api_key)"
( umask 077; printf 'X-API-Key: %s\nContent-Type: application/json\n' "$KEY" > "$HDR" )
case "$sub" in
  contributor) cmd_contributor "$@" ;;
  verify)      cmd_verify ;;
  lab-folder)  cmd_lab_folder "$@" ;;
  lab-add)     cmd_lab_add "$@" ;;
  lab-check)   cmd_lab_check ;;
  my-id)       my_id ;;
  *) die "unknown command: $sub" ;;
esac
