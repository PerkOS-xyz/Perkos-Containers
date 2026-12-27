#!/usr/bin/env bash
# Local-only unit tests for snapshot.sh / restore.sh.
#
# These cover the paths that don't need a real S3:
#   1. No S3 URI → both scripts skip with JSON status (no-op)
#   2. Missing source dir → snapshot skips
#   3. A folder that changes while it is packed, in every runtime (stand-ins
#      for tar and aws)
#   4. A failed periodic backup leaves its reason in the container log
#
# The AWS-touching paths (upload + download + untar) are covered by the smoke
# test against a localstack or real account separately.
#
# Designed to run in CI on every push.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SNAPSHOT="$REPO_ROOT/images/hermes/snapshot.sh"
RESTORE="$REPO_ROOT/images/hermes/restore.sh"

PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); printf '  ✓ %s\n' "$*"; }
fail() { FAIL=$((FAIL + 1)); printf '  ✗ %s\n' "$*" >&2; }

# Each test runs in a sub-shell so env tweaks don't leak.
test_snapshot_noop_when_uri_unset() {
  echo "snapshot.sh no-op when PERKOS_HIBERNATION_S3_URI is unset"
  local out
  out="$(env -u PERKOS_HIBERNATION_S3_URI HERMES_HOME=/tmp/does-not-exist bash "$SNAPSHOT" 2>/dev/null)"
  if echo "$out" | grep -qE '"skipped":\s*true'; then
    pass "exit code 0 + skipped JSON"
  else
    fail "expected '\"skipped\": true' in output, got: $out"
  fi
}

test_restore_noop_when_uri_unset() {
  echo "restore.sh no-op when PERKOS_HIBERNATION_S3_URI is unset"
  local out
  out="$(env -u PERKOS_HIBERNATION_S3_URI HERMES_HOME=/tmp/x bash "$RESTORE" 2>/dev/null)"
  if echo "$out" | grep -qE '"skipped":\s*true'; then
    pass "exit code 0 + skipped JSON"
  else
    fail "expected '\"skipped\": true' in output, got: $out"
  fi
}

test_snapshot_skips_when_source_missing() {
  echo "snapshot.sh skips when source dir missing"
  local tmp
  tmp="$(mktemp -d)"
  rmdir "$tmp"  # delete so it's a missing dir
  local out
  # A KMS key is required before the source check (we never snapshot
  # unencrypted), so set a dummy one to reach the source-missing path.
  out="$(PERKOS_HIBERNATION_S3_URI=s3://x/y/ PERKOS_HIBERNATION_KMS_KEY=alias/test HERMES_HOME="$tmp" bash "$SNAPSHOT" 2>/dev/null || true)"
  if echo "$out" | grep -qE '"reason":\s*"source missing"'; then
    pass "no source dir → graceful skip"
  else
    fail "expected source-missing skip, got: $out"
  fi
}

test_snapshot_skips_when_no_kms() {
  echo "snapshot.sh refuses (skips) when no KMS key — never uploads plaintext"
  local out
  out="$(PERKOS_HIBERNATION_S3_URI=s3://x/y/ env -u PERKOS_HIBERNATION_KMS_KEY HERMES_HOME=/tmp bash "$SNAPSHOT" 2>/dev/null || true)"
  if echo "$out" | grep -qE '"reason":\s*"no KMS key"'; then
    pass "no KMS key → graceful skip (no plaintext upload)"
  else
    fail "expected no-KMS skip, got: $out"
  fi
}

test_snapshot_exit_codes() {
  echo "snapshot.sh exits 0 on no-op paths"
  if env -u PERKOS_HIBERNATION_S3_URI bash "$SNAPSHOT" >/dev/null 2>&1; then
    pass "exit 0 when URI unset"
  else
    fail "expected exit 0, got non-zero"
  fi
}

# Stand-ins for the tests below. `tar` packs for real and then does what the next
# word in TAR_CHANGED says: a name = tar says it changed, <name = tar says it got
# shorter, +name = it was written and tar says nothing, 0name = it appeared empty,
# - = nothing, ! = a real error. `aws` hands out a key and notes every upload; `sleep` works once and then stops the
# entrypoint's loop.
make_stand_ins() {
  local dir="$1" real_tar
  real_tar="$(command -v tar)"
  mkdir -p "$dir/bin" "$dir/once" "$dir/home"
  echo hello > "$dir/home/note.txt"
  : > "$dir/packs"
  : > "$dir/uploads"
  cat > "$dir/bin/tar" <<SH
#!/usr/bin/env bash
"$real_tar" "\$@" || exit \$?
[[ "\$1" == "-czf" ]] || exit 0
echo x >> "$dir/packs"
names=(\$TAR_CHANGED)
name="\${names[\$(( \$(wc -l < "$dir/packs") - 1 ))]:--}"
case "\$name" in
  -) exit 0 ;;
  !) echo "tar: ./x: Cannot open: Input/output error" >&2; exit 2 ;;
  +*) echo x >> "$dir/home/\${name#+}" ;;
  0*) : > "$dir/home/\${name#0}" ;;
  "<"*) echo "tar: \${name#<}: File shrank by 5 bytes; padding with zeros" >&2; exit 1 ;;
  *) echo "tar: \$name: file changed as we read it" >&2; exit 1 ;;
esac
SH
  cat > "$dir/bin/aws" <<SH
#!/usr/bin/env bash
case "\$1 \$2" in
  "kms generate-data-key") printf 'cGxhaW4=\\td3JhcHBlZA==\\n' ;;
  "s3 cp") [[ "\$3" != "-" ]] || cat >/dev/null; echo "\$4" >> "$dir/uploads" ;;
