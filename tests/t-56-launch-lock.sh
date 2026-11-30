#!/usr/bin/env bash
# tests/t-56-launch-lock.sh - #56: two launches of the same tag at once open
# at most one instance.
#
# A launch that finds its tag not running takes the tag's launch lock
# (~/.claude/account-switcher/.launch-locks/<tag>) before it reads the
# process table again and opens. A second launch of the same tag that finds
# the lock held waits for it (up to 30 s, polled every 0.5 s), then uses the
# instance the first one opened; if the lock is still held at the limit it
# refuses and opens nothing. A lock whose owner's PID is no longer running is
# cleared. A running tag is used without touching the lock (t-54).
#
# The two-run case starts one launch in the background with an open fake
# that waits on its first call until the case releases it, so the second
# launch runs while the first holds the lock: the one case here that needs a
# little real time, and it is bounded. The other cases plant a lock and use
# a sleep fake that, on a chosen call, stands in for the other run finishing
# (T56_* below). The kill fake reads a PID as alive when alive.txt lists it.

set -uo pipefail
# shellcheck source=tests/lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh" || exit 2

fid() { printf '%08x-0000-4000-8000-%012x' "$1" "$1"; }
ID_A="$(fid 20)"     # pinned to tag-a
ID_B="$(fid 21)"     # pinned to tag-b
ID_P="$(fid 22)"     # pinned to primary
NEW_PID=4242
HOLDER=777           # a live launch holding a lock
DEAD=778             # a launch that is no longer running
POLLS=60             # 30 s of 0.5 s polls

# ---- Scenario ----------------------------------------------------------------

profile_dir() {
  if [[ "$1" == "primary" ]]; then
    printf '%s' "${AS_PROFILE_ROOT}/Claude"
  else
    printf '%s' "${AS_PROFILE_ROOT}/Claude-$1"
  fi
}

# record <tag> <id>: the tag's profile records <id>.
record() {
  printf '{\n  "lastKnownAccountUuid": "%s",\n  "windowSizeWasSignedIn": true\n}\n' "$2" \
    > "$(profile_dir "$1")/config.json"
}

write_config() {
  local pin
  {
    printf 'version = 1\n\n[accounts]\n'
    printf 'primary = { label = "Primary" }\n'
    printf 'tag-a = { label = "Alpha" }\n'
    printf 'tag-b = { label = "Beta" }\n'
    printf '\n[identity]\n'
    for pin; do printf '%s = "%s"\n' "${pin%%=*}" "${pin#*=}"; done
  } > "${AS_STORE}/config.toml"
}

# Three profiles on their pinned accounts, tag-a running as PID 502 (tag-b
# not running), setfront verifies, an open starts PID $NEW_PID, and the
# sleep fake below.
scenario() {
  new_case
  /bin/mkdir -p "$AS_STORE" "$(profile_dir primary)" "$(profile_dir tag-a)" "$(profile_dir tag-b)" \
    || harness_error "cannot create the profile folders"
  set_ps_fixture ps-one-tag.txt
  write_config "tag-a=${ID_A}" "tag-b=${ID_B}" "primary=${ID_P}"
  record tag-a "$ID_A"
  record tag-b "$ID_B"
  record primary "$ID_P"
  AS_FAKE_OPEN_SPAWNS_PID="$NEW_PID"
  AS_FAKE_FRONT_AFTER_SETFRONT=target
  export AS_FAKE_OPEN_SPAWNS_PID AS_FAKE_FRONT_AFTER_SETFRONT
  unset T56_AT T56_UNLOCK T56_ROW T56_ROW_PID T56_UPDATE_LOCK
  event_sleep_fake
}

lock_dir() { printf '%s' "${AS_STORE}/.launch-locks/$1"; }

# plant_lock <tag> <owner pid|""> [alive]: a lock another launch took. An
# empty PID writes an owner file with no PID in it; "alive" lists the PID
# in alive.txt.
plant_lock() {
  local d
  d="$(lock_dir "$1")"
  /bin/mkdir -p "$d" || harness_error "cannot plant the lock"
  if [[ -n "$2" ]]; then
    printf 'pid=%s started_epoch=%s started_utc=2026-11-30T00:00:00Z\n' "$2" "$(/bin/date +%s)" > "${d}/owner"
  else
    : > "${d}/owner"
  fi
  if [[ "${3:-}" == "alive" ]]; then printf '%s\n' "$2" >> "${AS_TEST_ROOT}/alive.txt"; fi
}

