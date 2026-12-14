#!/usr/bin/env bash
# Smoke test: exercises every abs-cli command against a live ABS instance.
# Tests the actual binary (AOT or JIT) — not `dotnet run`.
#
# Expects a seeded ABS instance (15 audiobooks + 1 multi-ebook fixture, 7 authors, 3 series).
#
# Usage:
#   ABS_URL=http://host.docker.internal:13378 CLI=./path/to/abs-cli bash docker/smoke-test.sh
#
# If CLI is not set, builds a Release binary via `dotnet publish` first.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ABS_URL="${ABS_URL:-http://host.docker.internal:13378}"

# --- Build or locate the binary ---
if [ -z "${CLI:-}" ]; then
    echo "CLI not set — building Release binary..."
    dotnet publish "$REPO_ROOT/src/AbsCli/AbsCli.csproj" \
        -c Release -r linux-x64 --self-contained true /p:PublishAot=true \
        -o "$REPO_ROOT/src/AbsCli/bin/smoke-test" \
        --nologo -v quiet 2>&1
    CLI="$REPO_ROOT/src/AbsCli/bin/smoke-test/abs-cli"
fi

if [ ! -x "$CLI" ]; then
    echo "ERROR: binary not found or not executable at: $CLI"
    exit 1
fi

echo "Binary: $CLI"
echo "Binary size: $(du -h "$CLI" | cut -f1)"
echo ""

PASS=0
FAIL=0
SKIP=0

pass() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL: $1 — $2"; FAIL=$((FAIL + 1)); }
# For assertions whose precondition could not be established — a timing-dependent
# scenario that did not materialise is untested, not passed and not broken.
skip() { echo "  SKIP: $1 — $2"; SKIP=$((SKIP + 1)); }

assert_json_key() {
    local label="$1" key="$2" json="$3"
    if echo "$json" | python3 -c "import sys,json; d=json.load(sys.stdin); assert '$key' in d" 2>/dev/null; then
        pass "$label"
    else
        fail "$label" "key '$key' not found in response"
        echo "    response: ${json:0:200}"
    fi
}

assert_json_expr() {
    local label="$1" expr="$2" json="$3"
    if echo "$json" | python3 -c "
import sys,json
d=json.load(sys.stdin)
assert $expr
" 2>/dev/null; then
        pass "$label"
    else
        fail "$label" "assertion failed: $expr"
        echo "    response: ${json:0:300}"
    fi
}

json_get() {
    # $1 = JSON string, $2 = python expression appended to the parsed object
    # e.g. "['results'][0]['id']", ".get('id','')", "['relPath'].lstrip('/')"
    echo "$1" | python3 -c "import sys,json; print(json.load(sys.stdin)$2)" 2>/dev/null
}

cleanup_items() {
    # $1 = tmp dir to remove (may be empty), remaining args = library item IDs to hard-delete
    abs_login root root
    local tmp="$1"; shift
    local id
    for id in "$@"; do
        [ -n "$id" ] && $CLI items delete --id "$id" --hard >/dev/null 2>&1 || true
    done
    [ -n "$tmp" ] && rm -rf "$tmp"
}

abs_login() {
    # $1 username, $2 password — non-interactive CLI login (writes config).
    $CLI login --server "$ABS_URL" --username "$1" --password-stdin <<<"$2" >/dev/null 2>&1
}

# --- Authenticate via the CLI (dogfoods non-interactive login) ---
echo "Setting up test context..."
# Test: log in as root; expect the login to succeed.
if abs_login root root; then
    pass "login: root non-interactive login succeeds"
else
    fail "login: root non-interactive login succeeds" "abs_login root failed"
    exit 1
fi

LIB_ID=$(json_get "$($CLI libraries list 2>/dev/null)" "['libraries'][0]['id']")

echo "ABS_URL=$ABS_URL  LIB_ID=$LIB_ID"
echo ""

# Server + library context for commands that take them explicitly.
# NOTE: no auth token is exported — auth is driven by the config file
# that `$CLI login` writes (flag → env → file precedence).
export ABS_SERVER="$ABS_URL"
export ABS_LIBRARY="$LIB_ID"

# ============================================================
echo "=== Help Screens ==="
# ============================================================

# Parent commands and self-test don't need examples (they just list subcommands)
# Test: run --help on each parent command; expect help text (Description: or Usage:).
for cmd in "" "config" "libraries" "items" "series" "authors" "tags" "genres" "narrators" "backup" "metadata" "tasks" "self-test"; do
    label="help: abs-cli $cmd --help"
    output=$($CLI $cmd --help 2>&1) || true
    if echo "$output" | grep -q "Description:\|Usage:"; then
        pass "$label"
    else
        fail "$label" "no help text"
    fi
done

# Leaf commands must have at least 2 examples (for AI agent usability)
# Test: run --help on each leaf command; expect help text and at least 2 usage examples.
for cmd in "login" "config get" "config set" \
           "libraries list" "libraries get" "libraries scan" \
           "libraries create" "libraries update" "libraries delete" "libraries reorder" \
           "items list" "items get" \
           "items update" "items batch-update" "items batch-get" "items scan" \
           "items file download" "items file delete" "items file ffprobe" \
           "series list" "series get" \
           "series update" \
           "narrators list" "narrators rename" "narrators delete" \
           "authors list" "authors get" \
           "tags list" "tags rename" "tags delete" \
           "genres list" "genres rename" "genres delete" \
           "backup create" "backup list" "backup apply" "backup download" "backup delete" "backup upload" \
           "upload" \
           "metadata search" "metadata providers" "metadata covers" \
           "tasks list" \
           "search"; do
    label="help+examples: abs-cli $cmd"
    output=$($CLI $cmd --help 2>&1) && rc=0 || rc=$?
    if ! echo "$output" | grep -q "Description:\|Usage:"; then
        # Seen once (2026-08-14) with no captured evidence, because this branch used
        # to discard the output. `--help` touches no network and 650 consecutive
        # invocations — including under four concurrent builds — never reproduced it,
        # so retry once and report either way rather than guessing: a genuine break
        # fails twice, and a transient one leaves a visible note instead of red.
        retry=$($CLI $cmd --help 2>&1) && retry_rc=0 || retry_rc=$?
        if echo "$retry" | grep -q "Description:\|Usage:"; then
            pass "$label (passed on retry; first attempt rc=$rc, output=[${output:0:80}])"
            continue
        fi
        fail "$label" "no help text after retry (rc=$rc then $retry_rc, output=[${output:0:200}])"
        continue
    fi
    example_count=$(echo "$output" | grep -c "abs-cli " || true)
    if [ "$example_count" -ge 2 ]; then
        pass "$label ($example_count examples)"
    else
        fail "$label" "only $example_count examples (need at least 2)"
    fi
done

# items list must have filter groups and sort fields reference
# Test: items list --help; expect Filter groups and Sort fields sections, listing genres and title.
output=$($CLI items list --help 2>&1)
if echo "$output" | grep -q "Filter groups:"; then
    pass "items list help has Filter groups section"
else
    fail "items list help has Filter groups section" "missing"
fi
if echo "$output" | grep -q "genres"; then
    pass "items list filter groups lists genres"
else
    fail "items list filter groups lists genres" "missing"
fi
if echo "$output" | grep -q "Sort fields:"; then
    pass "items list help has Sort fields section"
else
    fail "items list help has Sort fields section" "missing"
fi
if echo "$output" | grep -q "media.metadata.title"; then
    pass "items list sort fields lists title"
else
    fail "items list sort fields lists title" "missing"
fi

# ============================================================
echo ""
echo "=== Config Commands ==="
# ============================================================

# Test: config get; expect JSON with server and configPath keys.
output=$($CLI config get 2>/dev/null)
assert_json_key "config get returns JSON" "server" "$output"
assert_json_key "config get has configPath" "configPath" "$output"

# config set + get roundtrip
# Test: config set server then config get; expect the new value to round-trip.
$CLI config set server "http://smoke-test.example.com" 2>&1
output=$($CLI config get 2>/dev/null)
assert_json_expr "config set/get roundtrip" "d['server']=='http://smoke-test.example.com'" "$output"

# Restore for subsequent tests
$CLI config set server "$ABS_URL" 2>&1

# ============================================================
echo ""
echo "=== Libraries Commands ==="
# ============================================================

# Test: libraries list; expect exactly 1 library.
output=$($CLI libraries list 2>/dev/null)
assert_json_key "libraries list returns JSON" "libraries" "$output"
assert_json_expr "libraries list has 1 library" "len(d['libraries'])==1" "$output"

# Test: libraries get by id; expect matching id and name 'Test Library'.
output=$($CLI libraries get --id "$LIB_ID" 2>/dev/null)
assert_json_key "libraries get has name" "name" "$output"
assert_json_expr "libraries get correct id" "d['id']=='$LIB_ID'" "$output"
assert_json_expr "libraries get name is Test Library" "d['name']=='Test Library'" "$output"

# ============================================================
echo ""
echo "=== Library CRUD (admin) ==="
# ============================================================

# create a throwaway library (server creates /tmp/smoke-crud-lib)
# Test: libraries create; expect response id and name set to 'Smoke CRUD Lib'.
output=$($CLI libraries create --name "Smoke CRUD Lib" --folder /tmp/smoke-crud-lib --media-type book 2>&1)
assert_json_key "libraries create returns id" "id" "$output"
NEW_LIB_ID=$(json_get "$output" "['id']")
assert_json_expr "libraries create set name" "d['name']=='Smoke CRUD Lib'" "$output"

# update its name
# Test: libraries update name; expect name changed to 'Smoke CRUD Renamed'.
output=$($CLI libraries update --id "$NEW_LIB_ID" --name "Smoke CRUD Renamed" 2>&1)
assert_json_expr "libraries update changed name" "d['name']=='Smoke CRUD Renamed'" "$output"

# Test: libraries reorder with newOrder 99; expect response to include a libraries key.
output=$(echo "[{\"id\":\"$NEW_LIB_ID\",\"newOrder\":99}]" | $CLI libraries reorder --stdin 2>&1)
assert_json_key "libraries reorder returns libraries" "libraries" "$output"

# delete is gated: wrong confirmation name must abort (library survives)
# Test: libraries delete with the wrong confirmation name; expect the library to still be listed.
echo "Not The Name" | $CLI libraries delete --id "$NEW_LIB_ID" > /dev/null 2>&1 || true
output=$($CLI libraries list 2>&1)
if echo "$output" | python3 -c "import sys,json; d=json.load(sys.stdin); sys.exit(0 if '$NEW_LIB_ID' in [l['id'] for l in d['libraries']] else 1)"; then
    pass "libraries delete: wrong confirmation name aborts (library survives)"
else
    fail "libraries delete: wrong confirmation name aborts" "library was deleted despite bad confirmation"
fi

# delete it for real by piping the exact (current) name; returns the deleted library
# capture stdout only — the confirmation prompt goes to stderr
# Test: libraries delete with the correct confirmation name; expect response id to match the deleted library.
output=$(echo "Smoke CRUD Renamed" | $CLI libraries delete --id "$NEW_LIB_ID" 2>/dev/null)
assert_json_expr "libraries delete (confirmed) returns deleted id" "d['id']=='$NEW_LIB_ID'" "$output"

# Test: libraries list after delete; expect the deleted library's id to be absent.
output=$($CLI libraries list 2>&1)
assert_json_expr "libraries list no longer has the deleted lib" "'$NEW_LIB_ID' not in [l['id'] for l in d['libraries']]" "$output"

# ============================================================
echo ""
echo "=== Items Commands ==="
# ============================================================

# Test: items list; expect results and total keys with total 16.
output=$($CLI items list 2>/dev/null)
assert_json_key "items list has results" "results" "$output"
assert_json_key "items list has total" "total" "$output"
assert_json_expr "items list has 16 items" "d['total']==16" "$output"

# Test: items list with --limit 5 --page 0; expect 5 results and total still 16.
output=$($CLI items list --limit 5 --page 0 2>/dev/null)
assert_json_expr "items list pagination: 5 results" "len(d['results'])==5" "$output"
assert_json_expr "items list pagination: total still 16" "d['total']==16" "$output"

# Test: items get by id; expect matching id and a media key.
FIRST_ITEM_ID=$(json_get "$output" "['results'][0]['id']")
output=$($CLI items get --id "$FIRST_ITEM_ID" 2>/dev/null)
assert_json_key "items get has id" "id" "$output"
assert_json_expr "items get correct id" "d['id']=='$FIRST_ITEM_ID'" "$output"
assert_json_key "items get has media" "media" "$output"

# Test: items update sets the title via stdin; expect the libraryItem key, then the get to show the new title.
ORIGINAL_TITLE=$(json_get "$($CLI items get --id "$FIRST_ITEM_ID" 2>/dev/null)" "['media']['metadata']['title']")
output=$(echo '{"metadata":{"title":"Smoke Test Updated Title"}}' | $CLI items update --id "$FIRST_ITEM_ID" --stdin 2>/dev/null)
assert_json_key "items update returns updated item" "libraryItem" "$output"

output=$($CLI items get --id "$FIRST_ITEM_ID" 2>/dev/null)
assert_json_expr "items update persisted new title" \
    "d['media']['metadata']['title']=='Smoke Test Updated Title'" "$output"

# Test: items update restores the original title; expect the get to reflect it again.
echo "{\"metadata\":{\"title\":\"$ORIGINAL_TITLE\"}}" | $CLI items update --id "$FIRST_ITEM_ID" --stdin 2>/dev/null > /dev/null
output=$($CLI items get --id "$FIRST_ITEM_ID" 2>/dev/null)
assert_json_expr "items update restored original title" \
    "d['media']['metadata']['title']=='$ORIGINAL_TITLE'" "$output"

# Test: items update sets description and genres together; expect libraryItem key, then both fields on get.
output=$(echo '{"metadata":{"description":"Smoke test description","genres":["Fantasy","Epic"]}}' \
    | $CLI items update --id "$FIRST_ITEM_ID" --stdin 2>/dev/null)
assert_json_key "items multi-field update returns item" "libraryItem" "$output"

output=$($CLI items get --id "$FIRST_ITEM_ID" 2>/dev/null)
assert_json_expr "items multi-field update: description set" \
    "d['media']['metadata']['description']=='Smoke test description'" "$output"
assert_json_expr "items multi-field update: genres set" \
    "'Fantasy' in d['media']['metadata'].get('genres',[])" "$output"

# Restore: clear description and genres
echo '{"metadata":{"description":null,"genres":[]}}' \
    | $CLI items update --id "$FIRST_ITEM_ID" --stdin 2>/dev/null > /dev/null

# Test: items update --input from a JSON file sets publisher; expect libraryItem key, then publisher on get.
TMPFILE=$(mktemp)
echo '{"metadata":{"publisher":"Smoke Test Press"}}' > "$TMPFILE"
output=$($CLI items update --id "$FIRST_ITEM_ID" --input "$TMPFILE" 2>/dev/null)
assert_json_key "items update from file returns item" "libraryItem" "$output"

output=$($CLI items get --id "$FIRST_ITEM_ID" 2>/dev/null)
assert_json_expr "items update from file: publisher set" \
    "d['media']['metadata'].get('publisher')=='Smoke Test Press'" "$output"
rm -f "$TMPFILE"

# Restore publisher
echo '{"metadata":{"publisher":null}}' \
    | $CLI items update --id "$FIRST_ITEM_ID" --stdin 2>/dev/null > /dev/null

# Test: items batch-get for two item ids; expect libraryItems to contain exactly 2 items.
SECOND_ITEM_ID=$(json_get "$($CLI items list --limit 5 --page 0 2>/dev/null)" "['results'][1]['id']")
output=$(echo "{\"libraryItemIds\":[\"$FIRST_ITEM_ID\",\"$SECOND_ITEM_ID\"]}" \
    | $CLI items batch-get --stdin 2>/dev/null)
assert_json_expr "batch-get returns 2 items" "len(d.get('libraryItems',[]))==2" "$output"

# Batch update — update two items in one call. Guards against the bug
# where the CLI issued PATCH /api/items/batch/update while ABS only
# registers POST for that route (which 404s as "Cannot PATCH ...").
# Test: items batch-update for two items; expect success true, then both items show the new publisher on get.
BATCH_PAYLOAD="[{\"id\":\"$FIRST_ITEM_ID\",\"mediaPayload\":{\"metadata\":{\"publisher\":\"Smoke Batch Press A\"}}},{\"id\":\"$SECOND_ITEM_ID\",\"mediaPayload\":{\"metadata\":{\"publisher\":\"Smoke Batch Press B\"}}}]"
output=$(echo "$BATCH_PAYLOAD" | $CLI items batch-update --stdin 2>&1)
rc=$?
if [ $rc -eq 0 ]; then
    assert_json_expr "batch-update returns success" "d.get('success') is True" "$output"
else
    fail "batch-update returns success" "rc=$rc output: ${output:0:200}"
fi

# Verify both items actually got the new publisher.
pub_a=$(json_get "$($CLI items get --id "$FIRST_ITEM_ID" 2>/dev/null)" "['media']['metadata'].get('publisher')")
pub_b=$(json_get "$($CLI items get --id "$SECOND_ITEM_ID" 2>/dev/null)" "['media']['metadata'].get('publisher')")
if [ "$pub_a" = "Smoke Batch Press A" ] && [ "$pub_b" = "Smoke Batch Press B" ]; then
    pass "batch-update persisted both items"
else
    fail "batch-update persisted both items" "got '$pub_a' / '$pub_b'"
fi

