#!/usr/bin/env bash
# tests/t-57-front-pid-format.sh - #57: the front check reads the PID from
# both forms lsappinfo prints.
#
# front_pid asks `lsappinfo info -only pid <ASN>` for the front application's
# PID. The form it was written against prints "pid"=<n>. In shells running
# inside Claude, lsappinfo ignores -only and prints a reduced block with NULL
# fields and the PID as "pid = <n>" partway along a line, which the old
# pattern never matched: front_pid printed nothing, so every launch, swap and
# signin reported front=no, even with the window in front. The lsappinfo fake
# prints that block word for word when AS_FAKE_LSAPPINFO_INFO_FORMAT=reduced.
# The front_pid cases also check the raw form the fake printed, so they
# cannot pass on the wrong form; the bring_to_front and launch cases set the
# same form through scenario but do not read the raw output.

set -uo pipefail
# shellcheck source=tests/lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh" || exit 2

fid() { printf '%08x-0000-4000-8000-%012x' "$1" "$1"; }
ID_A="$(fid 20)"     # pinned to tag-a
ID_B="$(fid 21)"     # pinned to tag-b
ID_P="$(fid 22)"     # pinned to primary
NEW_PID=4242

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

# scenario <lsappinfo info form>: three profiles on their pinned accounts,
# tag-a running as PID 502, setfront verifies, an open would start PID
# $NEW_PID, and lsappinfo info prints the given form.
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
  AS_FAKE_LSAPPINFO_INFO_FORMAT="$1"
  export AS_FAKE_OPEN_SPAWNS_PID AS_FAKE_FRONT_AFTER_SETFRONT AS_FAKE_LSAPPINFO_INFO_FORMAT
}

# The script without its last line (the call to main), for drivers that
# source it and call its functions directly. Prints the copy's path.
switcher_lib() {
  local lib="${AS_TEST_ROOT}/switcher-lib.sh" l prev="" first=1
  : > "$lib"
  while IFS= read -r l || [[ -n "$l" ]]; do
    if [[ $first -eq 0 ]]; then printf '%s\n' "$prev" >> "$lib"; fi
    prev="$l"
    first=0
  done < "$SWITCHER"
  [[ "$prev" == "main "* ]] || harness_error "the script's last line is not the call to main"
  printf '%s' "$lib"
}

# run_driver <driver file>: sources the script copy in /bin/bash under its
# own set -euo pipefail, with the case's environment, and runs the driver.
run_driver() {
  local lib
  lib="$(switcher_lib)"
  (
    cd "$AS_TEST_ROOT" || exit 2
    _child_env
    exec /bin/bash "$1" "$lib"
  ) > "${AS_TEST_ROOT}/.run-out" 2> "${AS_TEST_ROOT}/.run-err" < /dev/null
  rc=$?
  _read_run "${AS_TEST_ROOT}/.run-out" "${AS_TEST_ROOT}/.run-err"
}

# front_driver: with $NEW_PID in front, prints the raw info output for the
# front application, then what front_pid reads from it.
front_driver() {
  AS_FAKE_FRONT_PID="$NEW_PID"
  export AS_FAKE_FRONT_PID
  local driver="${AS_TEST_ROOT}/driver.sh"
  /bin/cat > "$driver" <<'DRIVER'
. "$1" || exit 70
printf 'raw|%s\n' "$("$AS_BIN_LSAPPINFO" info -only pid "$("$AS_BIN_LSAPPINFO" front | "$AS_BIN_SED" 's/:$//')")"
printf 'front_pid|%s\n' "$(front_pid)"
DRIVER
  run_driver "$driver"
}

last_line() {
  local l last=""
  while IFS= read -r l; do last="$l"; done <<< "$1"
  printf '%s' "$last"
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

# ---- front_pid ------------------------------------------------------------------

case_front_pid_reduced() {
  scenario reduced
  front_driver
  assert_rc 0 &&
    assert_contains "$out" "    pid = ${NEW_PID} !cgsConnection" &&
    assert_not_contains "$out" '"pid"=' &&
    assert_eq "$(last_line "$out")" "front_pid|${NEW_PID}" "what front_pid read"
  result "#57: front_pid reads the PID from the reduced block (\"pid = <n>\" partway along a line, NULL fields)" $?
}

case_front_pid_quoted() {
  # Control: the form front_pid was written against still reads.
  scenario quoted
  front_driver
  assert_rc 0 &&
    assert_contains "$out" "raw|\"pid\"=${NEW_PID}"$'\n' &&
    assert_eq "$(last_line "$out")" "front_pid|${NEW_PID}" "what front_pid read"
  result "#57 control: front_pid still reads \"pid\"=<n>" $?
}

case_front_pid_reduced_no_pid() {
  # Control: the reduced block without its pid line holds other fields but
  # no PID, so front_pid must print nothing rather than pick up a number.
  scenario reduced-nopid
  front_driver
  assert_rc 0 &&
    assert_contains "$out" "bundleID=[ NULL ]" &&
    assert_not_contains "$out" "pid = " &&
    assert_eq "$(last_line "$out")" "front_pid|" "what front_pid read"
  result "#57 control: the reduced block with no pid line -> front_pid prints nothing" $?
}

# ---- bring_to_front, launch ------------------------------------------------------

case_bring_to_front_reduced() {
  # bring_to_front is shared by launch, swap and signin.
  scenario reduced
  local driver="${AS_TEST_ROOT}/driver.sh"
  /bin/cat > "$driver" <<'DRIVER'
. "$1" || exit 70
printf 'rung|%s\n' "$(bring_to_front 4242)"
DRIVER
  run_driver "$driver"
  assert_rc 0 &&
    assert_eq "$out" "rung|setfront" "the rung bring_to_front named" &&
    assert_eq "$(rungs_tried)" "setfront:${NEW_PID}" "rungs tried" &&
    assert_never_called osascript
  result "#57: with the reduced form, bring_to_front verifies after setfront and tries no further rung" $?
}

case_launch_running_reduced() {
  # The #54 path: tag-a is running, so launch uses PID 502 and opens nothing.
  scenario reduced
  run_switcher launch tag-a
  assert_rc 0 &&
    assert_never_called open &&
    assert_eq "$out" "tag=tag-a pid=502 front=yes account=\"Alpha\" status=match" "stdout (the closing line only)" &&
    assert_contains "$err" "PID 502 is in front (setfront)." &&
    assert_not_contains "$err" "could not be brought to the front" &&
    assert_never_called osascript
  result "#57: launch on a running tag with the reduced form -> front=yes after setfront" $?
}

case_launch_new_reduced() {
  scenario reduced
  run_switcher launch tag-b
  assert_rc 0 &&
    assert_eq "$(count_lines "$(calls_of open)")" "1" "open calls" &&
    assert_eq "$out" "tag=tag-b pid=${NEW_PID} front=yes account=\"Beta\" status=match" "stdout (the closing line only)" &&
    assert_contains "$err" "PID ${NEW_PID} is in front (setfront)." &&
    assert_never_called osascript
  result "#57: launch opening a new instance with the reduced form -> front=yes after setfront" $?
}

case_front_pid_reduced
case_front_pid_quoted
case_front_pid_reduced_no_pid
case_bring_to_front_reduced
case_launch_running_reduced
case_launch_new_reduced
finish