# The case's sleep: records the call and returns at once. On call number
# $T56_AT it stands in for another run finishing: it removes the lock
# $T56_UNLOCK, adds the process-table row $T56_ROW (PID $T56_ROW_PID), and
# takes the update lock $T56_UPDATE_LOCK, each only when set. Builtins only.
event_sleep_fake() {
  /bin/cat > "${AS_FAKES_DIR}/sleep" <<'FAKE'
#!/bin/bash
# as-fake: recording
line="sleep"
for arg; do line="${line}"$'\t'"${arg}"; done
printf '%s\n' "$line" >> "${AS_TEST_ROOT}/calls.log"
if [[ -n "${T56_AT:-}" ]]; then
  n=0
  while IFS= read -r l || [[ -n "$l" ]]; do
    case "$l" in sleep*) n=$((n + 1)) ;; esac
  done < "${AS_TEST_ROOT}/calls.log"
  if [[ "$n" == "$T56_AT" ]]; then
    if [[ -n "${T56_UNLOCK:-}" ]]; then /bin/rm -f "${T56_UNLOCK}/owner"; /bin/rmdir "$T56_UNLOCK"; fi
    if [[ -n "${T56_ROW:-}" ]]; then
      printf '%s\n' "$T56_ROW" >> "$AS_FIXTURE_PS"
      printf '%s\n' "$T56_ROW_PID" >> "${AS_TEST_ROOT}/alive.txt"
    fi
    if [[ -n "${T56_UPDATE_LOCK:-}" ]]; then
      /bin/mkdir -p "$T56_UPDATE_LOCK"
      printf 'pid=779 started_epoch=%s started_utc=2026-11-30T00:00:00Z\n' "$(/bin/date +%s)" > "${T56_UPDATE_LOCK}/owner"
      printf '779\n' >> "${AS_TEST_ROOT}/alive.txt"
    fi
  fi
fi
exit 0
FAKE
  /bin/chmod 755 "${AS_FAKES_DIR}/sleep" || harness_error "cannot chmod the sleep fake"
}

# A process-table row for <tag> with PID <pid>, as add_instance writes it.
instance_row() {
  printf '%5s %s --user-data-dir=%s' "$1" "${AS_APP_BUNDLE}/Contents/MacOS/Claude" "$(profile_dir "$2")"
}

history_text() {
  if [[ -f "${AS_STORE}/swap-history.log" ]]; then printf '%s' "$(< "${AS_STORE}/swap-history.log")"; fi
}

# ---- Two launches at once ------------------------------------------------------

# The open fake moves to fakes/real/open (so it still records itself as
# "open"); in its place, a wrapper whose first call marks open-entered and
# waits, up to 10 s, for open-release before going on.
blocking_open_fake() {
  /bin/mkdir -p "${AS_FAKES_DIR}/real" || harness_error "cannot create fakes/real"
  /bin/mv "${AS_FAKES_DIR}/open" "${AS_FAKES_DIR}/real/open" || harness_error "cannot move the open fake"
  /bin/cat > "${AS_FAKES_DIR}/open" <<'FAKE'
#!/bin/bash
# as-fake: recording
# Wraps fakes/real/open; its first call waits for the case.
if [[ ! -e "${AS_TEST_ROOT}/open-entered" ]]; then
  : > "${AS_TEST_ROOT}/open-entered"
  n=0
  while [[ ! -e "${AS_TEST_ROOT}/open-release" && $n -lt 200 ]]; do /bin/sleep 0.05; n=$((n + 1)); done
fi
exec "${0%/*}/real/open" "$@"
FAKE
  /bin/chmod 755 "${AS_FAKES_DIR}/open" || harness_error "cannot chmod the open wrapper"
}

