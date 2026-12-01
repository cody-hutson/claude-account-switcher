#!/usr/bin/env bash
# tests/t-60-quit-tag.sh - #60: quit <tag> closes only that tag's instance.
#
# Since macOS 27.2.1 the Dock can show several Claude instances on one icon,
# so a Dock icon no longer names an account, and quit --all's graceful step
# (`tell application "Claude" to quit`) names the app, not a process. quit
# <tag> finds the tag's PIDs and quits only those: an AppKit terminate to
# each (as its own Quit menu item does), then up to 15 s, then SIGTERM, then
# SIGKILL, then a final check, every step on those PIDs alone. Not running
# means nothing to do; undetermined means refuse with nothing signalled.
#
# The osascript fake records the AppKit terminate as TERMINATE <pid> and,
# with AS_FAKE_TERMINATE=graceful, makes that one process exit. The kill
# fake records every signal; a PID it does not list as alive is a STRAY.

set -uo pipefail
# shellcheck source=tests/lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh" || exit 2

# ---- Scenario ----------------------------------------------------------------

profile_dir() {
  if [[ "$1" == "primary" ]]; then
    printf '%s' "${AS_PROFILE_ROOT}/Claude"
  else
    printf '%s' "${AS_PROFILE_ROOT}/Claude-$1"
  fi
}

write_config() {
  {
    printf 'version = 1\n\n[accounts]\n'
    printf 'primary = { label = "Primary" }\n'
    printf 'tag-a = { label = "Alpha" }\n'
    printf 'tag-b = { label = "Beta" }\n'
  } > "${AS_STORE}/config.toml"
}

# scenario [ps fixture] [ps after quit]: three profiles configured; by
# default primary (501), tag-a (502) and tag-b (503) are running.
scenario() {
  new_case
  /bin/mkdir -p "$AS_STORE" "$(profile_dir primary)" "$(profile_dir tag-a)" "$(profile_dir tag-b)" \
    || harness_error "cannot create the profile folders"
  set_ps_fixture "${1:-ps-three.txt}" ${2:+"$2"}
  write_config
}

# Adds a main process for <tag> with PID <pid> to the case's table.
add_instance() {
  printf '%5s %s --user-data-dir=%s\n' "$1" "${AS_APP_BUNDLE}/Contents/MacOS/Claude" "$(profile_dir "$2")" \
    >> "$AS_FIXTURE_PS"
  printf '%s\n' "$1" >> "${AS_TEST_ROOT}/alive.txt"
}

history_text() {
  if [[ -f "${AS_STORE}/swap-history.log" ]]; then printf '%s' "$(< "${AS_STORE}/swap-history.log")"; fi
}

is_alive() {
  local p
  while IFS= read -r p; do [[ "$p" == "$1" ]] && return 0; done < "${AS_TEST_ROOT}/alive.txt"
  return 1
}

# untouched <pid>...: no kill call and no AppKit terminate names any of them.
untouched() {
  local l p bad=""
  while IFS= read -r l; do
    for p; do
      [[ "$l" == *$'\t'"$p" ]] && bad="${bad}  ${l}"$'\n'
    done
  done < <(calls_of kill; calls_of osascript)
  if [[ -n "$bad" ]]; then printf '    expected PIDs %s untouched, got:\n%s' "$*" "$bad"; return 1; fi
  return 0
}

# Lines of the signals sent (kill calls other than -0), as "<SIG> <pid>".
signals() {
  local l
  while IFS= read -r l; do
    case "$l" in
      "kill"$'\t'"-0"$'\t'*) ;;
      "kill"$'\t'*) l="${l#kill$'\t'-}"; printf '%s\n' "${l//$'\t'/ }" ;;
    esac
  done < <(calls_of kill)
}

# ---- quit <tag> ------------------------------------------------------------------

case_quits_only_that_tag() {
  scenario
  export AS_FAKE_TERMINATE=graceful
  run_switcher quit tag-a
  assert_rc 0 &&
    assert_called osascript $'TERMINATE\t502' &&
    assert_eq "$(count_lines "$(calls_of osascript | /usr/bin/grep -F $'TERMINATE\t')")" "1" "AppKit terminate calls" &&
    assert_not_contains "$(calls_of osascript)" "to quit" &&
    assert_eq "$(signals)" "" "signals sent" &&
    untouched 501 503 &&
    assert_eq "$(is_alive 502 && echo alive || echo gone)" "gone" "tag-a's PID 502" &&
    assert_eq "$(is_alive 501 && is_alive 503 && echo both || echo not)" "both" "primary 501 and tag-b 503 still running" &&
    assert_contains "$err$out" "Asking 'tag-a' (PID 502) to quit, as its Quit menu item does." &&
    assert_contains "$err$out" "Quit 'tag-a' (PID 502). No other instance was touched." &&
    assert_contains "$(history_text)" "QUIT tag=tag-a by=quit" &&
    assert_not_contains "$(history_text)" "502"
  result "#60: quit tag-a with three running -> only PID 502 asked to quit (AppKit), no quit by app name, 501 and 503 untouched" $?
}