esac
SH
  printf '#!/bin/sh\nexit 0\n' > "$dir/bin/sleep"
  printf '#!/bin/sh\n[ ! -e "%s/slept" ] && touch "%s/slept"\n' "$dir" "$dir" > "$dir/once/sleep"
  chmod +x "$dir"/bin/* "$dir"/once/*
}

# $1 runtime, $2 what changes in each pack. Leaves the outcome in RC, PACKS and
# UPLOADS.
run_snapshot() {
  local dir
  dir="$(mktemp -d)"
  make_stand_ins "$dir"
  RC=0
  PATH="$dir/bin:$PATH" TAR_CHANGED="$2" \
    PERKOS_HIBERNATION_S3_URI=s3://x/y/ PERKOS_HIBERNATION_KMS_KEY=alias/test \
    PERKOS_RUNTIME="$1" PERKOS_STATE_DIR="$dir/home" \
    bash "$REPO_ROOT/images/$1/snapshot.sh" >/dev/null 2>&1 || RC=$?
  PACKS="$(wc -l < "$dir/packs" | tr -d ' ')"
  UPLOADS="$(wc -l < "$dir/uploads" | tr -d ' ')"
  rm -rf "$dir"
}

expect_snapshot() {
  local want="$1" got="exit $RC, $PACKS packs, $UPLOADS uploads"
  if [[ "$got" == "$want" ]]; then pass "$2"; else fail "$2: expected $want, got $got"; fi
}

test_snapshot_while_the_agent_works() {
  local rt
  for rt in hermes openclaw zeroclaw; do
    echo "$rt/snapshot.sh backs up a folder that changes while it is packed"
    if ! type mapfile >/dev/null 2>&1; then echo "  - skipped, needs bash 4"; continue; fi
    run_snapshot "$rt" "-"
    expect_snapshot "exit 0, 1 packs, 3 uploads" "nothing changed"
    run_snapshot "$rt" "."
    expect_snapshot "exit 0, 1 packs, 3 uploads" "only a folder's date changed: the pack is good"
    run_snapshot "$rt" "./notes.txt"
    expect_snapshot "exit 0, 1 packs, 3 uploads" "an ordinary file changed: the pack is good"
    run_snapshot "$rt" "./state.db-wal ./memory/main.sqlite -"
    expect_snapshot "exit 0, 3 packs, 3 uploads" "a database changed: packs again until it did not"
    run_snapshot "$rt" "./a.db ./a.db ./a.db ./a.db ./a.db"
    expect_snapshot "exit 2, 5 packs, 0 uploads" "a database changed every time: fails, uploads nothing"
    run_snapshot "$rt" "<./notes.json -"
    expect_snapshot "exit 0, 2 packs, 3 uploads" "a file got shorter: packs again"
    run_snapshot "$rt" "<./a <./a <./a <./a <./a"
    expect_snapshot "exit 2, 5 packs, 0 uploads" "a file got shorter every time: fails, uploads nothing"
    run_snapshot "$rt" "+state.db -"
    expect_snapshot "exit 0, 2 packs, 3 uploads" "a database was written and tar did not notice: one more pack"
    run_snapshot "$rt" "+a.db +a.db +a.db +a.db +a.db"
    expect_snapshot "exit 0, 2 packs, 3 uploads" "a database that never rests: one more pack, no more"
    run_snapshot "$rt" "0state.db-wal"
    expect_snapshot "exit 0, 1 packs, 3 uploads" "a database was only opened: the pack is good"
    run_snapshot "$rt" "!"
    expect_snapshot "exit 2, 1 packs, 0 uploads" "a real tar error: fails at once"
  done
}

test_failed_backup_is_logged() {
  local rt dir loop out
  for rt in hermes openclaw zeroclaw; do
    echo "$rt/docker-entrypoint.sh says why a periodic backup failed"
    dir="$(mktemp -d)"
    make_stand_ins "$dir"
    printf '%s\n' '#!/bin/sh' 'echo "{}"' "printf '%s\n' '[snapshot] ERROR: could not read ./a\\nb' >&2" 'exit 2' > "$dir/snapshot"
    chmod +x "$dir/snapshot"
    loop="$(sed -n '/while sleep "${PERKOS_SNAPSHOT_INTERVAL_SEC/,/^    done/p' "$REPO_ROOT/images/$rt/docker-entrypoint.sh" \
      | sed "s#/usr/local/bin/perkos-snapshot.sh#$dir/snapshot#")"
    out="$(PATH="$dir/once:$PATH" sh -euc "$loop" 2>&1 || true)"
    if [[ "$out" == 'perkos-entrypoint: state snapshot FAILED: [snapshot] ERROR: could not read ./a\nb ' ]]; then
      pass "one line with the reason"
    else
      fail "expected one line with the reason, got: $out"
    fi
    rm -rf "$dir"
  done
}

test_help_runs() {
  echo "scripts have valid bash syntax"
  if bash -n "$SNAPSHOT"; then pass "snapshot.sh syntax OK"; else fail "snapshot.sh syntax error"; fi
  if bash -n "$RESTORE"; then pass "restore.sh syntax OK"; else fail "restore.sh syntax error"; fi
}

test_help_runs
test_snapshot_noop_when_uri_unset
test_restore_noop_when_uri_unset
test_snapshot_skips_when_source_missing
test_snapshot_skips_when_no_kms
test_snapshot_exit_codes
test_snapshot_while_the_agent_works
test_failed_backup_is_logged

echo
echo "Results: $PASS passed, $FAIL failed"
if [[ "$FAIL" -gt 0 ]]; then exit 1; fi