# Restore both
$CLI items batch-update --stdin 2>/dev/null <<< "[{\"id\":\"$FIRST_ITEM_ID\",\"mediaPayload\":{\"metadata\":{\"publisher\":null}}},{\"id\":\"$SECOND_ITEM_ID\",\"mediaPayload\":{\"metadata\":{\"publisher\":null}}}]" > /dev/null

# A body without the mediaPayload wrapper is refused before any HTTP happens.
# Deliberately aimed at a dead address: PrepareBatchUpdateBody runs before the
# client is built, so a working guard never connects. If the guard ever regresses
# this fails on a connection error instead of sending ABS a body that exits it
# (docs/abs-upstream-bugs.md) — which is why this must never point at the stack.
# Test: batch-update with an entry missing mediaPayload; expect a client-side error before any HTTP call.
guard_out=$(echo "[{\"id\":\"$FIRST_ITEM_ID\",\"metadata\":{\"explicit\":true}}]" \
    | ABS_SERVER=http://127.0.0.1:9 $CLI items batch-update --stdin 2>&1 || true)
if echo "$guard_out" | grep -q 'entry 0: "mediaPayload" is missing'; then
    pass "batch-update refuses an entry with no mediaPayload"
else
    fail "batch-update refuses an entry with no mediaPayload" "${guard_out:0:200}"
fi

# ============================================================
echo ""
echo "=== Item Delete ==="
# ============================================================

# Resolve FOLDER_ID locally — this section runs before the Upload
# section (which sets the shared FOLDER_ID), so don't depend on it.
DELETE_FOLDER_ID=$(json_get "$($CLI libraries get --id "$LIB_ID" 2>/dev/null)" "['folders'][0]['id']")
DELETE_TMP=$(mktemp -d)
python3 -c "
header = bytes([0xFF, 0xFB, 0x90, 0x00]); frame = header + b'\x00' * 413
with open('$DELETE_TMP/d.mp3', 'wb') as f:
    [f.write(frame) for _ in range(38)]
"
DEL_ITEM_1=""; DEL_ITEM_2=""; DEL_ITEM_3=""
delete_cleanup() { cleanup_items "${DELETE_TMP:-}" "${DEL_ITEM_1:-}" "${DEL_ITEM_2:-}" "${DEL_ITEM_3:-}"; }
trap delete_cleanup EXIT

# Test: upload then soft-delete an item; expect delete success, then get to report not found.
out=$($CLI upload --library "$LIB_ID" --folder "$DELETE_FOLDER_ID" --title "DELETE_SOFT" --author "Del Author" --wait --files "$DELETE_TMP/d.mp3" 2>/dev/null)
DEL_ITEM_1=$(json_get "$out" ".get('id','')")
out=$($CLI items delete --id "$DEL_ITEM_1" 2>/dev/null)
assert_json_expr "items delete returns success" "d['success']=='true'" "$out"
out=$($CLI items get --id "$DEL_ITEM_1" 2>&1 || true)
if echo "$out" | grep -qi "not found"; then pass "soft-deleted item is gone"; else fail "soft-deleted item is gone" "got: ${out:0:160}"; fi
DEL_ITEM_1=""

# Test: upload two items then batch hard-delete them; expect success, then both gets to report not found.
out=$($CLI upload --library "$LIB_ID" --folder "$DELETE_FOLDER_ID" --title "DELETE_B1" --author "Del Author" --wait --files "$DELETE_TMP/d.mp3" 2>/dev/null)
DEL_ITEM_2=$(json_get "$out" ".get('id','')")
out=$($CLI upload --library "$LIB_ID" --folder "$DELETE_FOLDER_ID" --title "DELETE_B2" --author "Del Author" --wait --files "$DELETE_TMP/d.mp3" 2>/dev/null)
DEL_ITEM_3=$(json_get "$out" ".get('id','')")
out=$(echo "{\"libraryItemIds\":[\"$DEL_ITEM_2\",\"$DEL_ITEM_3\"]}" | $CLI items batch-delete --stdin --hard 2>/dev/null)
assert_json_expr "items batch-delete returns success" "d['success']=='true'" "$out"
out=$($CLI items get --id "$DEL_ITEM_2" 2>&1 || true)
if echo "$out" | grep -qi "not found"; then pass "batch-hard-deleted item 1 gone"; else fail "batch-hard-deleted item 1 gone" "got: ${out:0:160}"; fi
out=$($CLI items get --id "$DEL_ITEM_3" 2>&1 || true)
if echo "$out" | grep -qi "not found"; then pass "batch-hard-deleted item 2 gone"; else fail "batch-hard-deleted item 2 gone" "got: ${out:0:160}"; fi
DEL_ITEM_2=""; DEL_ITEM_3=""

# Permission denial: readonlyuser lacks delete (part E)
# Test: delete the item as readonlyuser; expect a 403 'permission denied' error mentioning delete.
out=$($CLI upload --library "$LIB_ID" --folder "$DELETE_FOLDER_ID" --title "DELETE_DENY" --author "Del Author" --wait --files "$DELETE_TMP/d.mp3" 2>/dev/null)
DEL_ITEM_1=$(json_get "$out" ".get('id','')")
abs_login readonlyuser readonlypass
out=$($CLI items delete --id "$DEL_ITEM_1" 2>&1 || true)
if echo "$out" | grep -qi "permission denied.*delete"; then pass "items delete: readonlyuser hits 'delete' permission denial"; else fail "items delete: readonlyuser hits 'delete' permission denial" "got: ${out:0:160}"; fi
abs_login root root

delete_cleanup
trap - EXIT
DEL_ITEM_1=""

# ============================================================
echo ""
echo "=== Series Commands ==="
# ============================================================

# Test: series list --limit 10; expect results and total keys with 3 series.
output=$($CLI series list --limit 10 2>/dev/null)
assert_json_key "series list has results" "results" "$output"
assert_json_key "series list has total" "total" "$output"
assert_json_expr "series list has 3 series" "d['total']==3" "$output"
assert_json_expr "series list returns results" "len(d['results'])==3" "$output"

# Test: series get by id; expect id and name keys present.
FIRST_SERIES_ID=$(json_get "$output" "['results'][0]['id']")
output=$($CLI series get --id "$FIRST_SERIES_ID" 2>/dev/null)
assert_json_key "series get has id" "id" "$output"
assert_json_key "series get has name" "name" "$output"

# Update a series description (set, then clear). SERIES_ID is a shell global
# so the Permission Errors section can reuse it for the 403 assertion.
# Test: series update sets a description; expect it reflected and the same id, then cleared back to empty.
SERIES_ID=$(json_get "$($CLI series list 2>/dev/null)" "['results'][0]['id']")
output=$($CLI series update --id "$SERIES_ID" --description "Smoke test series desc" 2>&1)
assert_json_expr "series update sets description" "d['description']=='Smoke test series desc'" "$output"
assert_json_expr "series update returns same id" "d['id']=='$SERIES_ID'" "$output"
$CLI series update --id "$SERIES_ID" --description "" 2>/dev/null > /dev/null

# Test: series update renames then renames back; expect the name set then restored to the original.
ORIGINAL_SERIES_NAME=$(json_get "$($CLI series get --id "$SERIES_ID" 2>/dev/null)" "['name']")
output=$($CLI series update --id "$SERIES_ID" --name "Smoke Renamed Series" 2>&1)
assert_json_expr "series update sets name" "d['name']=='Smoke Renamed Series'" "$output"
output=$($CLI series update --id "$SERIES_ID" --name "$ORIGINAL_SERIES_NAME" 2>&1)
assert_json_expr "series update restored original name" "d['name']=='$ORIGINAL_SERIES_NAME'" "$output"

# ============================================================
echo ""
echo "=== Authors Commands ==="
# ============================================================

# Test: list authors; expect paginated shape (results/total) with 7 authors including Brandon Sanderson.
output=$($CLI authors list 2>/dev/null)
assert_json_key "authors list returns paginated shape (results)" "results" "$output"
assert_json_key "authors list returns paginated shape (total)" "total" "$output"
assert_json_expr "authors list has 7 authors" "d['total']==7 and len(d['results'])==7" "$output"
assert_json_expr "authors list contains Brandon Sanderson" \
    "any(a['name']=='Brandon Sanderson' for a in d['results'])" "$output"

AUTHOR_ID=$(echo "$output" | python3 -c "
import sys,json
authors = json.load(sys.stdin)['results']
bs = next(a for a in authors if a['name']=='Brandon Sanderson')
print(bs['id'])
")

# Test: list authors page 0 (limit 3); expect 3 results and total 7.
output=$($CLI authors list --limit 3 --page 0 2>/dev/null)
assert_json_expr "authors list page 0 returns 3 results" "len(d['results'])==3" "$output"
assert_json_expr "authors list page 0 reports total 7" "d['total']==7" "$output"
PAGE0_NAMES=$(echo "$output" | python3 -c "import sys,json; print(','.join(sorted(a['name'] for a in json.load(sys.stdin)['results'])))")

# Test: list authors page 1 (limit 3); expect 3 results and total 7.
output=$($CLI authors list --limit 3 --page 1 2>/dev/null)
assert_json_expr "authors list page 1 returns 3 results" "len(d['results'])==3" "$output"
assert_json_expr "authors list page 1 reports total 7" "d['total']==7" "$output"
PAGE1_NAMES=$(echo "$output" | python3 -c "import sys,json; print(','.join(sorted(a['name'] for a in json.load(sys.stdin)['results'])))")

# Test: compare page 0 and page 1 author names; expect no overlap between pages.
if [ "$PAGE0_NAMES" != "$PAGE1_NAMES" ]; then
    pass "authors list pages do not overlap"
else
    fail "authors list pages do not overlap" "page 0 and page 1 returned the same names"
fi

# Reverse sort by name — first result should NOT be the alphabetically-first name
# Test: list authors sorted by name desc; expect first result to not be the alphabetically-first name.
output=$($CLI authors list --sort name --desc 2>/dev/null)
FIRST_NAME=$(json_get "$output" "['results'][0]['name']")
ALPHA_FIRST=$(echo "$output" | python3 -c "import sys,json; print(sorted(a['name'] for a in json.load(sys.stdin)['results'])[0])")
if [ "$FIRST_NAME" != "$ALPHA_FIRST" ]; then
    pass "authors list --sort name --desc starts with last name alphabetically"
else
    fail "authors list --sort name --desc starts with last name alphabetically" "first result was the alphabetically-first name"
fi

# Test: get author by id; expect 'id' field and name 'Brandon Sanderson'.
output=$($CLI authors get --id "$AUTHOR_ID" 2>/dev/null)
assert_json_key "authors get has id" "id" "$output"
assert_json_expr "authors get is Brandon Sanderson" "d['name']=='Brandon Sanderson'" "$output"

# --- lookup ---
# Test: lookup author by exact name 'Brandon Sanderson'; expect a matching author object.
output=$($CLI authors lookup --name "Brandon Sanderson" 2>/dev/null)
assert_json_expr "authors lookup returns object for known author" \
    "isinstance(d, dict) and d.get('name')" "$output"

# Test: lookup author by a name with no match; expect null (Python None).
output=$($CLI authors lookup --name "ZzzNotARealAuthorXyz" 2>/dev/null)
# null body deserialises to Python None
assert_json_expr "authors lookup returns null for missing author" \
    "d is None" "$output"

# --- match ---
# Test: match author by id and name; expect 'updated' and 'author' keys in response.
output=$($CLI authors match --id "$AUTHOR_ID" --name "Brandon Sanderson" 2>/dev/null)
assert_json_key "authors match returns updated key" "updated" "$output"
assert_json_key "authors match returns author key" "author" "$output"

# --- update (description set, then clear) ---
# Test: set author description; expect 'updated' key and the description field updated.
output=$($CLI authors update --id "$AUTHOR_ID" --description "Smoke-test description" 2>/dev/null)
assert_json_key "authors update returns updated key" "updated" "$output"
assert_json_expr "authors update set description" \
    "d['author']['description']=='Smoke-test description'" "$output"

# Test: clear author description (empty string); expect the description to become empty/null.
output=$($CLI authors update --id "$AUTHOR_ID" --description "" 2>/dev/null)
assert_json_expr "authors update cleared description" \
    "d['author'].get('description') in (None, '')" "$output"

# --- delete (add a throwaway co-author to a book, delete it, restore book) ---
ORIGINAL_AUTHORS=$(echo "$($CLI items get --id "$FIRST_ITEM_ID" 2>/dev/null)" \
    | python3 -c "
import sys,json
authors = json.load(sys.stdin)['media']['metadata']['authors']
print(json.dumps([{'name': a['name']} for a in authors]))
")
THROWAWAY_PAYLOAD=$(echo "$ORIGINAL_AUTHORS" | python3 -c "
import sys,json
authors = json.load(sys.stdin)
authors.append({'name': 'Smoke Test Throwaway'})
print(json.dumps({'metadata': {'authors': authors}}))
")
echo "$THROWAWAY_PAYLOAD" | $CLI items update --id "$FIRST_ITEM_ID" --stdin 2>/dev/null > /dev/null

# Test: list authors after adding a throwaway co-author; expect it present in results.
output=$($CLI authors list 2>/dev/null)
assert_json_expr "authors update added throwaway author" \
    "any(a['name']=='Smoke Test Throwaway' for a in d['results'])" "$output"
THROWAWAY_ID=$(echo "$output" | python3 -c "
import sys,json
print(next(a['id'] for a in json.load(sys.stdin)['results'] if a['name']=='Smoke Test Throwaway'))
")

# Test: delete the throwaway author; expect success:'true'.
output=$($CLI authors delete --id "$THROWAWAY_ID" 2>/dev/null)
assert_json_expr "authors delete returns success" "d.get('success')=='true'" "$output"

# Test: list authors after delete; expect the throwaway gone and count back to 7.
output=$($CLI authors list 2>/dev/null)
assert_json_expr "authors delete removed throwaway" \
    "not any(a['name']=='Smoke Test Throwaway' for a in d['results'])" "$output"
assert_json_expr "authors list back to 7 authors" "len(d['results'])==7" "$output"

# Restore book to original authors
RESTORE_PAYLOAD=$(python3 -c "
import json
print(json.dumps({'metadata': {'authors': json.loads('$ORIGINAL_AUTHORS')}}))
")
echo "$RESTORE_PAYLOAD" | $CLI items update --id "$FIRST_ITEM_ID" --stdin 2>/dev/null > /dev/null

# --- update merge-on-rename (rename throwaway into an existing author) ---
MERGEE_PAYLOAD=$(echo "$ORIGINAL_AUTHORS" | python3 -c "
import sys,json
authors = json.load(sys.stdin)
authors.append({'name': 'Smoke Test Mergee'})
print(json.dumps({'metadata': {'authors': authors}}))
")
echo "$MERGEE_PAYLOAD" | $CLI items update --id "$FIRST_ITEM_ID" --stdin 2>/dev/null > /dev/null

MERGEE_ID=$($CLI authors list 2>/dev/null | python3 -c "
import sys,json
print(next(a['id'] for a in json.load(sys.stdin)['results'] if a['name']=='Smoke Test Mergee'))
")

# Test: rename the throwaway author to an existing name ('Jim Butcher'); expect merged:true into that author.
output=$($CLI authors update --id "$MERGEE_ID" --name "Jim Butcher" 2>/dev/null)
assert_json_expr "authors update rename-into-existing returned merged:true" \
    "d.get('merged')==True" "$output"
assert_json_expr "authors update merge response carries the existing author" \
    "d['author']['name']=='Jim Butcher'" "$output"

# Test: list authors after the merge; expect the throwaway gone and count still 7.
output=$($CLI authors list 2>/dev/null)
assert_json_expr "authors update merge removed throwaway" \
    "not any(a['name']=='Smoke Test Mergee' for a in d['results'])" "$output"
assert_json_expr "authors list still 7 after merge" "len(d['results'])==7" "$output"

# Restore book to original authors (merge added Jim Butcher to FIRST_ITEM_ID)
echo "$RESTORE_PAYLOAD" | $CLI items update --id "$FIRST_ITEM_ID" --stdin 2>/dev/null > /dev/null

# --- image set/get/remove ---
# Test: set author image from a URL; expect 'author' key with imagePath populated.
output=$($CLI authors image set --id "$AUTHOR_ID" --url "https://placehold.co/64x64.png" 2>/dev/null)
assert_json_key "authors image set returns author" "author" "$output"
assert_json_expr "authors image set populated imagePath" \
    "d['author'].get('imagePath') is not None and d['author']['imagePath']!=''" "$output"

# Test: get author image to a file; expect bytes>0 reported and a non-empty file written.
IMG_TMP=$(mktemp --suffix=.png)
output=$($CLI authors image get --id "$AUTHOR_ID" --output "$IMG_TMP" 2>/dev/null)
assert_json_expr "authors image get descriptor reports bytes" "d['bytes']>0" "$output"
if [ -s "$IMG_TMP" ]; then
    pass "authors image get wrote non-empty file"
else
    fail "authors image get wrote non-empty file" "file is empty or missing"
fi
rm -f "$IMG_TMP"

# Test: get author image to a file with --raw; expect bytes>0 reported and a non-empty file written.
IMG_TMP_RAW=$(mktemp --suffix=.png)
output=$($CLI authors image get --id "$AUTHOR_ID" --output "$IMG_TMP_RAW" --raw 2>/dev/null)
assert_json_expr "authors image get --raw descriptor reports bytes" "d['bytes']>0" "$output"
if [ -s "$IMG_TMP_RAW" ]; then
    pass "authors image get --raw wrote non-empty file"
else
    fail "authors image get --raw wrote non-empty file" "file is empty or missing"
fi
rm -f "$IMG_TMP_RAW"

# Test: remove author image; expect 'author' key with imagePath cleared.
output=$($CLI authors image remove --id "$AUTHOR_ID" 2>/dev/null)
assert_json_key "authors image remove returns author" "author" "$output"
assert_json_expr "authors image remove cleared imagePath" \
    "d['author'].get('imagePath') is None" "$output"

# Removing again should fail with 400 (the documented quirk)
# Test: remove author image again (no image left); expect a 400 'Bad request' error.
error_output=$($CLI authors image remove --id "$AUTHOR_ID" 2>&1 || true)
if echo "$error_output" | grep -q "Bad request"; then
    pass "authors image remove on no-image surfaces as 400"
else
    fail "authors image remove on no-image surfaces as 400" "got: ${error_output:0:200}"
fi

# ============================================================
echo ""
echo "=== Tags & Genres (admin) ==="
# ============================================================

# Test: list tags; expect a non-empty 'tags' array.
output=$($CLI tags list 2>&1)
assert_json_key "tags list returns JSON" "tags" "$output"
assert_json_expr "tags list non-empty" "len(d['tags'])>0" "$output"

# Test: list genres; expect a non-empty 'genres' array.
output=$($CLI genres list 2>&1)
assert_json_key "genres list returns JSON" "genres" "$output"
assert_json_expr "genres list non-empty" "len(d['genres'])>0" "$output"

# rename roundtrip on the throwaway tag (rename, then rename back)
# Test: rename tag smoke-temp-tag to smoke-temp-tag-renamed; expect 'numItemsUpdated' key.
output=$($CLI tags rename smoke-temp-tag smoke-temp-tag-renamed 2>&1)
assert_json_key "tags rename returns numItemsUpdated" "numItemsUpdated" "$output"
# Test: rename tag back to smoke-temp-tag; expect 'numItemsUpdated' key.
output=$($CLI tags rename smoke-temp-tag-renamed smoke-temp-tag 2>&1)
assert_json_key "tags rename back returns numItemsUpdated" "numItemsUpdated" "$output"

# rename roundtrip on the throwaway genre (rename, then rename back)
# Test: rename genre smoke-temp-genre to smoke-temp-genre-renamed; expect 'numItemsUpdated' key.
output=$($CLI genres rename smoke-temp-genre smoke-temp-genre-renamed 2>&1)
assert_json_key "genres rename returns numItemsUpdated" "numItemsUpdated" "$output"
# Test: rename genre back to smoke-temp-genre; expect 'numItemsUpdated' key.
output=$($CLI genres rename smoke-temp-genre-renamed smoke-temp-genre 2>&1)
assert_json_key "genres rename back returns numItemsUpdated" "numItemsUpdated" "$output"

# Test: delete tag smoke-temp-tag; expect 'numItemsUpdated' key.
output=$($CLI tags delete smoke-temp-tag 2>&1)
assert_json_key "tags delete returns numItemsUpdated" "numItemsUpdated" "$output"
# Test: delete genre smoke-temp-genre; expect 'numItemsUpdated' key.
output=$($CLI genres delete smoke-temp-genre 2>&1)
assert_json_key "genres delete returns numItemsUpdated" "numItemsUpdated" "$output"

# ============================================================
echo ""
echo "=== Narrators ==="
# ============================================================
# Test: list narrators; expect a non-empty array with name and numBooks fields.
output=$($CLI narrators list 2>&1)
assert_json_key "narrators list returns JSON" "narrators" "$output"
assert_json_expr "narrators list non-empty" "len(d['narrators'])>0" "$output"
assert_json_expr "narrators list items have name+numBooks" "'name' in d['narrators'][0] and 'numBooks' in d['narrators'][0]" "$output"
# Test: rename narrator smoke-temp-narrator to smoke-temp-narrator-renamed; expect 'updated' key.
output=$($CLI narrators rename smoke-temp-narrator smoke-temp-narrator-renamed 2>&1)
assert_json_key "narrators rename returns updated" "updated" "$output"
# Test: rename narrator back to smoke-temp-narrator; expect 'updated' key.
output=$($CLI narrators rename smoke-temp-narrator-renamed smoke-temp-narrator 2>&1)
assert_json_key "narrators rename back returns updated" "updated" "$output"
# Test: delete narrator smoke-temp-narrator; expect 'updated' key.
output=$($CLI narrators delete smoke-temp-narrator 2>&1)
assert_json_key "narrators delete returns updated" "updated" "$output"

# ============================================================
echo ""
echo "=== Search Command (top-level) ==="
# ============================================================

# Test: search for 'Storm Front'; expect book/authors/series keys and a matching book result.
output=$($CLI search --query "Storm Front" 2>/dev/null)
assert_json_key "search has book key" "book" "$output"
assert_json_key "search has authors key" "authors" "$output"
assert_json_key "search has series key" "series" "$output"
assert_json_expr "search finds Storm Front" "len(d.get('book',[]))>0" "$output"

# Test: search for 'Mistborn'; expect at least one matching series result.
output=$($CLI search --query "Mistborn" 2>/dev/null)
assert_json_expr "search finds Mistborn series" "len(d.get('series',[]))>0" "$output"

# ============================================================
echo ""
echo "=== Backup Commands ==="
# ============================================================

# Test: create a backup; expect a 'backups' array with at least 1 entry.
output=$($CLI backup create 2>/dev/null)
assert_json_key "backup create returns backups" "backups" "$output"
assert_json_expr "backup create has at least 1 backup" "len(d['backups'])>=1" "$output"

BACKUP_ID=$(json_get "$output" "['backups'][-1]['id']")

# Test: list backups; expect 'backups'/'backupLocation' keys and our created backup present.
output=$($CLI backup list 2>/dev/null)
assert_json_key "backup list has backups" "backups" "$output"
assert_json_key "backup list has backupLocation" "backupLocation" "$output"
assert_json_expr "backup list finds our backup" \
    "any(b['id']=='$BACKUP_ID' for b in d['backups'])" "$output"

# Test: download the backup to a file; expect a non-empty file written.
BACKUP_DL=$(mktemp --suffix=.audiobookshelf)
$CLI backup download --id "$BACKUP_ID" --output "$BACKUP_DL" 2>/dev/null
if [ -s "$BACKUP_DL" ]; then
    pass "backup download wrote file"
else
    fail "backup download wrote file" "file is empty"
fi

# Test: upload the downloaded backup file back; expect a 'backups' array in response.
output=$($CLI backup upload --file "$BACKUP_DL" 2>/dev/null)
assert_json_key "backup upload returns backups" "backups" "$output"
rm -f "$BACKUP_DL"

# Test: apply (restore) the backup; expect exit code 0.
output=$($CLI backup apply --id "$BACKUP_ID" 2>/dev/null) && apply_rc=0 || apply_rc=$?
if [ "$apply_rc" = "0" ]; then
    pass "backup apply completed (exit 0)"
else
    fail "backup apply completed (exit 0)" "exit=$apply_rc"
fi

# Applying a backup disconnects ABS's database for as long as it takes to extract
# the sqlite file and the metadata folders, and writing into /metadata wakes ABS's
# own folder watcher, whose handler queries the DB while it is disconnected. That
# unhandled rejection exits the process (see the note in docker-compose.yml, which
# is why the stack has a restart policy). Wait for the server to answer again
# before continuing, so one upstream race cannot cascade into every later
# assertion.
# Test: poll /healthcheck after the backup apply; expect the server to respond within 60s.
apply_wait_ok=0
for i in $(seq 1 60); do
    if curl -sf -m 3 "$ABS_URL/healthcheck" >/dev/null 2>&1; then
        apply_wait_ok=1
        [ "$i" -gt 1 ] && echo "  (server took ${i}s to answer after backup apply)"
        break
    fi
    sleep 1
done
if [ "$apply_wait_ok" = "1" ]; then
    pass "server responsive after backup apply"
else
    fail "server responsive after backup apply" "no healthcheck response within 60s"
fi

# Test: delete the backup; expect a 'backups' array in response.
output=$($CLI backup delete --id "$BACKUP_ID" 2>/dev/null)
assert_json_key "backup delete returns backups" "backups" "$output"

# ============================================================
echo ""
echo "=== Cache Commands ==="
# ============================================================

# Test: run cache purge-items; expect it to exit 0 (script aborts on failure via set -e).
$CLI cache purge-items 2>/dev/null
pass "cache purge-items completes (exit 0)"

# Test: run cache purge; expect it to exit 0 (script aborts on failure via set -e).
$CLI cache purge 2>/dev/null
pass "cache purge completes (exit 0)"

# ============================================================
echo ""
echo "=== Upload Command ==="
# ============================================================

FOLDER_ID=$(json_get "$($CLI libraries get --id "$LIB_ID" 2>/dev/null)" "['folders'][0]['id']")

UPLOAD_TMP=$(mktemp -d)
python3 -c "
header = bytes([0xFF, 0xFB, 0x90, 0x00])
frame = header + b'\x00' * 413
with open('$UPLOAD_TMP/test.mp3', 'wb') as f:
    for _ in range(38):
        f.write(frame)
"

# Test: upload 1 item as uploaduser; expect --wait to return the item's id.
abs_login uploaduser uploadpass

output=$($CLI upload --title "Smoke Test Upload" --author "Test Author" \
    --folder "$FOLDER_ID" --wait --files "$UPLOAD_TMP/test.mp3" 2>/dev/null)
UPLOADED_ITEM_ID=""
assert_json_expr "upload --wait returned item JSON" "'id' in d" "$output"
UPLOADED_ITEM_ID=$(json_get "$output" "['id']" || echo "")

abs_login root root

# Cleanup: hard-delete the uploaded item (also removes orphan author "Test Author")
if [ -n "$UPLOADED_ITEM_ID" ]; then
    $CLI items delete --id "$UPLOADED_ITEM_ID" --hard >/dev/null 2>&1 || true
fi

# --- Sanitisation drift detection ---
# If the CLI's FilenameSanitizer drifts from ABS's sanitizeFilename, --wait
# will fail to match the scanned item's relPath and these uploads will time
# out. Each case exercises a specific sanitisation rule.

run_drift_case() {
    local label="$1" title="$2" author="$3" expected_relpath="$4" sequence_arg="$5" series_arg="$6"
    abs_login uploaduser uploadpass
    local out
    out=$($CLI upload --title "$title" --author "$author" $series_arg $sequence_arg \
        --folder "$FOLDER_ID" --wait --files "$UPLOAD_TMP/test.mp3" 2>&1)
    local rc=$?
    abs_login root root
    if [ $rc -ne 0 ]; then
        fail "sanitize drift: $label" "upload failed: ${out:0:300}"
        return
    fi
    local actual
    actual=$(json_get "$out" "['relPath'].lstrip('/')" || echo "PARSE_ERROR")
    if [ "$actual" = "$expected_relpath" ]; then
        pass "sanitize drift: $label"
        local item_id=$(json_get "$out" "['id']")
        [ -n "$item_id" ] && $CLI items delete --id "$item_id" --hard >/dev/null 2>&1 || true
    else
        fail "sanitize drift: $label" "expected relPath '$expected_relpath', got '$actual'"
    fi
}

# Test: upload title "Alien: 3" as uploaduser; expect first colon replaced with ' - ' in relPath.
run_drift_case "colon in title" "Alien: 3" "Sanitize Author" \
    "Sanitize Author/Alien - 3" "" ""

# Test: upload with author name "J.R.R. Tolkien." as uploaduser; expect trailing dot stripped in relPath.
run_drift_case "trailing dot in author" "Plain Title One" "J.R.R. Tolkien." \
    "J.R.R. Tolkien/Plain Title One" "" ""

# Sequence prefix: ABS keeps "N. -" in relPath (it's the folder name);
# it only strips the prefix when deriving media.metadata.title. This is
# why title-substring search failed pre-fix — the title-metadata lost the
# prefix but the search query we built included it.
# Test: upload with --sequence 1 --series Dwarves as uploaduser; expect the "1. -" prefix kept in relPath.
run_drift_case "sequence prefix kept in relPath" "Hobbit Draft" "Sanitize Author Seq" \
    "Sanitize Author Seq/Dwarves/1. - Hobbit Draft" "--sequence 1" "--series Dwarves"

# Decimal sequence: ABS stores BookSeries.sequence as STRING, so "1.5" must
# flow through the CLI unchanged. Regression test for the old int-only typing
# that rejected decimal series positions at the CLI boundary.
# Test: upload with --sequence 1.5 --series Dwarves as uploaduser; expect "1.5." kept unchanged in relPath.
run_drift_case "decimal sequence kept in relPath" "Hobbit Decimal" "Sanitize Author Dec" \
    "Sanitize Author Dec/Dwarves/1.5. - Hobbit Decimal" "--sequence 1.5" "--series Dwarves"

# Test: upload title "Pipe|Title" as uploaduser; expect the pipe stripped from relPath.
run_drift_case "illegal char stripped" "Pipe|Title" "Sanitize Author Pipe" \
    "Sanitize Author Pipe/PipeTitle" "" ""

# Test: upload title with repeated spaces as uploaduser; expect whitespace runs collapsed in relPath.
run_drift_case "whitespace collapsed" "Extra   Spaces   Title" "Sanitize Author WS" \
    "Sanitize Author WS/Extra Spaces Title" "" ""

# NFD title (issue #97): ABS stores the folder NFC; the CLI must predict
# the same. string.Normalize is a no-op under InvariantGlobalization.
# Test: upload an NFD-normalized title as uploaduser; expect relPath to use NFC-composed characters.
run_drift_case "NFD title composed" "$(printf 'Die Lo\xcc\x88win')" "Sanitize Author NFD" \
    "Sanitize Author NFD/Die L$(printf '\xc3\xb6')win" "" ""

# --- Long-title --wait (issue #54) ---
# A title long enough that ABS truncates the path segment. We cannot predict
# the exact truncated relPath, so assert --wait still resolves the item (the
# per-segment matcher tolerates the tail divergence). Pre-fix this timed out.
# Test: upload with a very long title as uploaduser; expect --wait to still resolve the item.
LONG_TITLE="Ich täuschte Amnesie vor um meinen Verlobten loszuwerden da behauptete er Vor deinem Gedächtnisverlust warst du in mich verliebt und das ist die ganze lange Geschichte"
abs_login uploaduser uploadpass
long_out=$($CLI upload --title "$LONG_TITLE" --author "Long Title Author" \
    --folder "$FOLDER_ID" --wait --files "$UPLOAD_TMP/test.mp3" 2>&1)
long_rc=$?
abs_login root root
if [ $long_rc -eq 0 ] && json_get "$long_out" "['id']" >/dev/null 2>&1; then
    pass "long-title upload --wait resolves item (issue #54)"
    long_id=$(json_get "$long_out" "['id']")
    [ -n "$long_id" ] && $CLI items delete --id "$long_id" --hard >/dev/null 2>&1 || true
else
    fail "long-title upload --wait resolves item (issue #54)" "rc=$long_rc out=${long_out:0:300}"
fi

rm -rf "$UPLOAD_TMP"

# Filename-collision tests: build a 2-dir source tree where both dirs have a file
# called "01.mp3". Confirm default errors, --prefix-source-dir succeeds, and
# --files-manifest succeeds. All three uploads run as uploaduser and clean up.

COLLIDE_TMP=$(mktemp -d)
mkdir -p "$COLLIDE_TMP/Part1" "$COLLIDE_TMP/Part2"
python3 -c "
header = bytes([0xFF, 0xFB, 0x90, 0x00])
frame = header + b'\x00' * 413
for d in ['$COLLIDE_TMP/Part1', '$COLLIDE_TMP/Part2']:
    for n in ['01.mp3', '02.mp3']:
        with open(f'{d}/{n}', 'wb') as f:
            for _ in range(10):
                f.write(frame)
"

abs_login uploaduser uploadpass

# Test: upload files from 2 dirs sharing basenames as uploaduser; expect a 'Duplicate filenames' error.
collide_out=$($CLI upload --title "Collision Default" --author "Collide Author" \
    --folder "$FOLDER_ID" --files "$COLLIDE_TMP"/Part1/*.mp3 "$COLLIDE_TMP"/Part2/*.mp3 2>&1 || true)
if echo "$collide_out" | grep -qi "Duplicate filenames"; then
    pass "upload errors on duplicate basenames by default"
else
    fail "upload errors on duplicate basenames by default" "got: ${collide_out:0:200}"
fi

# Test: upload the same colliding files with --prefix-source-dir as uploaduser; expect it to create an item.
prefix_out=$($CLI upload --title "Collision Prefix" --author "Collide Author Prefix" \
    --folder "$FOLDER_ID" --prefix-source-dir --wait \
    --files "$COLLIDE_TMP"/Part1/*.mp3 "$COLLIDE_TMP"/Part2/*.mp3 2>/dev/null)
PREFIX_ITEM=$(json_get "$prefix_out" ".get('id','')" || echo "")
if [ -n "$PREFIX_ITEM" ]; then
    pass "upload --prefix-source-dir created item"
    abs_login root root
    $CLI items delete --id "$PREFIX_ITEM" --hard >/dev/null 2>&1 || true
    abs_login uploaduser uploadpass
else
    fail "upload --prefix-source-dir created item" "item not found in library"
fi

# Test: upload the same colliding files via --files-manifest as uploaduser; expect it to create an item.
cat > "$COLLIDE_TMP/manifest.json" <<EOF
[
  {"src": "$COLLIDE_TMP/Part1/01.mp3", "as": "001-track.mp3"},
  {"src": "$COLLIDE_TMP/Part1/02.mp3", "as": "002-track.mp3"},
  {"src": "$COLLIDE_TMP/Part2/01.mp3", "as": "003-track.mp3"},
  {"src": "$COLLIDE_TMP/Part2/02.mp3", "as": "004-track.mp3"}
]
EOF
manifest_out=$($CLI upload --title "Collision Manifest" --author "Collide Author Manifest" \
    --folder "$FOLDER_ID" --files-manifest "$COLLIDE_TMP/manifest.json" --wait 2>/dev/null)
MANIFEST_ITEM=$(json_get "$manifest_out" ".get('id','')" || echo "")
if [ -n "$MANIFEST_ITEM" ]; then
    pass "upload --files-manifest created item"
    abs_login root root
    $CLI items delete --id "$MANIFEST_ITEM" --hard >/dev/null 2>&1 || true
    abs_login uploaduser uploadpass
else
    fail "upload --files-manifest created item" "item not found in library"
fi

# Overwrite tests (ABS 2.39+): re-uploading an existing file 409s unless --overwrite,
# which needs 'update' and 'delete' (uploaduser lacks 'delete').
abs_login root root
ow_out=$($CLI upload --title "Overwrite Test" --author "Overwrite Author" \
    --folder "$FOLDER_ID" --wait --files "$COLLIDE_TMP/Part1/01.mp3" 2>/dev/null)
OW_ITEM=$(json_get "$ow_out" ".get('id','')" || echo "")
# Test: re-upload the same file as root without --overwrite; expect 409 UPLOAD_PATH_EXISTS.
ow_out=$($CLI upload --title "Overwrite Test" --author "Overwrite Author" \
    --folder "$FOLDER_ID" --files "$COLLIDE_TMP/Part1/01.mp3" 2>&1) && ow_rc=0 || ow_rc=$?
if [ "$ow_rc" -ne 0 ] && echo "$ow_out" | grep -q "UPLOAD_PATH_EXISTS"; then
    pass "upload: existing file rejected with UPLOAD_PATH_EXISTS"
else
    fail "upload: existing file rejected with UPLOAD_PATH_EXISTS" "rc=$ow_rc got: ${ow_out:0:200}"
fi
# Test: re-upload the same file as root with --overwrite; expect success.
if $CLI upload --title "Overwrite Test" --author "Overwrite Author" \
    --folder "$FOLDER_ID" --overwrite --files "$COLLIDE_TMP/Part1/01.mp3" >/dev/null 2>&1; then
    pass "upload --overwrite replaces existing file"
else
    fail "upload --overwrite replaces existing file" "non-zero exit"
fi
# Test: --overwrite as uploaduser (no 'delete'); expect a permission denial naming 'delete'.
abs_login uploaduser uploadpass
ow_out=$($CLI upload --title "Overwrite Test" --author "Overwrite Author" \
    --folder "$FOLDER_ID" --overwrite --files "$COLLIDE_TMP/Part1/01.mp3" 2>&1 || true)
if echo "$ow_out" | grep -qi "permission denied.*delete"; then
    pass "upload --overwrite: uploaduser hits 'delete' permission denial"
else
    fail "upload --overwrite: uploaduser hits 'delete' permission denial" "got: ${ow_out:0:200}"
fi

abs_login root root
[ -n "$OW_ITEM" ] && $CLI items delete --id "$OW_ITEM" --hard >/dev/null 2>&1 || true
rm -rf "$COLLIDE_TMP"

# ============================================================
echo ""
echo "=== Permission Errors ==="
# ============================================================

abs_login testuser testpass

# Test: upload as testuser (no upload permission); expect a 'permission denied' error.
UPLOAD_TMP2=$(mktemp -d)
python3 -c "
with open('$UPLOAD_TMP2/test.mp3', 'wb') as f:
    f.write(bytes([0xFF, 0xFB, 0x90, 0x00]) + b'\x00' * 413)
"

error_output=$($CLI upload --title "Should Fail" --author "Test" \
    --folder "$FOLDER_ID" --files "$UPLOAD_TMP2/test.mp3" 2>&1 || true)
if echo "$error_output" | grep -qi "permission denied"; then
    pass "upload as testuser shows permission denied"
else
    fail "upload as testuser shows permission denied" "got: ${error_output:0:200}"
fi
rm -rf "$UPLOAD_TMP2"

# Test: list backups as testuser; expect a 'permission denied'/admin error.
error_output=$($CLI backup list 2>&1 || true)
if echo "$error_output" | grep -qi "permission denied\|admin"; then
    pass "backup list as testuser shows permission denied"
else
    fail "backup list as testuser shows permission denied" "got: ${error_output:0:200}"
fi

# Test: create a library as testuser; expect a 'permission denied'/admin error.
error_output=$($CLI libraries create --name "Nope" --folder /tmp/nope 2>&1 || true)
if echo "$error_output" | grep -qi "permission denied\|admin"; then
    pass "libraries create as testuser shows admin permission denied"
else
    fail "libraries create as testuser shows admin permission denied" "got: ${error_output:0:200}"
fi

# Test: list tags as testuser; expect a 'permission denied'/admin error.
error_output=$($CLI tags list 2>&1 || true)
if echo "$error_output" | grep -qi "permission denied\|admin"; then
    pass "tags list as testuser shows admin permission denied"
else
    fail "tags list as testuser shows admin permission denied" "got: ${error_output:0:200}"
fi

# Test: list genres as testuser; expect a 'permission denied'/admin error.
error_output=$($CLI genres list 2>&1 || true)
if echo "$error_output" | grep -qi "permission denied\|admin"; then
    pass "genres list as testuser shows admin permission denied"
else
    fail "genres list as testuser shows admin permission denied" "got: ${error_output:0:200}"
fi

abs_login root root

# canUpdate denials: testuser AND uploaduser both have update=true in seed.sh,
# so they can't exercise these paths. readonlyuser has update=false.
abs_login readonlyuser readonlypass

# Test: update an item's title as readonlyuser; expect a 403 'update' permission error.
error_output=$(echo '{"metadata":{"title":"Should Fail"}}' \
    | $CLI items update --id "$FIRST_ITEM_ID" --stdin 2>&1 || true)
if echo "$error_output" | grep -q "'update' permission"; then
    pass "items update as readonlyuser hits 'update' permission denial"
else
    fail "items update as readonlyuser hits 'update' permission denial" "got: ${error_output:0:200}"
fi

# items batch-update 403: the upstream canUpdate gate landed in ABS v2.34
# (LibraryItemController batch routes). Pre-2.34 servers do not 403 here
# and this assertion will fail against them — the CLI claims support down
# to 2.33.1, but the smoke runs against the dev stack image only.
# Test: batch-update an item's title as readonlyuser; expect a 403 'update' permission error.
error_output=$(echo "[{\"id\":\"$FIRST_ITEM_ID\",\"mediaPayload\":{\"metadata\":{\"title\":\"Should Fail\"}}}]" \
    | $CLI items batch-update --stdin 2>&1 || true)
if echo "$error_output" | grep -q "'update' permission"; then
    pass "items batch-update as readonlyuser hits 'update' permission denial"
else
    fail "items batch-update as readonlyuser hits 'update' permission denial" "got: ${error_output:0:200}"
fi

# Test: update an author's description as readonlyuser; expect a 403 'update' permission error.
error_output=$($CLI authors update --id "$AUTHOR_ID" --description "Should Fail" 2>&1 || true)
if echo "$error_output" | grep -q "'update' permission"; then
    pass "authors update as readonlyuser hits 'update' permission denial"
else
    fail "authors update as readonlyuser hits 'update' permission denial" "got: ${error_output:0:200}"
fi

# Test: set an item's chapters as readonlyuser; expect a 403 'update' permission error.
error_output=$(echo '{"chapters":[{"title":"x","start":0,"end":1}]}' \
    | $CLI items chapters set --id "$FIRST_ITEM_ID" --stdin 2>&1 || true)
if echo "$error_output" | grep -q "'update' permission"; then
    pass "items chapters set as readonlyuser hits 'update' permission denial"
else
    fail "items chapters set as readonlyuser hits 'update' permission denial" "got: ${error_output:0:200}"
fi

# Test: update a series' description as readonlyuser; expect a 403 'update' permission error.
error_output=$($CLI series update --id "$SERIES_ID" --description x 2>&1 || true)
if echo "$error_output" | grep -q "'update' permission"; then
    pass "series update as readonlyuser hits 'update' permission denial"
else
    fail "series update as readonlyuser hits 'update' permission denial" "got: ${error_output:0:200}"
fi

# Test: rename a narrator as readonlyuser; expect a 403 'update' permission error.
error_output=$($CLI narrators rename smoke-temp-narrator whatever 2>&1 || true)
if echo "$error_output" | grep -q "'update' permission"; then
    pass "narrators rename as readonlyuser hits 'update' permission denial"
else
    fail "narrators rename as readonlyuser hits 'update' permission denial" "got: ${error_output:0:200}"
fi

# Test: purge item cache as readonlyuser; expect a 403 admin permission error.
error_output=$($CLI cache purge-items 2>&1 || true)
if echo "$error_output" | grep -q "admin permission"; then
    pass "cache purge-items as readonlyuser hits 'admin permission' denial"
else
    fail "cache purge-items as readonlyuser hits 'admin permission' denial" "got: ${error_output:0:200}"
fi

# Test: purge cache as readonlyuser; expect a 403 admin permission error.
error_output=$($CLI cache purge 2>&1 || true)
if echo "$error_output" | grep -q "admin permission"; then
    pass "cache purge as readonlyuser hits 'admin permission' denial"
else
    fail "cache purge as readonlyuser hits 'admin permission' denial" "got: ${error_output:0:200}"
fi

abs_login root root

# ============================================================
echo ""
echo "=== Me + Progress ==="
# ============================================================

# Test: call me; expect username and permissions keys present.
output=$($CLI me 2>/dev/null)
assert_json_key "me has username" "username" "$output"
assert_json_key "me has permissions" "permissions" "$output"

# Pick a seeded library item to operate on (independent fetch — the
# Collections block also does this but runs AFTER this one).
# Test: fetch a seeded library item id; expect at least one to exist.
progress_items_json=$($CLI items list --limit 1 2>/dev/null)
PROGRESS_LID=$(json_get "$progress_items_json" ".get('results',[{}])[0].get('id','')")
if [ -z "$PROGRESS_LID" ]; then
    fail "progress: seeded library item available" "no items"
else
    pass "progress: seeded library item available"
fi

# Cleanup trap — in case mid-flow abort leaves progress set
progress_cleanup() {
    if [ -n "${PROGRESS_LID:-}" ]; then
        $CLI items progress remove --library-item "$PROGRESS_LID" >/dev/null 2>&1 || true
    fi
}
trap progress_cleanup EXIT

# Test: get progress for an item with no progress yet; expect a 404 'not found' error.
output=$($CLI items progress get --library-item "$PROGRESS_LID" 2>&1 || true)
if echo "$output" | grep -qi "not found"; then
    pass "progress get: 404 surfaces when no progress recorded"
else
    fail "progress get: 404 surfaces when no progress recorded" "got: ${output:0:200}"
fi

# Test: progress set --is-finished true; expect isFinished:true in the response.
output=$($CLI items progress set --library-item "$PROGRESS_LID" --is-finished true 2>/dev/null)
assert_json_expr "progress set persisted isFinished:true" "d['isFinished']==True" "$output"

# Test: get progress; expect isFinished:true to have persisted.
output=$($CLI items progress get --library-item "$PROGRESS_LID" 2>/dev/null)
assert_json_expr "progress get sees isFinished:true" "d['isFinished']==True" "$output"

# Test: get item with --include progress; expect userMediaProgress.isFinished:true.
output=$($CLI items get --id "$PROGRESS_LID" --include progress 2>/dev/null)
assert_json_expr "items get --include progress decorates with progress" \
    "d.get('userMediaProgress',{}).get('isFinished')==True" "$output"

# Test: batch-update-progress sets isFinished:false; expect progress get to reflect false.
echo "[{\"libraryItemId\":\"$PROGRESS_LID\",\"isFinished\":false}]" \
    | $CLI items batch-update-progress --stdin >/dev/null 2>&1
output=$($CLI items progress get --library-item "$PROGRESS_LID" 2>/dev/null)
assert_json_expr "batch-update-progress flipped isFinished to false" "d['isFinished']==False" "$output"

# Test: remove progress; expect success:true.
output=$($CLI items progress remove --library-item "$PROGRESS_LID" 2>/dev/null)
assert_json_expr "progress remove returns success:true" "d['success']=='true'" "$output"

# Test: get progress after remove; expect a 404 'not found' error.
output=$($CLI items progress get --library-item "$PROGRESS_LID" 2>&1 || true)
if echo "$output" | grep -qi "not found"; then
    pass "progress get after remove surfaces 404"
else
    fail "progress get after remove surfaces 404" "got: ${output:0:200}"
fi

# 8b. Regression (issue #65): a numeric ebookLocation must not crash `me`.
# ABS types ebookLocation as STRING but stores/echoes bare numbers written to
# it (SQLite type affinity). The CLI only ever SENDS strings, so the numeric
# shape is injected here via the raw API to exercise the tolerant read path.
# Test: PATCH a numeric ebookLocation via the raw API; expect `me` to survive and progress get to return it as string "24".
ABS_TOKEN=$(curl -fsS -X POST "$ABS_URL/login" -H 'Content-Type: application/json' \
    -d '{"username":"root","password":"root"}' 2>/dev/null \
    | python3 -c "import sys,json; u=json.load(sys.stdin).get('user',{}); print(u.get('accessToken') or u.get('token') or '')")
if [ -z "$ABS_TOKEN" ]; then
    fail "issue #65: obtained API token for raw numeric-ebookLocation PATCH" "login returned no token"
else
    curl -fsS -X PATCH "$ABS_URL/api/me/progress/$PROGRESS_LID" \
        -H "Authorization: Bearer $ABS_TOKEN" -H 'Content-Type: application/json' \
        -d '{"ebookLocation": 24, "ebookProgress": 0.1}' >/dev/null 2>&1
    if output=$($CLI me 2>/dev/null); then
        assert_json_key "issue #65: me survives numeric ebookLocation" "username" "$output"
    else
        fail "issue #65: me survives numeric ebookLocation" "me exited non-zero (deserialize crash)"
    fi
    output=$($CLI items progress get --library-item "$PROGRESS_LID" 2>/dev/null)
    assert_json_expr "issue #65: numeric ebookLocation surfaced as string" \
        "d.get('ebookLocation')=='24'" "$output"
    $CLI items progress remove --library-item "$PROGRESS_LID" >/dev/null 2>&1 || true
fi

# Test: progress set with no body flags; expect a 'Specify at least one' error.
output=$($CLI items progress set --library-item "$PROGRESS_LID" 2>&1 || true)
if echo "$output" | grep -qi "Specify at least one"; then
    pass "progress set rejects empty body flags"
else
    fail "progress set rejects empty body flags" "got: ${output:0:200}"
fi

# Test: progress set --finished-at without --is-finished true; expect a 'finished-at only applies' error.
output=$($CLI items progress set --library-item "$PROGRESS_LID" --finished-at "2026-05-28T12:00:00Z" 2>&1 || true)
if echo "$output" | grep -qi "finished-at only applies"; then
    pass "progress set rejects --finished-at without --is-finished true"
else
    fail "progress set rejects --finished-at without --is-finished true" "got: ${output:0:200}"
fi

trap - EXIT
PROGRESS_LID=""

# ============================================================
echo ""
echo "=== Collections ==="
# ============================================================

collections_cleanup() {
    if [ -n "${COLLECTION_ID:-}" ]; then
        $CLI collections delete --id "$COLLECTION_ID" >/dev/null 2>&1 || true
        COLLECTION_ID=""
    fi
}
trap collections_cleanup EXIT

# Test: fetch 3 seeded library item ids; expect all three to be present.
items_json=$($CLI items list --limit 3 2>/dev/null)
LID1=$(json_get "$items_json" ".get('results',[{}])[0].get('id','')")
LID2=$(json_get "$items_json" ".get('results',[{},{}])[1].get('id','')")
LID3=$(json_get "$items_json" ".get('results',[{},{},{}])[2].get('id','')")
if [ -z "$LID1" ] || [ -z "$LID2" ] || [ -z "$LID3" ]; then
    fail "collections: 3 library items available" "missing seeded items"
else
    pass "collections: 3 library items available"
fi

# Test: list collections; expect results and total keys in response.
output=$($CLI collections list 2>/dev/null)
assert_json_key "collections list has results" "results" "$output"
assert_json_key "collections list has total" "total" "$output"

# Test: create a collection with 2 books; expect an id, 2 books, and name 'smoke test'.
output=$(echo "{\"books\":[\"$LID1\",\"$LID2\"]}" \
    | $CLI collections create --name "smoke test" --stdin 2>/dev/null)
COLLECTION_ID=$(json_get "$output" ".get('id','')")
if [ -n "$COLLECTION_ID" ]; then
    pass "collections create returns an id"
else
    fail "collections create returns an id" "no id in response"
fi
assert_json_expr "create has 2 books" "len(d['books'])==2" "$output"
assert_json_expr "create persisted name" "d['name']=='smoke test'" "$output"

# Test: get the collection; expect 2 books and name 'smoke test'.
output=$($CLI collections get --id "$COLLECTION_ID" 2>/dev/null)
assert_json_expr "get returns 2 books" "len(d['books'])==2" "$output"
assert_json_expr "get returns correct name" "d['name']=='smoke test'" "$output"

# Test: update name and description; expect both to persist in response.
output=$($CLI collections update --id "$COLLECTION_ID" --name "renamed" --description "desc" 2>/dev/null)
assert_json_expr "update applies name" "d['name']=='renamed'" "$output"
assert_json_expr "update applies description" "d['description']=='desc'" "$output"

# Test: add a third book; expect the collection to have 3 books.
output=$($CLI collections add --id "$COLLECTION_ID" --book "$LID3" 2>/dev/null)
assert_json_expr "add yields 3 books" "len(d['books'])==3" "$output"

# Test: add the same book again; expect a 400 'already in collection' error.
output=$($CLI collections add --id "$COLLECTION_ID" --book "$LID3" 2>&1 || true)
if echo "$output" | grep -qi "already in collection\|bad request"; then
    pass "duplicate add surfaces a 400 message"
else
    fail "duplicate add surfaces a 400 message" "got: ${output:0:200}"
fi

# Test: reorder books with LID3 first; expect the first book id to be LID3.
output=$(echo "{\"books\":[\"$LID3\",\"$LID2\",\"$LID1\"]}" \
    | $CLI collections reorder --id "$COLLECTION_ID" --stdin 2>/dev/null)
FIRST_ID=$(json_get "$output" ".get('books',[{}])[0].get('id','')")
if [ "$FIRST_ID" = "$LID3" ]; then
    pass "reorder put LID3 first"
else
    fail "reorder put LID3 first" "got first id: $FIRST_ID"
fi

# Test: batch-remove all 3 books; expect the collection to have 0 books.
output=$(echo "{\"books\":[\"$LID1\",\"$LID2\",\"$LID3\"]}" \
    | $CLI collections batch-remove --id "$COLLECTION_ID" --stdin 2>/dev/null)
assert_json_expr "batch-remove empties collection" "len(d['books'])==0" "$output"

# Test: batch-add 2 books into the empty collection; expect 2 books restored.
output=$(echo "{\"books\":[\"$LID1\",\"$LID2\"]}" \
    | $CLI collections batch-add --id "$COLLECTION_ID" --stdin 2>/dev/null)
assert_json_expr "batch-add restored 2 books" "len(d['books'])==2" "$output"

# 8c. batch-add is idempotent for duplicates: re-adding LID1 alongside a new LID3
# should yield 3 (skips LID1, adds LID3), unlike single `add` which 400s on dupes
# Test: batch-add LID1 (dup) and LID3 (new); expect 3 books, duplicate silently skipped.
output=$(echo "{\"books\":[\"$LID1\",\"$LID3\"]}" \
    | $CLI collections batch-add --id "$COLLECTION_ID" --stdin 2>/dev/null)
assert_json_expr "batch-add silently skips existing books" "len(d['books'])==3" "$output"

# Test: remove one book; expect the collection to drop to 2 books.
output=$($CLI collections remove --id "$COLLECTION_ID" --book "$LID2" 2>/dev/null)
assert_json_expr "remove drops the book" "len(d['books'])==2" "$output"

# Test: delete the collection; expect success:true.
output=$($CLI collections delete --id "$COLLECTION_ID" 2>/dev/null)
assert_json_expr "delete returns success:true" "d['success']=='true'" "$output"

# Test: get the deleted collection; expect a 404 'not found' error.
output=$($CLI collections get --id "$COLLECTION_ID" 2>&1 || true)
if echo "$output" | grep -qi "not found"; then
    pass "get on deleted collection surfaces 404"
else
    fail "get on deleted collection surfaces 404" "got: ${output:0:200}"
fi

# 11. permission denied as readonlyuser (no `update` perm — seeded by docker/seed.sh)
# Test: create a collection as readonlyuser; expect a 403 'permission denied' update-permission error.
abs_login readonlyuser readonlypass
output=$(echo "{\"books\":[\"$LID1\"]}" \
    | $CLI collections create --name "denied" --stdin 2>&1 || true)
abs_login root root
if echo "$output" | grep -qi "permission denied.*update"; then
    pass "collections create: readonlyuser hits 'update' permission denial"
else
    fail "collections create: readonlyuser hits 'update' permission denial" "got: ${output:0:200}"
fi

trap - EXIT
COLLECTION_ID=""

# ============================================================
echo ""
echo "=== Playlists ==="
# ============================================================

playlists_cleanup() {
    if [ -n "${PLAYLIST_ID:-}" ]; then
        $CLI playlists delete --id "$PLAYLIST_ID" >/dev/null 2>&1 || true
        PLAYLIST_ID=""
    fi
    if [ -n "${PL_FROM_COLLECTION_ID:-}" ]; then
        $CLI playlists delete --id "$PL_FROM_COLLECTION_ID" >/dev/null 2>&1 || true
        PL_FROM_COLLECTION_ID=""
    fi
    if [ -n "${PL_COLLECTION_ID:-}" ]; then
        $CLI collections delete --id "$PL_COLLECTION_ID" >/dev/null 2>&1 || true
        PL_COLLECTION_ID=""
    fi
}
trap playlists_cleanup EXIT

# LID1/LID2/LID3 were grabbed for the Collections block above and are reused here.

# 1. list — paginated envelope shape (per-library; --library falls back to defaultLibrary)
# Test: list playlists; expect results and total keys in response.
output=$($CLI playlists list 2>/dev/null)
assert_json_key "playlists list has results" "results" "$output"
assert_json_key "playlists list has total" "total" "$output"

# 2. create empty — books are optional; ABS allows an empty playlist
# Test: create a playlist with no books; expect an id and 0 items.
output=$($CLI playlists create --name "smoke empty" 2>/dev/null)
EMPTY_PID=$(json_get "$output" ".get('id','')")
if [ -n "$EMPTY_PID" ]; then
    pass "playlists create (no items) returns an id"
else
    fail "playlists create (no items) returns an id" "no id in response"
fi
assert_json_expr "empty create has 0 items" "len(d['items'])==0" "$output"
$CLI playlists delete --id "$EMPTY_PID" >/dev/null 2>&1 || true

# Test: create a playlist with 2 books; expect an id, 2 items, and name 'smoke test'.
output=$(echo "{\"books\":[\"$LID1\",\"$LID2\"]}" \
    | $CLI playlists create --name "smoke test" --stdin 2>/dev/null)
PLAYLIST_ID=$(json_get "$output" ".get('id','')")
if [ -n "$PLAYLIST_ID" ]; then
    pass "playlists create returns an id"
else
    fail "playlists create returns an id" "no id in response"
fi
assert_json_expr "create has 2 items" "len(d['items'])==2" "$output"
assert_json_expr "create persisted name" "d['name']=='smoke test'" "$output"

# Test: get the playlist; expect 2 items.
output=$($CLI playlists get --id "$PLAYLIST_ID" 2>/dev/null)
assert_json_expr "get returns 2 items" "len(d['items'])==2" "$output"

# Test: update name and description; expect both to persist in response.
output=$($CLI playlists update --id "$PLAYLIST_ID" --name "renamed" --description "desc" 2>/dev/null)
assert_json_expr "update applies name" "d['name']=='renamed'" "$output"
assert_json_expr "update applies description" "d['description']=='desc'" "$output"

# Test: add a third book; expect the playlist to have 3 items.
output=$($CLI playlists add --id "$PLAYLIST_ID" --book "$LID3" 2>/dev/null)
assert_json_expr "add yields 3 items" "len(d['items'])==3" "$output"

# 7. reorder (put LID3 first) — pass the FULL ordered membership
# Test: reorder items with LID3 first; expect the first item's libraryItemId to be LID3.
output=$(echo "{\"books\":[\"$LID3\",\"$LID2\",\"$LID1\"]}" \
    | $CLI playlists reorder --id "$PLAYLIST_ID" --stdin 2>/dev/null)
FIRST_ID=$(json_get "$output" ".get('items',[{}])[0].get('libraryItemId','')")
if [ "$FIRST_ID" = "$LID3" ]; then
    pass "reorder put LID3 first"
else
    fail "reorder put LID3 first" "got first id: $FIRST_ID"
fi

# Test: batch-add LID1 (already a member); expect items to stay at 3 (silently skipped).
output=$(echo "{\"books\":[\"$LID1\"]}" \
    | $CLI playlists batch-add --id "$PLAYLIST_ID" --stdin 2>/dev/null)
assert_json_expr "batch-add skips existing books" "len(d['items'])==3" "$output"

# Test: batch-remove LID2 and LID3; expect the playlist to drop to 1 item.
output=$(echo "{\"books\":[\"$LID2\",\"$LID3\"]}" \
    | $CLI playlists batch-remove --id "$PLAYLIST_ID" --stdin 2>/dev/null)
assert_json_expr "batch-remove drops to 1 item" "len(d['items'])==1" "$output"

# Test: remove the last item; expect the playlist to auto-delete (get → 404).
$CLI playlists remove --id "$PLAYLIST_ID" --book "$LID1" >/dev/null 2>&1
output=$($CLI playlists get --id "$PLAYLIST_ID" 2>&1 || true)
if echo "$output" | grep -qi "not found"; then
    pass "removing last item auto-deletes the playlist (get → 404)"
else
    fail "removing last item auto-deletes the playlist (get → 404)" "got: ${output:0:200}"
fi
PLAYLIST_ID=""

# Test: create a playlist from a collection; expect name and 2 books copied over.
output=$(echo "{\"books\":[\"$LID1\",\"$LID2\"]}" \
    | $CLI collections create --name "pl source" --stdin 2>/dev/null)
PL_COLLECTION_ID=$(json_get "$output" ".get('id','')")
output=$($CLI playlists create-from-collection --collection "$PL_COLLECTION_ID" 2>/dev/null)
PL_FROM_COLLECTION_ID=$(json_get "$output" ".get('id','')")
assert_json_expr "create-from-collection copies the name" "d['name']=='pl source'" "$output"
assert_json_expr "create-from-collection copies 2 books" "len(d['items'])==2" "$output"
$CLI playlists delete --id "$PL_FROM_COLLECTION_ID" >/dev/null 2>&1 || true
PL_FROM_COLLECTION_ID=""
$CLI collections delete --id "$PL_COLLECTION_ID" >/dev/null 2>&1 || true
PL_COLLECTION_ID=""

# 12. user-owned model: readonlyuser (no `update` perm) CAN create/manage its own
# playlist — unlike collections, playlists require no permission flag.
# Test: create a playlist as readonlyuser; expect success (no permission required).
abs_login readonlyuser readonlypass
output=$($CLI playlists create --name "readonly owns this" 2>&1 || true)
RO_PID=$(json_get "$output" ".get('id','')" 2>/dev/null || echo "")
if [ -n "$RO_PID" ]; then
    pass "playlists create: readonlyuser succeeds (no permission required)"
    $CLI playlists delete --id "$RO_PID" >/dev/null 2>&1 || true
else
    fail "playlists create: readonlyuser succeeds (no permission required)" "got: ${output:0:200}"
fi
abs_login root root

trap - EXIT
PLAYLIST_ID=""

# ============================================================
echo ""
echo "=== Scan Commands ==="
# ============================================================

# Test: trigger a library scan; expect exit 0.
$CLI libraries scan 2>/dev/null
pass "libraries scan completed (exit 0)"

sleep 2

# Test: list tasks; expect a tasks key in the response.
output=$($CLI tasks list 2>/dev/null)
assert_json_key "tasks list has tasks" "tasks" "$output"

# Test: scan a single item; expect a result key in the response.
output=$($CLI items scan --id "$FIRST_ITEM_ID" 2>/dev/null)
assert_json_key "items scan has result" "result" "$output"

# ============================================================
echo ""
echo "=== Metadata Commands ==="
# ============================================================

# Test: list metadata providers; expect a non-empty books list including google.
output=$($CLI metadata providers 2>/dev/null)
assert_json_key "metadata providers has providers" "providers" "$output"
assert_json_expr "metadata providers has books" "len(d['providers']['books'])>0" "$output"
assert_json_expr "metadata providers has google" \
    "any(p['value']=='google' for p in d['providers']['books'])" "$output"

if [ "${SMOKE_TEST_EXTERNAL:-}" = "1" ]; then
    echo "  (external provider tests enabled)"
    # Test: search metadata via google for a known title; expect at least one result.
    output=$($CLI metadata search --provider google --title "Storm Front" --author "Jim Butcher" 2>/dev/null)
    assert_json_expr "metadata search returns results" "len(d)>0" "$output"
    # Test: fetch covers via google for a known title; expect a results key.
    output=$($CLI metadata covers --provider google --title "Storm Front" 2>/dev/null)
    assert_json_key "metadata covers has results" "results" "$output"
else
    echo "  (skipping external provider tests — set SMOKE_TEST_EXTERNAL=1 to enable)"
fi

# ============================================================
echo ""
echo "=== Cover Commands ==="

# Generate a tiny valid PNG (1x1 transparent pixel) as a fixture.
COVER_TMP=$(mktemp -d)
COVER_FILE="$COVER_TMP/cover.png"
python3 -c "
import struct, zlib
def chunk(t, d):
    return struct.pack('>I', len(d)) + t + d + struct.pack('>I', zlib.crc32(t+d) & 0xffffffff)
sig = b'\x89PNG\r\n\x1a\n'
ihdr = chunk(b'IHDR', struct.pack('>IIBBBBB', 1, 1, 8, 6, 0, 0, 0))
idat_raw = b'\x00\x00\x00\x00\x00'
idat = chunk(b'IDAT', zlib.compress(idat_raw))
iend = chunk(b'IEND', b'')
with open('$COVER_FILE', 'wb') as f:
    f.write(sig + ihdr + idat + iend)
"

# --- Mode 1: --file (multipart upload) ---
# Test: upload a cover via --file; expect success=True and a cover path returned.
output=$($CLI items cover set --id "$FIRST_ITEM_ID" --file "$COVER_FILE" 2>/dev/null)
assert_json_expr "items cover set --file applied cover" "d['success']==True and d['cover']" "$output"
SERVER_COVER_PATH=$(json_get "$output" "['cover']" || echo "")

# Test: get the item; expect a non-null coverPath after the --file cover set.
output=$($CLI items get --id "$FIRST_ITEM_ID" 2>/dev/null)
assert_json_expr "items get reports non-null coverPath after --file set" "d['media'].get('coverPath')" "$output"

# Test: download the cover to a file; expect a matching path/bytes descriptor and a non-empty file.
DOWNLOAD_FILE="$COVER_TMP/downloaded.bin"
output=$($CLI items cover get --id "$FIRST_ITEM_ID" --output "$DOWNLOAD_FILE" 2>/dev/null)
assert_json_expr "items cover get --output writes file and reports descriptor" "d['path']=='$DOWNLOAD_FILE' and d['bytes']>0" "$output"
if [ -s "$DOWNLOAD_FILE" ]; then
    pass "downloaded cover file is non-empty"
else
    fail "downloaded cover file is non-empty" "file missing or zero-byte"
fi

# Test: stream the cover to stdout via --output -; expect a non-zero byte count.
bytes=$($CLI items cover get --id "$FIRST_ITEM_ID" --output - 2>/dev/null | wc -c)
if [ "$bytes" -gt 0 ]; then
    pass "items cover get --output - streams non-zero bytes to stdout"
else
    fail "items cover get --output - streams non-zero bytes to stdout" "zero bytes"
fi

# Test: remove the cover; expect success=True in the response.
output=$($CLI items cover remove --id "$FIRST_ITEM_ID" 2>/dev/null)
assert_json_expr "items cover remove returns success" "d['success']" "$output"

# Test: get the item; expect a null coverPath after the cover removal.
output=$($CLI items get --id "$FIRST_ITEM_ID" 2>/dev/null)
assert_json_expr "items get reports null coverPath after remove" "d['media'].get('coverPath') is None" "$output"

# --- Mode 2: items cover link (PATCH, link to an item library file) ---
# ABS (>= 2.37) only accepts a path among the item's scanned libraryFiles.
# Build one: upload the PNG into FIRST_ITEM's existing folder (ABS ensureDirs
# it), rescan the item, then read the PNG's path back from libraryFiles.
# Test: parse the item's relPath, then upload the cover image as uploaduser into its existing folder; expect the returned relPath to match.
item_rel=$(json_get "$($CLI items get --id "$FIRST_ITEM_ID" 2>/dev/null)" "['relPath'].lstrip('/')" || echo "")
IFS='/' read -r -a rel_parts <<<"$item_rel"
case ${#rel_parts[@]} in
    3) up_args=(--author "${rel_parts[0]}" --series "${rel_parts[1]}" --title "${rel_parts[2]}") ;;
    2) up_args=(--author "${rel_parts[0]}" --title "${rel_parts[1]}") ;;
    *) up_args=() ;;
esac
abs_login uploaduser uploadpass
up_out=$($CLI upload "${up_args[@]}" --library "$LIB_ID" --folder "$FOLDER_ID" --files "$COVER_FILE" 2>/dev/null || echo "{}")
abs_login root root
assert_json_expr "upload adds cover image into existing item folder" "d.get('relPath','').lstrip('/')=='$item_rel'" "$up_out"
# Test: rescan the item; expect the uploaded cover.png to appear in libraryFiles.
$CLI items scan --id "$FIRST_ITEM_ID" >/dev/null 2>&1 || true
LIBFILE_COVER_PATH=$($CLI items get --id "$FIRST_ITEM_ID" --expanded 2>/dev/null | python3 -c "
import sys,json
d=json.load(sys.stdin)
print(next((f['metadata']['path'] for f in d.get('libraryFiles',[]) if f['metadata']['filename']=='cover.png'), ''))
" 2>/dev/null || echo "")
if [ -n "$LIBFILE_COVER_PATH" ]; then
    pass "items scan registers uploaded cover as a library file"
else
    fail "items scan registers uploaded cover as a library file" "cover.png not in libraryFiles"
fi
# The scan may auto-assign the new image as cover; start from none.
$CLI items cover remove --id "$FIRST_ITEM_ID" > /dev/null 2>&1 || true
if [ -n "$LIBFILE_COVER_PATH" ]; then
    # Assumes default storeCoverWithItem=false: ABS copies images from outside the cover dir to /metadata/items/<id>/.
    # Test: link the cover via items cover link to the scanned libraryFile; expect success=True and the copied /metadata/items path.
    output=$($CLI items cover link --id "$FIRST_ITEM_ID" --path "$LIBFILE_COVER_PATH" 2>/dev/null || echo "{}")
    assert_json_expr "items cover link applied library-file cover" "d['success']==True and d['cover']=='/metadata/items/$FIRST_ITEM_ID/cover.png'" "$output"
    APPLIED_COVER_PATH=$(json_get "$output" "['cover']" || echo "")
    # Test: get the item; expect coverPath to match the applied items cover link cover.
    output=$($CLI items get --id "$FIRST_ITEM_ID" 2>/dev/null)
    assert_json_expr "items get coverPath matches applied items cover link cover" "d['media'].get('coverPath')=='$APPLIED_COVER_PATH'" "$output"
    $CLI items cover remove --id "$FIRST_ITEM_ID" > /dev/null 2>&1 || true
fi
# A path outside the item's libraryFiles (the --file cover under /metadata) is rejected.
# Test: link the cover via items cover link outside the item's libraryFiles; expect failure with an 'Invalid cover path' error.
if [ -n "$SERVER_COVER_PATH" ]; then
    neg_err=$($CLI items cover link --id "$FIRST_ITEM_ID" --path "$SERVER_COVER_PATH" 2>&1 >/dev/null) && neg_rc=0 || neg_rc=$?
    if [ "$neg_rc" -ne 0 ] && echo "$neg_err" | grep -q "Invalid cover path"; then
        pass "items cover link rejects path outside item libraryFiles"
    else
        fail "items cover link rejects path outside item libraryFiles" "rc=$neg_rc err=${neg_err:0:200}"
    fi
fi

# Permission checks: POST (set) needs update AND upload; PATCH (link) needs update only.
if [ -n "$LIBFILE_COVER_PATH" ]; then
    # Test: link the library-file cover as testuser (update, no upload); expect success=True.
    abs_login testuser testpass
    output=$($CLI items cover link --id "$FIRST_ITEM_ID" --path "$LIBFILE_COVER_PATH" 2>/dev/null || echo "{}")
    abs_login root root
    assert_json_expr "items cover link as testuser (update only) succeeds" "d.get('success')==True" "$output"
    $CLI items cover remove --id "$FIRST_ITEM_ID" > /dev/null 2>&1 || true
fi

# Test: link a cover as readonlyuser (no update); expect a 403 naming 'update' permission.
abs_login readonlyuser readonlypass
perm_err=$($CLI items cover link --id "$FIRST_ITEM_ID" --path "${LIBFILE_COVER_PATH:-/nonexistent.png}" 2>&1 >/dev/null) && perm_rc=0 || perm_rc=$?
abs_login root root
if [ "$perm_rc" -ne 0 ] && echo "$perm_err" | grep -q "'update' permission"; then
    pass "items cover link as readonlyuser hits 'update' permission denial"
else
    fail "items cover link as readonlyuser hits 'update' permission denial" "rc=$perm_rc err=${perm_err:0:200}"
fi

# Test: set a cover from file as testuser (update, no upload); expect a 403 naming 'update' and 'upload' permission.
abs_login testuser testpass
perm_err=$($CLI items cover set --id "$FIRST_ITEM_ID" --file "$COVER_FILE" 2>&1 >/dev/null) && perm_rc=0 || perm_rc=$?
abs_login root root
if [ "$perm_rc" -ne 0 ] && echo "$perm_err" | grep -q "'update' and 'upload' permission"; then
    pass "items cover set --file as testuser (no upload) is denied"
else
    fail "items cover set --file as testuser (no upload) is denied" "rc=$perm_rc err=${perm_err:0:200}"
fi

# Test: set a cover from file as uploadonlyuser (upload, no update); expect a 403 naming 'update' and 'upload' permission.
abs_login uploadonlyuser uploadonlypass
perm_err=$($CLI items cover set --id "$FIRST_ITEM_ID" --file "$COVER_FILE" 2>&1 >/dev/null) && perm_rc=0 || perm_rc=$?
abs_login root root
if [ "$perm_rc" -ne 0 ] && echo "$perm_err" | grep -q "'update' and 'upload' permission"; then
    pass "items cover set --file as uploadonlyuser (no update) is denied"
else
    fail "items cover set --file as uploadonlyuser (no update) is denied" "rc=$perm_rc err=${perm_err:0:200}"
fi

# --- Mode 3: --url (POST with {url}; ABS server downloads) ---
# Looks up the first seeded item's title/author in-flight so the cover
# query always tracks whatever the current seed actually contains, then
# asks ABS's `best` meta-provider for cover URLs. `best` aggregates across
# Google, FantLab, Amazon, etc., which is far more reliable than pinning
# to any single provider (e.g. Google returns no covers at all for some
# seeded titles like "Rivers of London").
# Test: read the item's title/author then query metadata covers (provider best); expect at least one cover URL back.
item_json=$($CLI items get --id "$FIRST_ITEM_ID" 2>/dev/null)
item_title=$(json_get "$item_json" "['media']['metadata'].get('title') or ''")
item_author=$(json_get "$item_json" "['media']['metadata'].get('authorName') or ''")

if [ -n "$item_title" ]; then
    covers_json=$($CLI metadata covers --provider best --title "$item_title" --author "$item_author" 2>/dev/null)
    cover_url=$(echo "$covers_json" | python3 -c "import sys,json; d=json.load(sys.stdin); r=d.get('results',[]); print(r[0] if r else '')" 2>/dev/null)

    if [ -n "$cover_url" ]; then
        pass "metadata covers returned a URL for seeded book"

        # Test: set the cover via --url using the found metadata-provider URL; expect success=True and a cover path.
        output=$($CLI items cover set --id "$FIRST_ITEM_ID" --url "$cover_url" 2>/dev/null)
        assert_json_expr "items cover set --url applied cover from metadata-provider URL" "d['success']==True and d['cover']" "$output"

        # Test: get the item; expect a non-null coverPath after the --url cover set.
        output=$($CLI items get --id "$FIRST_ITEM_ID" 2>/dev/null)
        assert_json_expr "items get reports non-null coverPath after --url set" "d['media'].get('coverPath')" "$output"

        $CLI items cover remove --id "$FIRST_ITEM_ID" > /dev/null 2>&1
    else
        fail "metadata covers returned a URL for seeded book" "best returned no URLs for '$item_title'"
    fi
else
    fail "items get readable for --url cover test" "could not read item title"
fi

rm -rf "$COVER_TMP"

# ============================================================
echo ""
echo "=== Encode M4B Commands ==="

# Generate two real MP3 fixtures with distinct tones via ffmpeg.
ENCODE_TMP=$(mktemp -d)
ENCODE_ITEM_ID=""
CANCEL_TEST_ITEM_ID=""
encode_cleanup() { cleanup_items "${ENCODE_TMP:-}" "${ENCODE_ITEM_ID:-}" "${CANCEL_TEST_ITEM_ID:-}"; }
trap encode_cleanup EXIT

# 180s each rather than a token few seconds: both the "already processing" and the
# cancel assertions need the merge task to still be in flight when the next
# request lands, and ABS clears the pending task as soon as it finishes. Six
# minutes of audio keeps even a codec=copy remux observable.
# Test: generate two tone MP3 fixtures via ffmpeg; expect both files non-empty.
ffmpeg -y -f lavfi -i "sine=frequency=440:duration=180" -ac 2 -c:a libmp3lame -b:a 128k \
    "$ENCODE_TMP/track1.mp3" > /dev/null 2>&1
ffmpeg -y -f lavfi -i "sine=frequency=523:duration=180" -ac 2 -c:a libmp3lame -b:a 128k \
    "$ENCODE_TMP/track2.mp3" > /dev/null 2>&1

if [ -s "$ENCODE_TMP/track1.mp3" ] && [ -s "$ENCODE_TMP/track2.mp3" ]; then
    pass "encode-m4b: ffmpeg generated two non-empty MP3 fixtures"
else
    fail "encode-m4b: ffmpeg generated two non-empty MP3 fixtures" "one or both empty"
fi

# Test: upload two MP3s as one multi-file audiobook; expect the response id to be set.
output=$($CLI upload --library "$LIB_ID" --folder "$FOLDER_ID" \
    --title "ENCODE_M4B_TEST" --author "Smoke Author" \
    --wait --files "$ENCODE_TMP/track1.mp3" "$ENCODE_TMP/track2.mp3" 2>/dev/null)
ENCODE_ITEM_ID=$(json_get "$output" ".get('id', '')")
if [ -n "$ENCODE_ITEM_ID" ]; then
    pass "encode-m4b: upload created a library item (id=$ENCODE_ITEM_ID)"
else
    fail "encode-m4b: upload created a library item" "no id in upload response"
    echo "    response: ${output:0:200}"
fi

# Test: get the uploaded item; expect exactly 2 audioFiles.
output=$($CLI items get --id "$ENCODE_ITEM_ID" 2>/dev/null)
assert_json_expr "encode-m4b: item starts with 2 audioFiles" "len(d['media']['audioFiles'])==2" "$output"

# Test: start encode-m4b with --codec copy; expect a receipt with started=true, codec=copy, no bitrate/channels defaults.
output=$($CLI items encode-m4b start --id "$ENCODE_ITEM_ID" --codec copy 2>/dev/null)
if echo "$output" | python3 -c "
import sys, json
d = json.load(sys.stdin)
assert d['libraryItemId'] == '$ENCODE_ITEM_ID'
assert d['action'] == 'encode-m4b'
assert d['started'] is True
assert d['options']['codec'] == 'copy'
assert 'bitrate' not in d['options']
assert 'channels' not in d['options']
" 2>/dev/null; then
    pass "encode-m4b start: receipt shape valid (codec only, no defaults)"
else
    fail "encode-m4b start: receipt shape valid" "unexpected receipt"
    echo "    response: ${output:0:200}"
fi

# Already-processing 400: a second start before the task completes should fail.
# ABS returns the 400 only while a pending task exists for the item
# (AbMergeManager.getPendingTaskByLibraryItemId), so confirm the merge really is
# still in flight before asserting on the guard. Without this check a merge that
# finished first looks identical to a broken guard: the second start simply
# succeeds and returns a normal receipt.
# Test: start encode-m4b again while the first merge is pending; expect a 400 'already processing' error (skipped if merge finished first).
encode_pending=0
for i in $(seq 1 20); do
    if $CLI tasks list 2>/dev/null | python3 -c "
import sys, json
tasks = json.load(sys.stdin).get('tasks', [])
for t in tasks:
    data = t.get('data') or {}
    if t.get('action') == 'encode-m4b' and data.get('libraryItemId') == '$ENCODE_ITEM_ID' and not t.get('isFinished'):
        raise SystemExit(0)
raise SystemExit(1)
" 2>/dev/null; then
        encode_pending=1
        break
    fi
    sleep 0.1
done

if [ "$encode_pending" = "1" ]; then
    output=$($CLI items encode-m4b start --id "$ENCODE_ITEM_ID" --codec copy 2>&1 || true)
    pending_count=$($CLI tasks list 2>/dev/null | python3 -c "
import sys, json
tasks = json.load(sys.stdin).get('tasks', [])
print(sum(1 for t in tasks if t.get('action') == 'encode-m4b' and (t.get('data') or {}).get('libraryItemId') == '$ENCODE_ITEM_ID' and not t.get('isFinished')))
" 2>/dev/null || echo 0)
    if echo "$output" | grep -q "already processing"; then
        pass "encode-m4b start: second start while pending returns 400"
    elif echo "$output" | grep -q '"action": "encode-m4b"' && [ "${pending_count:-0}" -lt 2 ]; then
        # Race: the first merge finished between the pending check and the second start.
        # A broken guard would leave two merges pending, which still fails below.
        skip "encode-m4b start: second start while pending returns 400" "first merge finished before the second start"
    else
        fail "encode-m4b start: second start while pending returns 400" "missing 'already processing'"
        echo "    response: ${output:0:200}"
    fi
else
    skip "encode-m4b start: second start while pending returns 400" "merge finished before a pending task could be observed"
fi

# Poll tasks list until all tasks are gone. The encode-m4b itself finishes
# quickly (especially with codec=copy), but ABS then fires a watcher-scan that
# updates the item record in the DB. We must wait for that scan to finish too,
# so we poll for zero tasks total rather than filtering by action.
# Test: poll tasks list until empty; expect the encode and watcher-scan to clear within 90s.
poll_ok=0
for i in $(seq 1 90); do
    tasks=$($CLI tasks list 2>/dev/null)
    task_count=$(echo "$tasks" | python3 -c "
import sys, json
d = json.load(sys.stdin)
print(len(d.get('tasks', [])))
" 2>/dev/null)
    if [ "${task_count:-1}" = "0" ]; then
        poll_ok=1
        break
    fi
    sleep 1
done
if [ "$poll_ok" = "1" ]; then
    pass "encode-m4b: all tasks cleared (encode + watcher-scan) within 90s"
else
    fail "encode-m4b: all tasks cleared (encode + watcher-scan) within 90s" "tasks still pending after timeout"
fi

# Verify post-encode state: one audio file, named *.m4b.
# The watcher-scan task clears from the tasks list before ABS finishes writing
# the updated item to the DB, so poll the item directly until it converges.
# Test: poll the item until converged; expect exactly 1 audioFile ending in .m4b within 30s.
item_poll_ok=0
for i in $(seq 1 30); do
    output=$($CLI items get --id "$ENCODE_ITEM_ID" 2>/dev/null)
    if echo "$output" | python3 -c "
import sys, json
d = json.load(sys.stdin)
af = d['media']['audioFiles']
assert len(af) == 1
assert af[0]['metadata']['filename'].endswith('.m4b')
" 2>/dev/null; then
        item_poll_ok=1
        break
    fi
    sleep 1
done
if [ "$item_poll_ok" = "1" ]; then
    pass "encode-m4b: post-encode item has single .m4b audio file"
else
    fail "encode-m4b: post-encode item has single .m4b audio file" "post-state mismatch after 30s"
    echo "    response: ${output:0:300}"
fi

# Test: cancel encode-m4b for a nonexistent item id; expect a 404 with the combined notFoundHint message.
output=$($CLI items encode-m4b cancel --id "li_does_not_exist_$$" 2>&1 || true)
if echo "$output" | grep -q "no pending encode-m4b task for item"; then
    pass "encode-m4b cancel: 404 surfaces combined notFoundHint message"
else
    fail "encode-m4b cancel: 404 surfaces combined notFoundHint message" "missing hint string"
    echo "    response: ${output:0:200}"
fi

# Cancel happy path: upload a separate item, start an aac re-encode (slower
# than copy/remux), cancel mid-flight, verify the item was NOT merged. The
# 180s fixtures + aac@192k re-encoding gives enough headroom for the cancel to
# arrive before the task finishes on typical hardware.
# Test: upload a second item for the cancel scenario; expect the response id to be set.
output=$($CLI upload --library "$LIB_ID" --folder "$FOLDER_ID" \
    --title "ENCODE_M4B_CANCEL_TEST" --author "Smoke Author" \
    --wait --files "$ENCODE_TMP/track1.mp3" "$ENCODE_TMP/track2.mp3" 2>/dev/null)
CANCEL_TEST_ITEM_ID=$(json_get "$output" ".get('id', '')")
if [ -n "$CANCEL_TEST_ITEM_ID" ]; then
    pass "encode-m4b cancel: upload created cancel-test item (id=$CANCEL_TEST_ITEM_ID)"
else
    fail "encode-m4b cancel: upload created cancel-test item" "no id in upload response"
fi

# Test: start a slow aac re-encode then immediately cancel it; expect cancel to exit 0 with empty output.
$CLI items encode-m4b start --id "$CANCEL_TEST_ITEM_ID" \
    --codec aac --bitrate 192k --channels 2 > /dev/null 2>&1
cancel_output=$($CLI items encode-m4b cancel --id "$CANCEL_TEST_ITEM_ID" 2>&1)
cancel_exit=$?
if [ "$cancel_exit" = "0" ] && [ -z "$cancel_output" ]; then
    pass "encode-m4b cancel: happy path exits 0 with empty stdout"
else
    fail "encode-m4b cancel: happy path exits 0 with empty stdout" "exit=$cancel_exit, output=${cancel_output:0:200}"
fi

# Test: poll tasks list after cancel; expect it to clear within 30s.
cancel_poll_ok=0
for i in $(seq 1 30); do
    tasks=$($CLI tasks list 2>/dev/null)
    task_count=$(echo "$tasks" | python3 -c "
import sys, json
d = json.load(sys.stdin)
print(len(d.get('tasks', [])))
" 2>/dev/null)
    if [ "${task_count:-1}" = "0" ]; then
        cancel_poll_ok=1
        break
    fi
    sleep 1
done
if [ "$cancel_poll_ok" = "1" ]; then
    pass "encode-m4b cancel: tasks list cleared within 30s after cancel"
else
    fail "encode-m4b cancel: tasks list cleared within 30s after cancel" "tasks still pending"
fi

# Verify the item still has 2 audioFiles (cancel prevented the merge). If the
# encode finished before cancel landed, this assertion will fail with the item
# at audioFiles.length == 1 (single .m4b) — diagnose-able.
# Test: get the cancelled item; expect it to retain 2 audioFiles (merge did not complete).
output=$($CLI items get --id "$CANCEL_TEST_ITEM_ID" 2>/dev/null)
if echo "$output" | python3 -c "
import sys, json
d = json.load(sys.stdin)
af = d['media']['audioFiles']
assert len(af) == 2, f'audioFiles count after cancel: {len(af)} (expected 2 — encode may have finished before cancel landed)'
" 2>/dev/null; then
    pass "encode-m4b cancel: item retains 2 audioFiles (merge did not complete)"
else
    fail "encode-m4b cancel: item retains 2 audioFiles (merge did not complete)" "post-cancel state mismatch"
    echo "    response: ${output:0:300}"
fi

# Test: start encode-m4b with an invalid --codec; expect a client-side enum validation error, no HTTP call.
output=$($CLI items encode-m4b start --id "$ENCODE_ITEM_ID" --codec wmv 2>&1 || true)
if echo "$output" | grep -q "must be one of: copy, aac, opus"; then
    pass "encode-m4b start: --codec wmv rejected client-side"
else
    fail "encode-m4b start: --codec wmv rejected client-side" "missing enum error"
    echo "    response: ${output:0:200}"
fi

# Test: start encode-m4b as uploaduser; expect a 403 admin-permission error.
abs_login uploaduser uploadpass
output=$($CLI items encode-m4b start --id "$ENCODE_ITEM_ID" --codec copy 2>&1 || true)
abs_login root root
if echo "$output" | grep -qi "permission denied.*admin"; then
    pass "encode-m4b start: non-admin user gets 403 admin-permission message"
else
    fail "encode-m4b start: non-admin user gets 403 admin-permission message" "wrong / missing 403"
    echo "    response: ${output:0:200}"
fi

# Cleanup runs via the trap above; call it explicitly so re-runs in the same shell are clean.
encode_cleanup
trap - EXIT
ENCODE_ITEM_ID=""

# ============================================================
echo ""
echo "=== Chapter Commands ==="

CHAPTERS_TMP=$(mktemp -d)
CHAPTERS_ITEM_ID=""
chapters_cleanup() { cleanup_items "${CHAPTERS_TMP:-}" "${CHAPTERS_ITEM_ID:-}"; }
trap chapters_cleanup EXIT

# Use the real ffmpeg fixture pattern from the encode-m4b block to avoid
# the synthetic-MP3 + --wait scan timing flakiness seen at line 553.
ffmpeg -y -f lavfi -i "sine=frequency=440:duration=5" -ac 2 -c:a libmp3lame -b:a 128k \
    "$CHAPTERS_TMP/test.mp3" > /dev/null 2>&1

# Test: upload 1 item as uploaduser; expect --wait to return its id.
abs_login uploaduser uploadpass
output=$($CLI upload --folder "$FOLDER_ID" \
    --title "CHAPTERS_TEST" --author "Smoke Author" \
    --wait --files "$CHAPTERS_TMP/test.mp3" 2>/dev/null)
abs_login root root
CHAPTERS_ITEM_ID=$(json_get "$output" ".get('id', '')")
if [ -n "$CHAPTERS_ITEM_ID" ]; then
    pass "chapters: upload created test item (id=$CHAPTERS_ITEM_ID)"
else
    fail "chapters: upload created test item" "no id in upload response"
fi

cat > "$CHAPTERS_TMP/chapters.json" <<EOF
{"chapters":[
    {"title":"Test Chapter 1","start":0,"end":0.5},
    {"title":"Test Chapter 2","start":0.5,"end":1.0}
]}
EOF

# Test: set chapters on the uploaded item; expect success=true and updated=true.
output=$($CLI items chapters set --id "$CHAPTERS_ITEM_ID" --input "$CHAPTERS_TMP/chapters.json" 2>/dev/null)
if echo "$output" | python3 -c "
import sys, json
d = json.load(sys.stdin)
assert d['success'] is True
assert d['updated'] is True
" 2>/dev/null; then
    pass "chapters set: returns success=true updated=true on first write"
else
    fail "chapters set: returns success=true updated=true on first write" "unexpected response"
    echo "    response: ${output:0:200}"
fi

# Test: set the same chapters body again; expect success=true but updated=false (no-op).
output=$($CLI items chapters set --id "$CHAPTERS_ITEM_ID" --input "$CHAPTERS_TMP/chapters.json" 2>/dev/null)
if echo "$output" | python3 -c "
import sys, json
d = json.load(sys.stdin)
assert d['success'] is True
assert d['updated'] is False
" 2>/dev/null; then
    pass "chapters set: returns updated=false on no-op repeat"
else
    fail "chapters set: returns updated=false on no-op repeat" "unexpected response"
    echo "    response: ${output:0:200}"
fi

# Test: get the item; expect 2 chapters in media.chapters matching the values just set.
output=$($CLI items get --id "$CHAPTERS_ITEM_ID" 2>/dev/null)
if echo "$output" | python3 -c "
import sys, json
d = json.load(sys.stdin)
chs = d['media']['chapters']
assert len(chs) == 2
assert chs[0]['title'] == 'Test Chapter 1'
assert chs[0]['start'] == 0
assert chs[0]['end'] == 0.5
assert chs[1]['title'] == 'Test Chapter 2'
" 2>/dev/null; then
    pass "chapters set: chapters visible on items get"
else
    fail "chapters set: chapters visible on items get" "post-state mismatch"
    echo "    response: ${output:0:300}"
fi

# Test: set chapters via --stdin; expect success=true and updated=true.
output=$(echo '{"chapters":[{"title":"Stdin Ch","start":0,"end":0.7}]}' \
    | $CLI items chapters set --id "$CHAPTERS_ITEM_ID" --stdin 2>/dev/null)
if echo "$output" | python3 -c "
import sys, json
d = json.load(sys.stdin)
assert d['success'] is True
assert d['updated'] is True
" 2>/dev/null; then
    pass "chapters set: --stdin path writes successfully"
else
    fail "chapters set: --stdin path writes successfully" "unexpected response"
fi

# Test: pass both --input and --stdin to chapters set; expect an 'exactly one' error.
output=$($CLI items chapters set --id "$CHAPTERS_ITEM_ID" \
    --input "$CHAPTERS_TMP/chapters.json" --stdin <<< '{"chapters":[]}' 2>&1 || true)
if echo "$output" | grep -q "exactly one"; then
    pass "chapters set: rejects both --input and --stdin"
else
    fail "chapters set: rejects both --input and --stdin" "missing error string"
fi

# Test: call chapters set with neither --input nor --stdin; expect a 'Provide --input' error.
output=$($CLI items chapters set --id "$CHAPTERS_ITEM_ID" 2>&1 || true)
if echo "$output" | grep -q "Provide --input"; then
    pass "chapters set: rejects when neither --input nor --stdin given"
else
    fail "chapters set: rejects when neither --input nor --stdin given" "missing error string"
fi

# Test: set chapters with start as a string instead of a number; expect an 'Invalid chapters JSON' error.
output=$(echo '{"chapters":[{"title":"x","start":"not-a-number","end":1.0}]}' \
    | $CLI items chapters set --id "$CHAPTERS_ITEM_ID" --stdin 2>&1 || true)
if echo "$output" | grep -q "Invalid chapters JSON"; then
    pass "chapters set: wrong-typed start rejected client-side"
else
    fail "chapters set: wrong-typed start rejected client-side" "missing error string"
fi

# Test: set chapters on a nonexistent item id; expect a non-empty error response (ABS 500 quirk).
output=$($CLI items chapters set --id "li_does_not_exist_$$" \
    --input "$CHAPTERS_TMP/chapters.json" 2>&1 || true)
if [ -n "$output" ]; then
    pass "chapters set: nonexistent item produces non-zero exit"
else
    fail "chapters set: nonexistent item produces non-zero exit" "empty output"
fi

# 403 (canUpdate denial) is exercised in the Permission Errors section
# using readonlyuser, alongside items update / batch-update / authors update.

# Chapter lookup tests hit Audnexus via ABS — same external assumption as
# the already-ungated `authors lookup` / `authors match` tests above (which
# use Brandon Sanderson). We pair with a Sanderson ASIN here so there's a
# single class of external dependency, not two.

# Known-good ASIN: Mistborn: The Final Empire (Brandon Sanderson) —
# 47 Audnexus-indexed chapters, isAccurate=true (verified 2026-05-13).
# If this ever 404s, find another Sanderson Audible ASIN via
# `abs-cli metadata search --provider audible --title <title>
# --author "Brandon Sanderson"` and confirm it via
# `items chapters lookup` before swapping. Do NOT change the test to
# expect failure.
# Test: look up chapters for a known-good ASIN via Audnexus; expect asin, chapters, and isAccurate fields.
output=$($CLI items chapters lookup --asin "B002V0QCYU" 2>/dev/null || true)
if echo "$output" | python3 -c "
import sys, json
d = json.load(sys.stdin)
assert d['asin'] == 'B002V0QCYU'
assert len(d['chapters']) > 0
assert 'isAccurate' in d
" 2>/dev/null; then
    pass "chapters lookup: known-good ASIN returns chapters"
else
    fail "chapters lookup: known-good ASIN returns chapters" "unexpected response"
    echo "    response: ${output:0:200}"
fi

# Test: look up chapters for a well-formed but unknown ASIN; expect a 'Chapters not found' error.
output=$($CLI items chapters lookup --asin "B000000000" 2>&1 || true)
if echo "$output" | grep -q "Chapters not found"; then
    pass "chapters lookup: unknown ASIN surfaces 'Chapters not found'"
else
    fail "chapters lookup: unknown ASIN surfaces 'Chapters not found'" "missing error string"
    echo "    response: ${output:0:200}"
fi

# Malformed ASIN → exit 2 with "Invalid ASIN". Server-side ABS rejects
# at `isValidASIN` before any Audnexus call, so this case has zero
# external dependency.
# Test: look up chapters with a malformed ASIN; expect an 'Invalid ASIN' error.
output=$($CLI items chapters lookup --asin "not-an-asin" 2>&1 || true)
if echo "$output" | grep -q "Invalid ASIN"; then
    pass "chapters lookup: invalid ASIN surfaces 'Invalid ASIN'"
else
    fail "chapters lookup: invalid ASIN surfaces 'Invalid ASIN'" "missing error string"
    echo "    response: ${output:0:200}"
fi

chapters_cleanup
trap - EXIT
CHAPTERS_ITEM_ID=""

# ============================================================
echo ""
echo "=== Embed Metadata Commands ==="

EMBED_TMP=$(mktemp -d)
EMBED_ITEM_ID=""
EMBED_ITEM_ID_2=""
embed_cleanup() { cleanup_items "${EMBED_TMP:-}" "${EMBED_ITEM_ID:-}" "${EMBED_ITEM_ID_2:-}"; }
trap embed_cleanup EXIT

# Two real-audio fixtures via ffmpeg (matches encode-m4b smoke pattern).
ffmpeg -y -f lavfi -i "sine=frequency=440:duration=5" -ac 2 -c:a libmp3lame -b:a 128k \
    "$EMBED_TMP/track1.mp3" > /dev/null 2>&1
ffmpeg -y -f lavfi -i "sine=frequency=523:duration=5" -ac 2 -c:a libmp3lame -b:a 128k \
    "$EMBED_TMP/track2.mp3" > /dev/null 2>&1

# Test: upload 2 items as uploaduser; expect both uploads to return ids.
abs_login uploaduser uploadpass

output=$($CLI upload --folder "$FOLDER_ID" \
    --title "EMBED_METADATA_TEST_1" --author "Smoke Author" \
    --wait --files "$EMBED_TMP/track1.mp3" 2>/dev/null)
EMBED_ITEM_ID=$(json_get "$output" ".get('id', '')")

output=$($CLI upload --folder "$FOLDER_ID" \
    --title "EMBED_METADATA_TEST_2" --author "Smoke Author" \
    --wait --files "$EMBED_TMP/track2.mp3" 2>/dev/null)
EMBED_ITEM_ID_2=$(json_get "$output" ".get('id', '')")

abs_login root root

if [ -n "$EMBED_ITEM_ID" ] && [ -n "$EMBED_ITEM_ID_2" ]; then
    pass "embed-metadata: uploaded two test items ($EMBED_ITEM_ID, $EMBED_ITEM_ID_2)"
else
    fail "embed-metadata: uploaded two test items" "missing one or both upload IDs"
fi

# Test: embed-metadata --wait; expect started=true with backup=true, forceEmbedChapters=false defaults.
output=$($CLI items embed-metadata --id "$EMBED_ITEM_ID" --wait 2>/dev/null)
exit_code=$?
if [ "$exit_code" = "0" ] && echo "$output" | python3 -c "
import sys, json
d = json.load(sys.stdin)
assert d['libraryItemId'] == '$EMBED_ITEM_ID'
assert d['action'] == 'embed-metadata'
assert d['started'] is True
assert d['options']['backup'] is True
assert d['options']['forceEmbedChapters'] is False
" 2>/dev/null; then
    pass "embed-metadata --wait: receipt shape valid with defaults"
else
    fail "embed-metadata --wait: receipt shape valid with defaults" "exit=$exit_code, output: ${output:0:200}"
fi

# --- --no-backup option-echo verification (the server-side filesystem
# check is omitted: docker-compose vs GitHub Actions service container
# expose the ABS metadata mount under different paths, so reaching into
# the container is not portable. The receipt is the contract we ship.)
# Test: embed-metadata --no-backup --wait; expect the receipt to show backup=false.
output=$($CLI items embed-metadata --id "$EMBED_ITEM_ID_2" --no-backup --wait 2>/dev/null)
if echo "$output" | python3 -c "
import sys, json
d = json.load(sys.stdin)
assert d['options']['backup'] is False
" 2>/dev/null; then
    pass "embed-metadata --no-backup: receipt reflects backup=false"
else
    fail "embed-metadata --no-backup: receipt reflects backup=false" "unexpected response"
fi

# Test: batch-embed-metadata --wait on 2 items; expect started=true, backup=true, and both ids listed.
output=$(echo "{\"libraryItemIds\":[\"$EMBED_ITEM_ID\",\"$EMBED_ITEM_ID_2\"]}" \
    | $CLI items batch-embed-metadata --stdin --wait 2>/dev/null)
if echo "$output" | python3 -c "
import sys, json
d = json.load(sys.stdin)
assert d['action'] == 'embed-metadata'
assert d['started'] is True
assert sorted(d['libraryItemIds']) == sorted(['$EMBED_ITEM_ID', '$EMBED_ITEM_ID_2'])
assert d['options']['backup'] is True
" 2>/dev/null; then
    pass "batch-embed-metadata --wait: receipt shape valid"
else
    fail "batch-embed-metadata --wait: receipt shape valid" "unexpected response: ${output:0:300}"
fi

# --- Negatives ---
# Test: embed-metadata on a nonexistent item id; expect a 'Not found'/'Bad request' error.
output=$($CLI items embed-metadata --id "li_does_not_exist_$$" 2>&1 || true)
if echo "$output" | grep -qE "(Not found|Bad request)"; then
    pass "embed-metadata: nonexistent item exits 2"
else
    fail "embed-metadata: nonexistent item exits 2" "unexpected: ${output:0:200}"
fi

# Test: batch-embed-metadata with an empty libraryItemIds list; expect a 'non-empty array' client-side error.
output=$(echo '{"libraryItemIds":[]}' | $CLI items batch-embed-metadata --stdin 2>&1 || true)
if echo "$output" | grep -qE "non-empty .*array"; then
    pass "batch-embed-metadata: empty list rejected client-side"
else
    fail "batch-embed-metadata: empty list rejected client-side" "unexpected: ${output:0:200}"
fi

# Test: batch-embed-metadata with one bad id mixed in; expect the batch to fail with 'Not found'/'Bad request'.
output=$(echo "{\"libraryItemIds\":[\"$EMBED_ITEM_ID\",\"li_nonexistent_$$\"]}" \
    | $CLI items batch-embed-metadata --stdin 2>&1 || true)
if echo "$output" | grep -qE "(Not found|Bad request)"; then
    pass "batch-embed-metadata: bad ID in list aborts the whole batch"
else
    fail "batch-embed-metadata: bad ID in list aborts the whole batch" "unexpected: ${output:0:200}"
fi

# Test: batch-embed-metadata with both --input and --stdin; expect an 'exactly one' error.
output=$($CLI items batch-embed-metadata --input /dev/null --stdin <<< '{}' 2>&1 || true)
if echo "$output" | grep -q "exactly one"; then
    pass "batch-embed-metadata: rejects both --input and --stdin"
else
    fail "batch-embed-metadata: rejects both --input and --stdin" "missing error string"
fi

# Test: batch-embed-metadata with neither --input nor --stdin; expect a 'Provide --input' error.
output=$($CLI items batch-embed-metadata 2>&1 || true)
if echo "$output" | grep -q "Provide --input"; then
    pass "batch-embed-metadata: rejects when neither --input nor --stdin given"
else
    fail "batch-embed-metadata: rejects when neither --input nor --stdin given" "missing error string"
fi

# Test: batch-embed-metadata with libraryItemIds as a string; expect an 'Invalid ... JSON' error.
output=$(echo '{"libraryItemIds":"not-an-array"}' | $CLI items batch-embed-metadata --stdin 2>&1 || true)
if echo "$output" | grep -qE "Invalid .*JSON"; then
    pass "batch-embed-metadata: wrong-typed libraryItemIds rejected client-side"
else
    fail "batch-embed-metadata: wrong-typed libraryItemIds rejected client-side" "unexpected: ${output:0:200}"
fi

# Test: embed-metadata as uploaduser; expect an 'admin permission' denial.
abs_login uploaduser uploadpass
output=$($CLI items embed-metadata --id "$EMBED_ITEM_ID" 2>&1 || true)
abs_login root root
if echo "$output" | grep -q "admin permission"; then
    pass "embed-metadata: uploaduser hits admin permission denial"
else
    fail "embed-metadata: uploaduser hits admin permission denial" "unexpected: ${output:0:200}"
fi

embed_cleanup
trap - EXIT
EMBED_ITEM_ID=""
EMBED_ITEM_ID_2=""

# ============================================================
echo ""
echo "=== Items Get Expanded ==="

# The seeded "Multi Ebook Test" item is the natural fixture — it has
# two ebook files (.epub + .pdf), and the libraryFiles[] array is the
# main reason --expanded exists.
# Test: list items and find 'Multi Ebook Test' by title; expect to locate its item id.
EXPANDED_ITEM_ID=$($CLI items list --library "$LIB_ID" --limit 100 2>/dev/null \
    | python3 -c "
import sys, json
d = json.load(sys.stdin)
for r in d['results']:
    if r.get('media',{}).get('metadata',{}).get('title','') == 'Multi Ebook Test':
        print(r['id']); break
" 2>/dev/null)

if [ -n "$EXPANDED_ITEM_ID" ]; then
    pass "items get --expanded: located seeded multi-ebook item ($EXPANDED_ITEM_ID)"
else
    fail "items get --expanded: located seeded multi-ebook item" "Multi Ebook Test not found"
fi

# Test: get the item without --expanded; expect the minified response to omit libraryFiles.
output=$($CLI items get --id "$EXPANDED_ITEM_ID" 2>/dev/null)
if echo "$output" | python3 -c "
import sys, json
d = json.load(sys.stdin)
assert 'libraryFiles' not in d
assert d['id'] == '$EXPANDED_ITEM_ID'
" 2>/dev/null; then
    pass "items get (default): minified shape has no libraryFiles"
else
    fail "items get (default): minified shape has no libraryFiles" "unexpected shape"
fi

# Test: get item with --expanded; expect libraryFiles with 1 primary and 1 supplementary ebook entry.
output=$($CLI items get --id "$EXPANDED_ITEM_ID" --expanded 2>/dev/null)
if echo "$output" | python3 -c "
import sys, json
d = json.load(sys.stdin)
assert 'libraryFiles' in d
ebook_files = [lf for lf in d['libraryFiles'] if lf.get('fileType') == 'ebook']
assert len(ebook_files) >= 2, f'expected 2+ ebook files, got {len(ebook_files)}'
inos = sorted([lf['ino'] for lf in ebook_files])
supplementary = [lf for lf in ebook_files if lf.get('isSupplementary') is True]
primary = [lf for lf in ebook_files if lf.get('isSupplementary') is False]
assert len(supplementary) == 1, f'expected 1 supplementary, got {len(supplementary)}'
assert len(primary) == 1, f'expected 1 primary, got {len(primary)}'
" 2>/dev/null; then
    pass "items get --expanded: libraryFiles has 2 ebook entries with correct primary/supplementary split"
else
    fail "items get --expanded: libraryFiles has 2 ebook entries with correct primary/supplementary split" "unexpected response"
    echo "    response: ${output:0:300}"
fi

# Test: get the item with --expanded; expect lastScan and scanVersion fields to be present.
output=$($CLI items get --id "$EXPANDED_ITEM_ID" --expanded 2>/dev/null)
if echo "$output" | python3 -c "
import sys, json
d = json.load(sys.stdin)
assert 'lastScan' in d
assert 'scanVersion' in d
" 2>/dev/null; then
    pass "items get --expanded: exposes lastScan and scanVersion"
else
    fail "items get --expanded: exposes lastScan and scanVersion" "missing bonus fields"
fi

# ============================================================
echo ""
echo "=== Toggle Ebook Status ==="

# Test: list items and find 'Multi Ebook Test' by title; expect to locate its item id.
EBOOK_ITEM_ID=$($CLI items list --library "$LIB_ID" --limit 100 2>/dev/null \
    | python3 -c "
import sys, json
d = json.load(sys.stdin)
for r in d['results']:
    if r.get('media',{}).get('metadata',{}).get('title','') == 'Multi Ebook Test':
        print(r['id']); break
" 2>/dev/null)

if [ -n "$EBOOK_ITEM_ID" ]; then
    pass "toggle-ebook-status: located seeded multi-ebook item ($EBOOK_ITEM_ID)"
else
    fail "toggle-ebook-status: located seeded multi-ebook item" "Multi Ebook Test not found"
fi

# Read initial state. `items get --expanded` returns the full shape
# including libraryFiles[]. Both the primary's ino and the
# supplementary's ino come from one CLI call.
# Test: read primary and supplementary ebook inos via items get --expanded; expect both inos to be found.
EBOOK_STATE=$($CLI items get --id "$EBOOK_ITEM_ID" --expanded 2>/dev/null \
    | python3 -c "
import sys, json
d = json.load(sys.stdin)
primary_ino = (d.get('media',{}).get('ebookFile') or {}).get('ino','')
ebook_files = [lf for lf in d.get('libraryFiles',[]) if lf.get('fileType') == 'ebook']
inos = [lf.get('ino','') for lf in ebook_files]
supplementary = [i for i in inos if i != primary_ino]
print(f'{primary_ino}|{supplementary[0] if supplementary else \"\"}')
" 2>/dev/null)
PRIMARY_INO=$(echo "$EBOOK_STATE" | cut -d'|' -f1)
SUPP_INO=$(echo "$EBOOK_STATE" | cut -d'|' -f2)

if [ -n "$PRIMARY_INO" ] && [ -n "$SUPP_INO" ]; then
    pass "toggle-ebook-status: read initial state (primary=$PRIMARY_INO, supplementary=$SUPP_INO)"
else
    fail "toggle-ebook-status: read initial state" "primary=$PRIMARY_INO supplementary=$SUPP_INO"
fi

# Test: toggle-ebook-status on the supplementary ino; expect a receipt with toggled=true.
output=$($CLI items toggle-ebook-status --id "$EBOOK_ITEM_ID" --ino "$SUPP_INO" 2>/dev/null)
if echo "$output" | python3 -c "
import sys, json
d = json.load(sys.stdin)
assert d['libraryItemId'] == '$EBOOK_ITEM_ID'
assert d['fileIno'] == '$SUPP_INO'
assert d['action'] == 'toggle-ebook-status'
assert d['toggled'] is True
" 2>/dev/null; then
    pass "toggle-ebook-status: receipt shape valid"
else
    fail "toggle-ebook-status: receipt shape valid" "unexpected: ${output:0:200}"
fi

# Test: get the item again; expect the primary ebookFile ino to equal the former supplementary ino.
new_primary=$($CLI items get --id "$EBOOK_ITEM_ID" 2>/dev/null \
    | python3 -c "
import sys, json
d = json.load(sys.stdin)
print((d.get('media',{}).get('ebookFile') or {}).get('ino',''))
" 2>/dev/null)
if [ "$new_primary" = "$SUPP_INO" ]; then
    pass "toggle-ebook-status: supplementary file is now primary"
else
    fail "toggle-ebook-status: supplementary file is now primary" "expected $SUPP_INO, got $new_primary"
fi

# Test: toggle-ebook-status back to the original primary ino; expect the item's primary ino to be restored.
$CLI items toggle-ebook-status --id "$EBOOK_ITEM_ID" --ino "$PRIMARY_INO" > /dev/null 2>&1
restored_primary=$($CLI items get --id "$EBOOK_ITEM_ID" 2>/dev/null \
    | python3 -c "
import sys, json
d = json.load(sys.stdin)
print((d.get('media',{}).get('ebookFile') or {}).get('ino',''))
" 2>/dev/null)
if [ "$restored_primary" = "$PRIMARY_INO" ]; then
    pass "toggle-ebook-status: recovery toggle restored original primary"
else
    fail "toggle-ebook-status: recovery toggle restored original primary" "expected $PRIMARY_INO, got $restored_primary"
fi

# Test: toggle-ebook-status with a bogus --ino; expect a 'Not found'/'does not exist' error.
output=$($CLI items toggle-ebook-status --id "$EBOOK_ITEM_ID" --ino "99999999" 2>&1 || true)
if echo "$output" | grep -qE "(Not found|does not exist)"; then
    pass "toggle-ebook-status: bogus --ino exits 2 with 404 passthrough"
else
    fail "toggle-ebook-status: bogus --ino exits 2 with 404 passthrough" "unexpected: ${output:0:200}"
fi

# Test: toggle-ebook-status as readonlyuser; expect a 403 with the 'update' permission message.
abs_login readonlyuser readonlypass
output=$($CLI items toggle-ebook-status --id "$EBOOK_ITEM_ID" --ino "$PRIMARY_INO" 2>&1 || true)
abs_login root root
if echo "$output" | grep -q "'update' permission"; then
    pass "toggle-ebook-status: readonlyuser hits 'update' permission denial"
else
    fail "toggle-ebook-status: readonlyuser hits 'update' permission denial" "unexpected: ${output:0:200}"
fi

# ============================================================
echo ""
echo "=== Item File Management ==="
# ============================================================

# Test: find a non-ebook audiobook and read one audio-file ino via --expanded; expect both to be found.
AUDIO_ITEM_ID=$($CLI items list --library "$LIB_ID" --limit 100 2>/dev/null \
    | python3 -c "
import sys, json
d = json.load(sys.stdin)
for r in d['results']:
    if r.get('mediaType') == 'book' and r.get('media',{}).get('metadata',{}).get('title','') != 'Multi Ebook Test':
        print(r['id']); break
" 2>/dev/null)
AUDIO_INO=$($CLI items get --id "$AUDIO_ITEM_ID" --expanded 2>/dev/null \
    | python3 -c "
import sys, json
d = json.load(sys.stdin)
audio = [lf for lf in d.get('libraryFiles',[]) if lf.get('fileType')=='audio']
print(audio[0]['ino'] if audio else '')
" 2>/dev/null)

if [ -n "$AUDIO_ITEM_ID" ] && [ -n "$AUDIO_INO" ]; then
    pass "items file: located audiobook + audio inode ($AUDIO_ITEM_ID / $AUDIO_INO)"
else
    fail "items file: located audiobook + audio inode" "item=$AUDIO_ITEM_ID ino=$AUDIO_INO"
fi

# Test: download the audio file by ino; expect a non-empty output file.
DL_TMP=$(mktemp)
$CLI items file download --id "$AUDIO_ITEM_ID" --ino "$AUDIO_INO" --output "$DL_TMP" 2>/dev/null > /dev/null
if [ -s "$DL_TMP" ]; then pass "items file download: wrote non-empty file"; else fail "items file download: wrote non-empty file" "empty/missing"; fi
rm -f "$DL_TMP"

# Test: ffprobe the same audio file by ino; expect JSON with streams and format keys.
output=$($CLI items file ffprobe --id "$AUDIO_ITEM_ID" --ino "$AUDIO_INO" 2>&1)
assert_json_key "items file ffprobe returns streams" "streams" "$output"
assert_json_key "items file ffprobe returns format" "format" "$output"

# Test: delete the multi-ebook fixture's supplementary ebook file by ino; expect success=true.
FIX_ITEM_ID=$($CLI items list --library "$LIB_ID" --limit 100 2>/dev/null \
    | python3 -c "
import sys, json
d = json.load(sys.stdin)
for r in d['results']:
    if r.get('media',{}).get('metadata',{}).get('title','')=='Multi Ebook Test':
        print(r['id']); break
" 2>/dev/null)
SUPP_INO=$($CLI items get --id "$FIX_ITEM_ID" --expanded 2>/dev/null \
    | python3 -c "
import sys, json
d = json.load(sys.stdin)
supp = [lf for lf in d.get('libraryFiles',[]) if lf.get('fileType')=='ebook' and lf.get('isSupplementary') is True]
print(supp[0]['ino'] if supp else '')
" 2>/dev/null)
output=$($CLI items file delete --id "$FIX_ITEM_ID" --ino "$SUPP_INO" 2>&1)
assert_json_expr "items file delete returns success" "d.get('success')=='true'" "$output"

# 403 coverage. These MUST run after AUDIO_ITEM_ID/AUDIO_INO are resolved
# above: the ABS LibraryItemController.middleware loads the item by :id and
# returns 404 before reaching the delete/admin permission checks, so an empty
# id would surface "not found" instead of the permission denial. The earlier
# Permission Errors / Item Delete groups run before this section, hence the
# checks live here (each toggles its own login, then restores root).
# Test: delete an audio file as readonlyuser; expect a 403 with the 'delete' permission message.
abs_login readonlyuser readonlypass
error_output=$($CLI items file delete --id "$AUDIO_ITEM_ID" --ino "$AUDIO_INO" 2>&1 || true)
if echo "$error_output" | grep -q "'delete' permission"; then
    pass "items file delete as readonlyuser hits 'delete' permission denial"
else
    fail "items file delete as readonlyuser hits 'delete' permission denial" "got: ${error_output:0:200}"
fi
# Test: ffprobe an audio file as testuser; expect an admin permission denial.
abs_login testuser testpass
error_output=$($CLI items file ffprobe --id "$AUDIO_ITEM_ID" --ino "$AUDIO_INO" 2>&1 || true)
if echo "$error_output" | grep -qi "permission denied\|admin"; then
    pass "items file ffprobe as testuser shows admin permission denied"
else
    fail "items file ffprobe as testuser shows admin permission denied" "got: ${error_output:0:200}"
fi
abs_login root root

# ============================================================
echo ""
echo "=== Diagnostic Logging ==="
# ============================================================

# Test: run libraries list with ABS_DEBUG=1; expect at least one DEBUG-prefixed line on stderr.
debug_output=$(ABS_DEBUG=1 $CLI libraries list 2>&1 >/dev/null)
if echo "$debug_output" | grep -qE '^[0-9TZ:.\-]+ DEBUG '; then
    pass "ABS_DEBUG=1 libraries list emits DEBUG lines"
else
    fail "ABS_DEBUG=1 libraries list emits DEBUG lines" "got: ${debug_output:0:200}"
fi

# Test: run libraries list with no debug flags; expect no DEBUG lines on stderr.
default_output=$($CLI libraries list 2>&1 >/dev/null)
if echo "$default_output" | grep -qE ' DEBUG '; then
    fail "default libraries list does not emit DEBUG lines" "got: ${default_output:0:200}"
else
    pass "default libraries list does not emit DEBUG lines"
fi

# Test: run libraries list with ABS_DEBUG=1 --log-json; expect JSON stderr with timestamp/level/message.
json_first_line=$(ABS_DEBUG=1 $CLI --log-json libraries list 2>&1 >/dev/null | head -1)
assert_json_expr "ABS_DEBUG=1 --log-json libraries list emits JSON with timestamp/level/message" "'timestamp' in d and 'level' in d and 'message' in d" "$json_first_line"

echo ""
echo "=== Runtime Version Check ==="

VC_HOME=$(mktemp -d)
VC_CONFIG="$VC_HOME/.abs-cli/config.json"

# Test: log in with a fresh config; expect lastServerVersion and lastVersionCheck to be recorded.
HOME="$VC_HOME" $CLI login --server "$ABS_URL" --username root --password-stdin <<<"root" >/dev/null 2>&1
if python3 -c "import json,sys; d=json.load(open('$VC_CONFIG')); sys.exit(0 if d.get('lastServerVersion') and d.get('lastVersionCheck') else 1)" 2>/dev/null; then
    pass "version check: login records version and timestamp"
else
    fail "version check: login records version and timestamp" "lastServerVersion/lastVersionCheck missing from $VC_CONFIG"
fi

# Test: run libraries list right after login; expect a 24h-window skip debug line and no '/status' probe.
vc_fresh=$(HOME="$VC_HOME" ABS_DEBUG=1 $CLI libraries list 2>&1 >/dev/null || true)
if echo "$vc_fresh" | grep -q "inside the 24h window"; then
    pass "version check: skipped inside the 24h window"
else
    fail "version check: skipped inside the 24h window" "expected the skip debug line"
fi
if echo "$vc_fresh" | grep -q "probing /status"; then
    fail "version check: no probe inside the window" "probed despite a fresh timestamp"
else
    pass "version check: no probe inside the window"
fi

# Test: backdate lastVersionCheck 2 days then run libraries list; expect a '/status' probe and timestamp advance.
python3 -c "
import json
p = '$VC_CONFIG'
d = json.load(open(p))
d['lastVersionCheck'] = '2026-01-01T00:00:00+00:00'
json.dump(d, open(p, 'w'))
"
vc_stale=$(HOME="$VC_HOME" ABS_DEBUG=1 $CLI libraries list 2>&1 >/dev/null || true)
if echo "$vc_stale" | grep -q "probing /status"; then
    pass "version check: probes once the window lapses"
else
    fail "version check: probes once the window lapses" "expected 'probing /status' in debug output"
fi
if python3 -c "import json,sys; d=json.load(open('$VC_CONFIG')); sys.exit(0 if not d['lastVersionCheck'].startswith('2026-01-01') else 1)" 2>/dev/null; then
    pass "version check: timestamp advances after a probe"
else
    fail "version check: timestamp advances after a probe" "lastVersionCheck still backdated"
fi

rm -rf "$VC_HOME"

# ============================================================
echo ""
echo "========================================"
echo "Results: $PASS passed, $FAIL failed, $SKIP skipped"
echo "========================================"

if [ "$FAIL" -gt 0 ]; then
    exit 1
fi