case_ignores_graceful_gets_term() {
  scenario
  run_switcher quit tag-a
  assert_rc 0 &&
    assert_called osascript $'TERMINATE\t502' &&
    assert_eq "$(signals)" "TERM 502" "signals sent" &&
    untouched 501 503 &&
    assert_eq "$(count_lines "$(calls_of sleep | /usr/bin/grep -F $'sleep\t1')")" "15" "the 15 s graceful wait" &&
    assert_contains "$err$out" "'tag-a' (PID 502) did not quit within 15 s; sending SIGTERM to it."
  result "#60: tag-a ignores the graceful quit -> SIGTERM to 502 only, after the 15 s wait" $?
}

case_resists_term_gets_kill_then_fails() {
  scenario
  export AS_FAKE_KILL_EFFECTIVE=0
  run_switcher quit tag-a
  assert_rc 1 &&
    assert_eq "$(signals)" $'TERM 502\nKILL 502' "signals sent" &&
    untouched 501 503 &&
    assert_contains "$err" "'tag-a' (PID 502) is still running after SIGKILL."
  result "#60: tag-a survives SIGTERM and SIGKILL -> exit 1 naming PID 502; 501 and 503 never signalled" $?
}

case_profile_running_twice() {
  scenario
  add_instance 509 tag-a
  export AS_FAKE_TERMINATE=graceful
  run_switcher quit tag-a
  assert_rc 0 &&
    assert_called osascript $'TERMINATE\t502' &&
    assert_called osascript $'TERMINATE\t509' &&
    untouched 501 503 &&
    assert_eq "$(is_alive 502 || is_alive 509 && echo some || echo none)" "none" "tag-a's PIDs left running" &&
    assert_contains "$err$out" "Quit 'tag-a' (PIDs 502 509). No other instance was touched."
  result "#60: tag-a running twice -> both PIDs quit, others untouched" $?
}

case_not_running() {
  scenario ps-one-tag.txt
  run_switcher quit tag-b
  assert_rc 0 &&
    assert_never_called osascript &&
    assert_eq "$(signals)" "" "signals sent" &&
    assert_contains "$err$out" "'tag-b' is not running; nothing to quit." &&
    assert_not_contains "$(history_text)" "QUIT"
  result "#60: quit tag-b with tag-b not running -> exit 0, nothing signalled, no history row" $?
}

case_undetermined_refuses() {
  scenario ps-unresolved.txt
  run_switcher quit tag-a
  assert_rc 1 &&
    assert_never_called osascript &&
    assert_eq "$(signals)" "" "signals sent" &&
    assert_contains "$err" "Can't tell which instance is 'tag-a': an instance's profile is unknown" &&
    assert_contains "$err" "Nothing was quit."
  result "#60: an instance of unknown profile -> quit tag-a refuses (exit 1), nothing signalled" $?
}

case_ps_fails_refuses() {
  scenario
  printf '#!/bin/bash\n# as-fake: recording\nprintf "ps\\tFAILED\\n" >> "${AS_TEST_ROOT}/calls.log"\nexit 1\n' > "${AS_FAKES_DIR}/ps"
  /bin/chmod 755 "${AS_FAKES_DIR}/ps" || harness_error "cannot chmod the ps fake"
  run_switcher quit tag-a
  assert_rc 1 &&
    assert_never_called osascript &&
    assert_eq "$(signals)" "" "signals sent" &&
    assert_contains "$err" "Can't tell which instance is 'tag-a': the process table could not be read." &&
    assert_contains "$err" "Nothing was quit."
  result "#60: the process table can't be read -> quit tag-a refuses (exit 1), nothing signalled" $?
}

case_app_binary_missing_refuses() {
  scenario
  /bin/rm -f "$APP_MAIN_BIN"
  run_switcher quit tag-a
  assert_rc 1 &&
    assert_never_called osascript &&
    assert_eq "$(signals)" "" "signals sent" &&
    assert_contains "$err" "main binary is not at ${APP_MAIN_BIN}" &&
    assert_contains "$err" "Nothing was quit."
  result "#60: the app's main binary is missing -> quit tag-a refuses (exit 1), nothing signalled" $?
}

# ---- Controls: quit and quit --all as before ------------------------------------

case_quit_all_unchanged() {
  scenario ps-quit.txt ps-quit-after.txt
  export AS_FAKE_QUIT=graceful
  run_switcher quit --all
  assert_rc 0 &&
    assert_called osascript "to quit" &&
    assert_not_contains "$(calls_of osascript)" "TERMINATE" &&
    assert_contains "$(history_text)" "QUIT_ALL tags="
  result "#60 control: quit --all still quits every instance through the app's quit, with its QUIT_ALL row" $?
}

case_bare_quit_unchanged() {
  scenario ps-quit.txt ps-quit-after.txt
  export AS_FAKE_QUIT=graceful
  run_switcher quit
  assert_rc 0 &&
    assert_called osascript "to quit" &&
    assert_not_contains "$(calls_of osascript)" "TERMINATE" &&
    assert_contains "$(history_text)" "QUIT_ALL tags="
  result "#60 control: a bare quit is still quit --all" $?
}

case_quits_only_that_tag
case_ignores_graceful_gets_term
case_resists_term_gets_kill_then_fails
case_profile_running_twice
case_not_running
case_undetermined_refuses
case_ps_fails_refuses
case_app_binary_missing_refuses
case_quit_all_unchanged
case_bare_quit_unchanged
finish