case_two_launches_open_once() {
  local bg n=0 rc_a out_a
  scenario
  blocking_open_fake
  (
    cd "$AS_TEST_ROOT" || exit 2
    _child_env
    exec /bin/bash "$SWITCHER" launch tag-b
  ) > "${AS_TEST_ROOT}/.run-out-a" 2> "${AS_TEST_ROOT}/.run-err-a" < /dev/null &
  bg=$!
  # Run A is a live launch: its PID is the one its lock names.
  printf '%s\n' "$bg" >> "${AS_TEST_ROOT}/alive.txt"
  while [[ ! -e "${AS_TEST_ROOT}/open-entered" && $n -lt 200 ]]; do /bin/sleep 0.05; n=$((n + 1)); done
  if [[ ! -e "${AS_TEST_ROOT}/open-entered" ]]; then
    : > "${AS_TEST_ROOT}/open-release"
    wait "$bg"
    harness_error "the first launch never reached open; it printed: $(< "${AS_TEST_ROOT}/.run-out-a") $(< "${AS_TEST_ROOT}/.run-err-a")"
  fi
  # Run B, while A holds the lock and is still opening.
  run_switcher launch tag-b
  : > "${AS_TEST_ROOT}/open-release"
  wait "$bg"
  rc_a=$?
  out_a="$(< "${AS_TEST_ROOT}/.run-out-a")"
  assert_eq "$(count_lines "$(calls_of open)")" "1" "open calls (both runs)" &&
    assert_rc 1 &&
    assert_contains "$err" "Another launch of 'tag-b' is opening it (PID ${bg})" &&
    assert_contains "$err" "still holds the launch lock ~/.claude/account-switcher/.launch-locks/tag-b" &&
    assert_eq "$rc_a" "0" "first run's exit" &&
    assert_eq "$out_a" "tag=tag-b pid=${NEW_PID} front=yes account=\"Beta\" status=match" "first run's closing line" &&
    assert_eq "$([[ -e "$(lock_dir tag-b)" ]] && echo present || echo gone)" "gone" "the lock after both runs"
  result "#56: two launches of tag-b at once -> one open; the second waits, then refuses (the first still holds the lock)" $?
}

# ---- Another launch holds the lock --------------------------------------------

case_lock_released_tag_now_running() {
  scenario
  plant_lock tag-b "$HOLDER" alive
  T56_AT=3
  T56_UNLOCK="$(lock_dir tag-b)"
  T56_ROW="$(instance_row 4243 tag-b)"
  T56_ROW_PID=4243
  export T56_AT T56_UNLOCK T56_ROW T56_ROW_PID
  run_switcher launch tag-b
  assert_rc 0 &&
    assert_never_called open &&
    assert_eq "$out" "tag=tag-b pid=4243 front=yes account=\"Beta\" status=match" "stdout (the closing line only)" &&
    assert_contains "$err" "Another launch of 'tag-b' is opening it (PID ${HOLDER}); waiting up to 30 s" &&
    assert_contains "$err" "Using the running instance for 'tag-b' (PID 4243); not opening another." &&
    assert_not_contains "$(history_text)" "LAUNCH"
  result "#56: the other launch finishes mid-wait with tag-b running -> its instance is used, nothing opened" $?
}

case_lock_never_released() {
  scenario
  plant_lock tag-b "$HOLDER" alive
  run_switcher launch tag-b
  assert_rc 1 &&
    assert_never_called open &&
    assert_eq "$(count_lines "$(calls_of sleep)")" "$POLLS" "sleeps (30 s of 0.5 s polls)" &&
    assert_contains "$err" "Another launch of 'tag-b' (PID ${HOLDER}) still holds the launch lock ~/.claude/account-switcher/.launch-locks/tag-b after 30 s" &&
    assert_contains "$err" "trash ~/.claude/account-switcher/.launch-locks/tag-b" &&
    assert_contains "$(< "$(lock_dir tag-b)/owner")" "pid=${HOLDER} " &&
    assert_not_contains "$(history_text)" "LAUNCH"
  result "#56: the other launch still holds the lock at 30 s -> exit 1, nothing opened, its lock left alone" $?
}

case_abandoned_lock_cleared() {
  scenario
  plant_lock tag-b "$DEAD"
  run_switcher launch tag-b
  assert_rc 0 &&
    assert_eq "$(count_lines "$(calls_of open)")" "1" "open calls" &&
    assert_contains "$err" "Cleared the launch lock for 'tag-b' left by PID ${DEAD}, which is no longer running." &&
    assert_eq "$out" "tag=tag-b pid=${NEW_PID} front=yes account=\"Beta\" status=match" "stdout (the closing line only)" &&
    assert_eq "$([[ -e "$(lock_dir tag-b)" ]] && echo present || echo gone)" "gone" "the lock after the run" &&
    assert_eq "$([[ -e "$(lock_dir tag-b).clearing" ]] && echo present || echo gone)" "gone" "the clearing hold after the run"
  result "#56: a lock whose owner is no longer running -> cleared, tag-b opened once, nothing left behind" $?
}

