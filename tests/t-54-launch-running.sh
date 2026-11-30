#!/usr/bin/env bash
# tests/t-54-launch-running.sh - #54: launch never opens a second instance
# on a profile that already has one.
#
# `open -n` always starts a new process, and the app does not refuse a second
# instance on the same --user-data-dir, so two of them resume the same
# sessions and every session runs twice. launch now checks the tag first:
# running, it uses that instance (brings it to the front, opens nothing);
# undetermined, or with the app binary missing so nothing can be checked, it
# refuses. A tag that is not running opens as before (the controls).
#
# The open fake adds the new main process to the table
# (AS_FAKE_OPEN_SPAWNS_PID), so a case whose open is wrongly called still
# reaches a closing line; each case checks the open calls themselves.

set -uo pipefail
# shellcheck source=tests/lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh" || exit 2

fid() { printf '%08x-0000-4000-8000-%012x' "$1" "$1"; }
ID_A="$(fid 20)"     # pinned to tag-a
ID_B="$(fid 21)"     # pinned to tag-b
ID_P="$(fid 22)"     # pinned to primary
ID_X="$(fid 23)"     # pinned to no tag
NEW_PID=4242
USING_A="Using the running instance for 'tag-a' (PID 502); not opening another."
DOCK_HINT="If its window doesn't show, click its icon in the Dock to open one."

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

# A case with three profiles on their pinned accounts and the given process
# table (default: tag-a running as PID 502); setfront verifies, and an open
# would start PID $NEW_PID.
scenario() {
  new_case
  /bin/mkdir -p "$AS_STORE" "$(profile_dir primary)" "$(profile_dir tag-a)" "$(profile_dir tag-b)" \
    || harness_error "cannot create the profile folders"
  set_ps_fixture "${1:-ps-one-tag.txt}"
  write_config "tag-a=${ID_A}" "tag-b=${ID_B}" "primary=${ID_P}"
  record tag-a "$ID_A"
  record tag-b "$ID_B"
  record primary "$ID_P"
  AS_FAKE_OPEN_SPAWNS_PID="$NEW_PID"
  AS_FAKE_FRONT_AFTER_SETFRONT=target
  export AS_FAKE_OPEN_SPAWNS_PID AS_FAKE_FRONT_AFTER_SETFRONT
}

# Adds a main process for <tag> with PID <pid> to the case's table.
add_instance() {
  printf '%5s %s --user-data-dir=%s\n' "$1" "${AS_APP_BUNDLE}/Contents/MacOS/Claude" "$(profile_dir "$2")" \
    >> "$AS_FIXTURE_PS"
  printf '%s\n' "$1" >> "${AS_TEST_ROOT}/alive.txt"
}

# The setfront calls, as setfront:<pid> words.
rungs_tried() {
  local l rest words=""
  while IFS= read -r l || [[ -n "$l" ]]; do
    case "$l" in
      "lsappinfo"$'\t'"setfront"$'\t'*)
        rest="${l##*$'\t'}"
        words="${words} setfront:${rest#"#"}"
        ;;
    esac
  done < "${AS_TEST_ROOT}/calls.log"
  printf '%s' "${words# }"
}

last_line() {
  local l last=""
  while IFS= read -r l; do last="$l"; done <<< "$1"
  printf '%s' "$last"
}

history_text() {
  if [[ -f "${AS_STORE}/swap-history.log" ]]; then printf '%s' "$(< "${AS_STORE}/swap-history.log")"; fi
}

marker_text() {
  if [[ -f "${AS_STORE}/.statusline-marker" ]]; then printf '%s' "$(< "${AS_STORE}/.statusline-marker")"; fi
}

# ---- A running tag: use it, open nothing --------------------------------------

case_running_tag_is_used() {
  scenario
  printf 'tag-b\n' > "${AS_STORE}/.statusline-marker"
  run_switcher launch tag-a
  assert_rc 0 &&
    assert_never_called open &&
    assert_eq "$out" "tag=tag-a pid=502 front=yes account=\"Alpha\" status=match" "stdout (the closing line only)" &&
    assert_eq "$(rungs_tried)" "setfront:502" "rungs tried" &&
    assert_contains "$err" "$USING_A" &&
    assert_contains "$err" "$DOCK_HINT" &&
    assert_not_contains "$err" "Waiting up to" &&
    assert_eq "$(count_lines "$(calls_of sleep)")" "1" "sleeps (the front check's one pause; the 15 s wait would make 30)" &&
    assert_not_contains "$(history_text)" "LAUNCH" &&
    assert_eq "$(marker_text)" "tag-b" "statusline marker (unchanged)"
  result "#54: launch tag-a with tag-a running -> no open, no LAUNCH row, PID 502 brought to the front, closing line names it" $?
}

case_not_running_opens() {
  # Control: tag-b is not running, so launch opens it exactly as before.
  scenario
  run_switcher launch tag-b
  assert_rc 0 &&
    assert_eq "$(count_lines "$(calls_of open)")" "1" "open calls" &&
    assert_called open "--user-data-dir=$(profile_dir tag-b)" &&
    assert_eq "$out" "tag=tag-b pid=${NEW_PID} front=yes account=\"Beta\" status=match" "stdout" &&
    assert_contains "$(history_text)" "LAUNCH tag=tag-b udd=Claude-tag-b first_launch=false" &&
    assert_not_contains "$err" "not opening another"
  result "#54 control: launch tag-b with only tag-a running -> one open, the new PID, a LAUNCH row" $?
}

