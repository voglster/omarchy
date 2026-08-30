#!/bin/bash

set -euo pipefail

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

config="$HOME/.config/omarchy/shell.json"
backup="$ARTIFACTS/shell.json.orig"

[[ -f $config ]] || fail "shell.json exists to configure idle timings"
cp "$config" "$backup"

restore_config() {
  cp "$backup" "$config"
  omarchy-shell -q shell reloadConfig >/dev/null 2>&1 || true
  hyprctl dispatch closewindow "class:^(org\.omarchy\.screensaver)$" >/dev/null 2>&1 || true
}
trap restore_config EXIT

set_idle() {
  local screensaver="$1" lock="$2" blank="${3-null}"

  jq --argjson screensaver "$screensaver" --argjson lock "$lock" --argjson blank "$blank" \
    '.idle = {screensaver: $screensaver, lock: $lock, blank: $blank}' "$backup" >"$config.tmp"
  mv "$config.tmp" "$config"
  omarchy-shell shell reloadConfig >/dev/null
}

idle_status() {
  omarchy-shell idle status
}

idle_field() {
  idle_status | jq -r "$1"
}

idle_field_is() {
  [[ $(idle_field "$1") == "$2" ]]
}

# The three spellings of "off" that used to parse as 0 -- which meant "fire the
# moment the session goes idle", the most hostile reading of the user's intent.
for spelling in false null '"off"'; do
  set_idle 150 "$spelling"

  wait_until "a lock disabled with $spelling is reported as unconfigured" 15 idle_field_is '.lockConfigured' false
  [[ $(idle_field '.lock') == "-1" ]] ||
    fail "a lock disabled with $spelling reports the disabled sentinel" "$(idle_status)"
  pass "a lock disabled with $spelling reports the disabled sentinel"

  # A disabled lock must not take the screensaver down with it.
  idle_field_is '.screensaverConfigured' true ||
    fail "a lock disabled with $spelling leaves the screensaver configured" "$(idle_status)"
  pass "a lock disabled with $spelling leaves the screensaver configured"
done

# Timings are clamped to the signed 32-bit millisecond ceiling of the Timer
# behind them; past it the interval wraps and fires immediately.
set_idle 150 999999999
wait_until "an oversized lock clamps to the timer ceiling" 15 idle_field_is '.lock' 2147483

# An omitted timing still falls back to its default rather than disabling --
# except blanking, which is opt-in because locking already blanks on its own.
jq 'del(.idle)' "$backup" >"$config.tmp" && mv "$config.tmp" "$config"
omarchy-shell shell reloadConfig >/dev/null
wait_until "an omitted lock keeps the default timing" 15 idle_field_is '.lock' 300
idle_field_is '.lockConfigured' true || fail "an omitted lock stays configured" "$(idle_status)"
pass "an omitted lock stays configured"

idle_field_is '.blankConfigured' false || fail "an omitted blank stays disabled" "$(idle_status)"
[[ $(idle_field '.blank') == "-1" ]] || fail "an omitted blank reports the disabled sentinel" "$(idle_status)"
pass "an omitted blank stays disabled"

# The state this PR exists for: a desktop that never locks still has a way to
# power its monitors down. Blanking must be the timing the monitor arms at when
# it is the earliest enabled one.
set_idle 150 false 60
wait_until "an enabled blank is reported as configured" 15 idle_field_is '.blankConfigured' true
[[ $(idle_field '.blank') == "60" ]] || fail "an enabled blank keeps its timing" "$(idle_status)"
[[ $(idle_field '.blankDelay') == "0" ]] ||
  fail "the earliest timing arms the idle monitor and blanks with no extra delay" "$(idle_status)"
[[ $(idle_field '.screensaverDelay') == "90" ]] ||
  fail "a later screensaver keeps its offset from the blank timing" "$(idle_status)"
pass "blanking works with the lock disabled"

