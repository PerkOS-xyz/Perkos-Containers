#!/usr/bin/env bash
# Local-only unit tests for snapshot.sh / restore.sh.
#
# These cover the paths that don't need a real S3:
#   1. No S3 URI → both scripts skip with JSON status (no-op)
#   2. Missing source dir → snapshot skips
#   3. A folder that changes while it is packed, in every runtime (stand-ins
#      for tar and aws)
#   4. A failed periodic backup leaves its reason in the container log
#   5. A start that cannot read the backups never costs one of them (S3 is a folder)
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

# `aws` for restore.sh: S3 says how a look ends (empty, down), or which look in a
# row fails (a number); everything else about the snapshot is there and readable.
run_restore() {
  local dir
  dir="$(mktemp -d)"
  mkdir -p "$dir/bin" "$dir/home"
  : > "$dir/looks"
  cat > "$dir/bin/aws" <<SH
#!/usr/bin/env bash
down() { echo "An error occurred (SlowDown) when calling the ListObjectsV2 operation" >&2; exit 254; }
case "\$1 \$2" in
  "s3 ls")
    echo x >> "$dir/looks"
    [[ "$2" != down && "$2" != "\$(wc -l < "$dir/looks" | tr -d ' ')" ]] || down
    [[ "$2" != empty && "\$3" != *restore-directive ]] || exit 1
    printf '2026-12-26 00:00:00 5 state-20261226T000000Z.%s\n' key tar.enc ;;
  *) echo "stop here" >&2; exit 1 ;;
esac
SH
  chmod +x "$dir/bin/aws"
  RC=0
  OUT="$(PATH="$dir/bin:$PATH" PERKOS_HIBERNATION_S3_URI=s3://x/y/ PERKOS_STATE_DIR="$dir/home" \
    bash "$REPO_ROOT/images/$1/restore.sh" 2>&1)" || RC=$?
  rm -rf "$dir"
}

test_restore_tells_empty_from_unreachable() {
  local rt n
  for rt in hermes openclaw zeroclaw; do
    echo "$rt/restore.sh tells no snapshot from a look that failed"
    run_restore "$rt" empty
    if [[ "$RC" == 0 && "$OUT" == *'"reason":"no snapshot"'* ]]; then pass "nothing stored: starts fresh"; else fail "nothing stored: exit $RC, $OUT"; fi
    run_restore "$rt" down
    if [[ "$RC" == 1 && "$OUT" == *"could not look"* && "$OUT" != *skipped* ]]; then pass "S3 does not answer: says so and fails"; else fail "S3 does not answer: exit $RC, $OUT"; fi
    for n in 1 2 3 4; do
      run_restore "$rt" "$n"
      if [[ "$RC" == 1 && "$OUT" == *"could not look"* && "$OUT" != *skipped* ]]; then pass "look $n fails: never taken for no snapshot"; else fail "look $n fails: exit $RC, $OUT"; fi
    done
  done
}

test_failed_restore_is_tried_again() {
  local rt fails want dir block out
  for rt in hermes openclaw zeroclaw; do
    echo "$rt/docker-entrypoint.sh tries a restore again and asks to keep the older backups"
    block="$(sed -n '/^for TRY in 1 2 3; do$/,/^done$/p' "$REPO_ROOT/images/$rt/docker-entrypoint.sh")"
    for fails in 0 1 3; do
      dir="$(mktemp -d)"
      mkdir "$dir/bin"
      : > "$dir/tries"
      printf '#!/bin/sh\nexit 0\n' > "$dir/bin/sleep"
      printf '#!/bin/sh\necho x >> "%s/tries"\n[ "$(wc -l < "%s/tries")" -gt %s ]\n' "$dir" "$dir" "$fails" > "$dir/restore"
      chmod +x "$dir/bin/sleep" "$dir/restore"
      out="$(PATH="$dir/bin:$PATH" sh -euc "${block//\/usr\/local\/bin\/perkos-restore.sh/$dir/restore}
        sh -c 'echo \"keeps \${PERKOS_KEEP_BACKUPS_UNTIL:-the usual}\"'" 2>&1 | tail -1) after $(wc -l < "$dir/tries" | tr -d ' ')"
      case "$fails" in 0) want="keeps the usual after 1" ;; 1) want="keeps the usual after 2" ;; 3) want="keeps [0-9]{8}T[0-9]{6}Z after 3" ;; esac
      if [[ "$out" =~ ^$want$ ]]; then pass "$fails failures: $out"; else fail "$fails failures: expected $want, got $out"; fi
      rm -rf "$dir"
    done
  done
}

# S3 as a folder, a clock that moves one second per look, and real tar and openssl.
# The calls that match DOWN fail.
make_bucket() {
  local dir="$1"
  mkdir -p "$dir/bin" "$dir/home" "$dir/s3"
  echo 0 > "$dir/clock"
  cat > "$dir/bin/aws" <<SH
#!/usr/bin/env bash
at() { case "\$1" in s3://*) echo "$dir/s3/\${1##*/}" ;; *) echo "\$1" ;; esac; }
[[ -z "\${DOWN:-}" || "\$*" != \$DOWN ]] || { echo "An error occurred (SlowDown)" >&2; exit 254; }
case "\$1 \$2" in
  "kms generate-data-key") printf 'cGxhaW4=\\td3JhcHBlZA==\\n' ;;
  "kms decrypt") echo cGxhaW4= ;;
  "s3 ls") rc=1; for f in "\$(at "\$3")"*; do [[ ! -e "\$f" ]] || { echo "2026-12-26 00:00:00 1 \${f##*/}"; rc=0; }; done; exit \$rc ;;
  "s3 rm") rm -f "\$(at "\$3")" ;;
  "s3 cp") if [[ "\$3" == - ]]; then cat > "\$(at "\$4")"; elif [[ "\$4" == - ]]; then cat "\$(at "\$3")"; else cp "\$(at "\$3")" "\$(at "\$4")"; fi ;;