case_running_mismatch_still_refused() {
  # The account check runs first, as before: a MISMATCH refuses even when
  # the tag is running.
  scenario
  record tag-a "$ID_B"
  run_switcher launch tag-a
  assert_rc 1 &&
    assert_contains "$err" "(MISMATCH). Not launching." &&
    assert_never_called open &&
    assert_eq "$out" "" "stdout"
  result "#54: launch tag-a (running) on a MISMATCH is still refused by the account check, nothing opened" $?
}

case_force_never_opens_a_second() {
  # --force overrides the account check only, never the running check.
  scenario
  record tag-a "$ID_X"
  run_switcher launch tag-a --force
  assert_rc 0 &&
    assert_never_called open &&
    assert_contains "$err" "$USING_A" &&
    assert_eq "$out" "tag=tag-a pid=502 front=yes account=unrecognized status=MISMATCH" "stdout" &&
    assert_not_contains "$(history_text)" "LAUNCH"
  result "#54: launch tag-a --force with tag-a running -> no open; --force only overrides the account check" $?
}

case_two_instances_on_the_tag() {
  # The state this issue left behind: two instances on one profile. launch
  # names it, uses the first, and opens no third.
  scenario
  add_instance 509 tag-a
  run_switcher launch tag-a
  assert_rc 0 &&
    assert_never_called open &&
    assert_contains "$err" "2 instances are running for 'tag-a' (PIDs 502 509)" &&
    assert_contains "$err" "$USING_A" &&
    assert_eq "$(rungs_tried)" "setfront:502" "rungs tried" &&
    assert_eq "$out" "tag=tag-a pid=502 front=yes account=\"Alpha\" status=match" "stdout"
  result "#54: two instances already on tag-a -> named with both PIDs, the first is used, no third opened" $?
}

# ---- primary: the flagless instance --------------------------------------------

case_primary_running_is_used() {
  scenario ps-primary-only.txt
  run_switcher launch primary
  assert_rc 0 &&
    assert_never_called open &&
    assert_contains "$err" "Using the running instance for 'primary' (PID 501); not opening another." &&
    assert_eq "$out" "tag=primary pid=501 front=yes account=\"Primary\" status=match" "stdout"
  result "#54: launch primary with the one flagless instance running -> it is used, no open" $?
}

case_primary_opens_with_other_tags() {
  # Control: only tags run (and a process that merely mentions primary's
  # folder), so primary is not running and opens without the flag.
  scenario ps-tags-only.txt
  run_switcher launch primary
  assert_rc 0 &&
    assert_eq "$(calls_of open)" "open"$'\t-n\t-a\tClaude' "open call" &&
    assert_eq "$out" "tag=primary pid=${NEW_PID} front=yes account=\"Primary\" status=match" "stdout"
  result "#54 control: launch primary with only tag-a and tag-b running -> opens primary, flagless" $?
}

# ---- Can't tell: refuse --------------------------------------------------------

case_undetermined_refuses() {
  # ps-unresolved holds instances whose profile can't be told (no lsof
  # fixture), and none of them reads as tag-b: one of them could be tag-b.
  scenario ps-unresolved.txt
  run_switcher launch tag-b
  assert_rc 1 &&
    assert_never_called open &&
    assert_contains "$err" "Can't tell whether 'tag-b' is already running" &&
    assert_contains "$err" "Not launching" &&
    assert_not_contains "$(history_text)" "LAUNCH" &&
    assert_eq "$out" "" "stdout"
  result "#54: an instance of unknown profile, none reading tag-b -> launch tag-b refuses (exit 1), nothing opened" $?
}

case_ps_fails_refuses() {
  scenario
  printf '#!/bin/bash\n# as-fake: recording\nprintf "ps\\tFAILED\\n" >> "${AS_TEST_ROOT}/calls.log"\nexit 1\n' > "${AS_FAKES_DIR}/ps"
  /bin/chmod 755 "${AS_FAKES_DIR}/ps" || harness_error "cannot chmod the ps fake"
  run_switcher launch tag-b
  assert_rc 1 &&
    assert_never_called open &&
    assert_contains "$err" "Can't tell whether 'tag-b' is already running" &&
    assert_contains "$err" "process table could not be read"
  result "#54: the process table can't be read -> launch refuses (exit 1), nothing opened" $?
}

case_app_binary_missing_refuses() {
  # launch now depends on detection, so it joins the commands that refuse
  # when the app's main binary isn't where detection looks.
  scenario ps-no-claude.txt
  /bin/rm -f "$APP_MAIN_BIN"
  run_switcher launch tag-b
  assert_rc 1 &&
    assert_never_called open &&
    assert_contains "$err" "main binary is not at ${APP_MAIN_BIN}" &&
    assert_contains "$err" "Nothing was launched." &&
    assert_not_contains "$(history_text)" "LAUNCH"
  result "#54: the app's main binary is missing -> launch refuses (exit 1) before opening anything" $?
}

case_running_tag_is_used
case_not_running_opens
case_running_mismatch_still_refused
case_force_never_opens_a_second
case_two_instances_on_the_tag
case_primary_running_is_used
case_primary_opens_with_other_tags
case_undetermined_refuses
case_ps_fails_refuses
case_app_binary_missing_refuses
finish