# Blanking is disablable in every spelling the other timings accept.
for spelling in false null '"off"'; do
  set_idle 150 300 "$spelling"
  wait_until "a blank disabled with $spelling is reported as unconfigured" 15 idle_field_is '.blankConfigured' false
done

# An oversized blank clamps like the rest.
set_idle 150 300 999999999
wait_until "an oversized blank clamps to the timer ceiling" 15 idle_field_is '.blank' 2147483

# Everything below needs the compositor to actually report idle. Some
# environments (headless VMs among them) never do, and a timing assertion there
# would fail for reasons that have nothing to do with the timings.
set_idle 2 false

session_goes_idle() {
  local deadline=$((SECONDS + 45))

  while ((SECONDS < deadline)); do
    [[ $(idle_field '.idle') == "true" ]] && return 0
    sleep 2
  done

  return 1
}

if ! session_goes_idle; then
  pass "session never reports idle here; skipping idle-cycle assertions"
  exit 0
fi

# The regression itself: with the lock disabled, going idle must start the
# screensaver and leave the session unlocked.
wait_until "the screensaver still launches with the lock disabled" 60 \
  window_present 'org\.omarchy\.screensaver'
screenshot "success-screensaver-with-lock-disabled"

[[ $(idle_field '.timers.lock') == "false" ]] ||
  fail "a disabled lock never arms its timer" "$(idle_status)"
pass "a disabled lock never arms its timer"

lock_deadline=$((SECONDS + 30))
while ((SECONDS < lock_deadline)); do
  [[ $(omarchy-shell lock isLocked) == "false" ]] ||
    fail "a disabled lock never locks the session" "$(idle_status)"
  sleep 2
done
pass "a disabled lock never locks the session"

hyprctl dispatch closewindow "class:^(org\.omarchy\.screensaver)$" >/dev/null
wait_until "dismissing the screensaver ends the idle cycle" 30 idle_field_is '.inIdleCycle' false

# A configured lock must still be scheduled, at its own offset from the
# screensaver. Asserted on the armed timer rather than by letting it fire, so
# the suite does not strand later tests behind a lock screen.
set_idle 2 20

wait_until "a configured lock arms its timer once idle" 60 idle_field_is '.timers.lock' true
[[ $(idle_field '.lockDelay') == "18" ]] ||
  fail "a configured lock keeps its offset from the screensaver" "$(idle_status)"
pass "a configured lock keeps its offset from the screensaver"

hyprctl dispatch closewindow "class:^(org\.omarchy\.screensaver)$" >/dev/null
wait_until "the pending lock is cancelled with the screensaver" 30 idle_field_is '.timers.lock' false

# Blanking with the lock disabled: the blank timer must arm and fire on its own,
# with nothing locking. Asserted on the reported blank state rather than by
# reading the panel back, since a blanked display cannot be screenshotted.
set_idle 2 false 12

wait_until "a configured blank arms its timer once idle" 60 idle_field_is '.timers.blank' true
[[ $(idle_field '.blankDelay') == "10" ]] ||
  fail "a configured blank keeps its offset from the screensaver" "$(idle_status)"
pass "a configured blank keeps its offset from the screensaver"

wait_until "the blank fires with the lock disabled" 45 idle_field_is '.blanked' true
[[ $(omarchy-shell lock isLocked) == "false" ]] ||
  fail "blanking on idle never locks the session" "$(idle_status)"
pass "blanking on idle never locks the session"

# Ending the cycle restores the displays -- omarchy-system-wake is the only
# path back, so a cancel that skipped it would strand the user in the dark.
hyprctl dispatch closewindow "class:^(org\.omarchy\.screensaver)$" >/dev/null
wait_until "dismissing the screensaver unblanks the displays" 30 idle_field_is '.blanked' false
wait_until "dismissing the screensaver ends the blank cycle" 30 idle_field_is '.timers.blank' false

screenshot "success-idle-timings-disabled"