case_owner_unreadable_counts_as_held() {
  # A run makes the lock folder a moment before it writes the owner file,
  # so a lock with no PID in it is held, never abandoned.
  scenario
  plant_lock tag-b ""
  run_switcher launch tag-b
  assert_rc 1 &&
    assert_never_called open &&
    assert_contains "$err" "Another launch of 'tag-b' (PID unknown) still holds the launch lock" &&
    assert_eq "$([[ -d "$(lock_dir tag-b)" ]] && echo present || echo gone)" "present" "the lock (not cleared)"
  result "#56: a lock with no readable PID counts as held -> exit 1 at the limit, nothing opened" $?
}

case_update_starts_during_wait() {
  scenario
  plant_lock tag-b "$HOLDER" alive
  T56_AT=2
  T56_UNLOCK="$(lock_dir tag-b)"
  T56_UPDATE_LOCK="${AS_STORE}/.update.lock"
  export T56_AT T56_UNLOCK T56_UPDATE_LOCK
  run_switcher launch tag-b
  assert_rc 1 &&
    assert_never_called open &&
    assert_contains "$err" "An update is running" &&
    assert_eq "$([[ -e "$(lock_dir tag-b)" ]] && echo present || echo gone)" "gone" "the launch lock after the refusal"
  result "#56: update takes its lock while launch waits -> launch refuses once it has the lock, nothing opened" $?
}

# ---- Controls ---------------------------------------------------------------------

case_other_tag_lock_no_wait() {
  scenario
  plant_lock tag-a "$HOLDER" alive
  run_switcher launch tag-b
  assert_rc 0 &&
    assert_eq "$(count_lines "$(calls_of open)")" "1" "open calls" &&
    assert_not_contains "$err" "Another launch" &&
    assert_eq "$out" "tag=tag-b pid=${NEW_PID} front=yes account=\"Beta\" status=match" "stdout (the closing line only)"
  result "#56 control: tag-a's lock held -> launch tag-b opens without waiting" $?
}

case_running_tag_ignores_lock() {
  scenario
  plant_lock tag-a "$HOLDER" alive
  run_switcher launch tag-a
  assert_rc 0 &&
    assert_never_called open &&
    assert_not_contains "$err" "Another launch" &&
    assert_eq "$out" "tag=tag-a pid=502 front=yes account=\"Alpha\" status=match" "stdout (the closing line only)" &&
    assert_contains "$(< "$(lock_dir tag-a)/owner")" "pid=${HOLDER} "
  result "#56 control: tag-a running -> its instance is used without waiting, its lock untouched" $?
}

case_normal_launch_leaves_no_lock() {
  scenario
  run_switcher launch tag-b
  assert_rc 0 &&
    assert_eq "$(count_lines "$(calls_of open)")" "1" "open calls" &&
    assert_eq "$([[ -e "$(lock_dir tag-b)" ]] && echo present || echo gone)" "gone" "the lock after the run"
  result "#56 control: launch tag-b with no lock held -> one open, no lock left behind" $?
}

# ---- install.sh --check ------------------------------------------------------------

case_install_check_skips_launch_locks() {
  local D
  new_case
  D="$HOME/.claude/account-switcher"
  /bin/mkdir -p "$D" "$HOME/.claude/commands"
  /bin/cp "$REPO/account-switcher.sh" "$D/account-switcher.sh"
  /bin/chmod 755 "$D/account-switcher.sh"
  /bin/cp "$REPO/commands/account-switcher.md" "$HOME/.claude/commands/account-switcher.md"
  /bin/mkdir -p "$D/.launch-locks/tag-a"
  printf 'pid=777 started_epoch=1 started_utc=2026-11-30T00:00:00Z\n' > "$D/.launch-locks/tag-a/owner"
  run_install --check
  assert_rc 0 &&
    assert_not_contains "$out" "leftover" &&
    assert_contains "$out" "Install matches this repo."
  result "#56: install.sh --check treats .launch-locks as runtime state, not a leftover" $?
}

case_two_launches_open_once
case_lock_released_tag_now_running
case_lock_never_released
case_abandoned_lock_cleared
case_owner_unreadable_counts_as_held
case_update_starts_during_wait
case_other_tag_lock_no_wait
case_running_tag_ignores_lock
case_normal_launch_leaves_no_lock
case_install_check_skips_launch_locks
finish