esac
SH
  printf '#!/bin/sh\nn=$(($(cat "%s/clock") + 1)); echo $n > "%s/clock"; printf "20261226T%%06dZ\\n" $n\n' "$dir" "$dir" > "$dir/bin/date"
  printf '#!/bin/sh\nexit 0\n' > "$dir/bin/sleep"
  chmod +x "$dir"/bin/*
}

test_blank_start_costs_no_backup() {
  local rt dir block old before
  for rt in hermes openclaw zeroclaw; do
    echo "$rt: a start that cannot read the backups never costs one of them"
    if ! type mapfile >/dev/null 2>&1; then echo "  - skipped, needs bash 4"; continue; fi
    dir="$(mktemp -d)"
    make_bucket "$dir"
    run() { # $1 snapshot or restore; the environment decides the rest
      RC=0
      OUT="$(PATH="$dir/bin:$PATH" PERKOS_HIBERNATION_S3_URI=s3://x/y/ PERKOS_HIBERNATION_KMS_KEY=alias/test \
        PERKOS_RUNTIME="$rt" PERKOS_STATE_DIR="$dir/home" bash "$REPO_ROOT/images/$rt/$1.sh" 2>&1)" || RC=$?
    }
    count() { find "$dir/s3" -name 'state-*.tar.enc' | wc -l | tr -d ' '; }
    kept() { local ts; for ts in $old; do [[ -e "$dir/s3/state-$ts.tar.enc" && -e "$dir/s3/state-$ts.key" ]] || return 1; done; }
    check() { if eval "$1"; then pass "$2"; else fail "$2: exit $RC, $(count) backups, $OUT"; fi; }

    # Names that only look like ours are there all the time.
    touch "$dir/s3/restore-directive.bak" "$dir/s3/keep-until.bak" "$dir/s3/state-20991231T000000Z.tar.enc.bak" "$dir/s3/copy state-20991231T000000Z.tar.enc"
    echo "what I learnt" > "$dir/home/memory.txt"
    for _ in 1 2 3 4 5 6 7; do run snapshot; done
    old="$(cd "$dir/s3" && ls state-*.tar.enc | sed -E 's/^state-(.*)\.tar\.enc$/\1/' | tr '\n' ' ')"
    check '[[ "$old" == "20261226T000003Z 20261226T000004Z 20261226T000005Z 20261226T000006Z 20261226T000007Z " ]]' "a normal agent keeps its last 5"

    # S3 does not answer when the agent starts, and is back a moment later.
    block="$(sed -n '/^for TRY in 1 2 3; do$/,/^done$/p' "$REPO_ROOT/images/$rt/docker-entrypoint.sh")"
    printf '#!/bin/sh\nDOWN="s3 ls *" exec bash "%s"\n' "$REPO_ROOT/images/$rt/restore.sh" > "$dir/restore"
    chmod +x "$dir/restore"
    PERKOS_KEEP_BACKUPS_UNTIL="$(PATH="$dir/bin:$PATH" PERKOS_HIBERNATION_S3_URI=s3://x/y/ PERKOS_STATE_DIR="$dir/home" \
      sh -euc "${block//\/usr\/local\/bin\/perkos-restore.sh/$dir/restore}
      echo \"\$PERKOS_KEEP_BACKUPS_UNTIL\"" 2>/dev/null | tail -1)"
    export PERKOS_KEEP_BACKUPS_UNTIL
    echo blank > "$dir/home/memory.txt"
    before="$(count)"
    DOWN="s3 cp - */keep-until" run snapshot
    check '[[ "$RC" == 1 && "$(count)" == "$before" ]]' "the mark cannot be written: no backup is made"
    for _ in 1 2 3 4 5 6 7; do run snapshot; done
    check 'kept && [[ "$(count)" == 10 ]]' "while it runs blank: the older 5 stay, next to its own last 5"

    unset PERKOS_KEEP_BACKUPS_UNTIL
    rm "$dir/home/memory.txt"
    run restore
    check '[[ "$RC" == 0 && "$(cat "$dir/home/memory.txt")" == blank ]]' "the next start takes the newest"
    for _ in 1 2 3 4 5 6 7; do run snapshot; done
    check 'kept && [[ "$(count)" == 10 ]]' "after the next start: the older 5 are still there"
    DOWN="s3 cp */keep-until -" run snapshot
    check 'kept && [[ "$RC" == 0 && "$(count)" == 11 ]]' "the mark cannot be read: nothing is deleted"

    printf 20261226T000007Z > "$dir/s3/restore-directive"
    rm "$dir/home/memory.txt"
    run restore
    check '[[ "$RC" == 0 && "$(cat "$dir/home/memory.txt")" == "what I learnt" && ! -e "$dir/s3/restore-directive" ]]' "an older backup can be chosen, and the agent has its memory back"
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
test_restore_tells_empty_from_unreachable
test_failed_restore_is_tried_again
test_blank_start_costs_no_backup

echo
echo "Results: $PASS passed, $FAIL failed"
if [[ "$FAIL" -gt 0 ]]; then exit 1; fi
