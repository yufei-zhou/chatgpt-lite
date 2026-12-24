#!/bin/bash
# Puts a built app in place of an installed copy:  Tools/install-app.sh <built .app> <folder to install into>
# Used by build.sh --install. The new copy is made and checked beside the installed one. Only then is the
# installed copy asked to quit and moved aside, and it is put back (and started again) if the new one can't take
# its place.
set -euo pipefail

SRC="${1:?usage: install-app.sh <built .app> <folder>}"
DIR="${2:?usage: install-app.sh <built .app> <folder>}"
[ -d "$SRC" ] || { echo "no app at $SRC" >&2; exit 1; }
NAME="$(basename "$SRC" .app)"
case "$NAME" in ""|/|.|..) echo "no app at $SRC" >&2; exit 1 ;; esac
mkdir -p "$DIR"
TARGET="$DIR/$NAME.app"

fail() { echo "$1" >&2; exit 1; }
# A build is signed with whatever identity this Mac has, so the check is of the signature as it is.
verify() { codesign --verify --strict "$1" 2>/dev/null; }

MSG_BUSY="another install into $DIR is still going; nothing was changed"
MSG_NO_WRITE="cannot write to $DIR"
MSG_BACK="not installed; the earlier copy is back in place"
MSG_KEPT="not installed; the earlier copy is at "
MSG_NO_QUIT="$NAME did not quit (it may be asking about something it could not save); nothing was changed"
MSG_NOT_ACCEPTED="not installed; the copy put in place did not pass its check"

# >>> shared with the other install script (install.sh and Tools/install-app.sh): this part is word for word the
# same in both, and InstallScriptTests compares them, so one set of rules decides what a run may touch and what
# comes back.
#
# A run works in a folder of its own beside the installed copy (the same disk, so the swap is two renames) and
# marks it: `owner` holds the run's process id and when that process started. Through that mark
#   - one run goes on at a time: a run that finds the folder of another still going stops, touching nothing;
#   - a run clears away only its own folder and the folders of runs that are over. A folder with the prefix but
#     without the mark is left as it is, except that a copy an earlier version of these scripts set aside in one
#     is still put back, and then only what those scripts put there is taken out.
# The copy a run set aside is the last thing to go: it is removed only once what stands in the app's place has
# passed its check, and until then it comes back whenever the installed copy is missing or can't be used.
PREFIX=".chatgpt-lite-update."
stage=""         # this run's folder
NEW=""           # the new copy, checked, waiting in it
fresh=""         # 1 once the swap begins with no copy installed
accepted=0       # 1 once the new copy has passed its check in place
was_running=0    # 1 once the installed copy has quit for this run

# When process $1 started; nothing if there is no such process. The same words for one process whatever the
# language and time zone of the Terminal that asks.
started() {
  local s IFS=$' \t\n'
  s=$(LC_ALL=C TZ=UTC ps -p "$1" -o lstart= 2>/dev/null) || s=""
  set -f; set -- $s; set +f
  echo "$*"
}

# What a folder with the prefix is: this run's ("mine"), another run's that is still going ("live"), a finished
# run's ("dead"), one that an earlier version of these scripts left with a copy set aside in it ("old"), or none
# of these ("other").
kind() {
  local pid="" at=""
  if [ "$1" = "$stage" ]; then echo mine; return; fi
  # These scripts make folders, never links to one.
  if [ -L "$1" ]; then echo other; return; fi
  if [ -f "$1/owner" ]; then { read -r pid && read -r at; } < "$1/owner" 2>/dev/null || true; fi
  if [[ "$pid" =~ ^[0-9]+$ ]] && [ -n "$at" ]; then
    if [ "$(started "$pid")" = "$at" ]; then echo live; else echo dead; fi
  elif [ -d "$1/previous.app" ]; then
    echo old
  else
    echo other
  fi
}

# Whether another run's folder is there: one to wait for, or one to put right.
leftovers() {
  local d k
  for d in "$DIR/$PREFIX"*; do
    if [ ! -d "$d" ]; then continue; fi
    k=$(kind "$d")
    if [ "$k" != mine ] && [ "$k" != other ]; then return 0; fi
  done
  return 1
}

# Makes this run's folder and marks it, then looks for other runs. Each run marks first and looks after, so of
# two that start together at least one sees the other.
claim() {
  local d me
  if [ -n "$stage" ]; then return 0; fi
  me=$(started $$)
  [ -n "$me" ] || fail "ps did not report this process, so other runs can't be told apart; nothing was changed."
  stage=$(mktemp -d "$DIR/$PREFIX"XXXXXX) || { stage=""; fail "$MSG_NO_WRITE"; }
  printf '%s\n%s\n' "$$" "$me" > "$stage/owner"
  for d in "$DIR/$PREFIX"*; do
    if [ -d "$d" ] && [ "$(kind "$d")" = live ]; then fail "$MSG_BUSY"; fi
  done
}

# Takes what a finished run left out of its folder, and the folder with it. Anything else that is in the folder
# stays, and so does the folder then. The copy set aside in it stays until the installed copy passes its check.
retire() {
  if [ -d "$1/previous.app" ] && ! verify "$TARGET"; then return 0; fi
  rm -rf "$1/previous.app" "$1/rejected.app" "$1/new" "$1/download.zip" "$1/ChatGPT-Lite.zip" "$1/$NAME.app" "$1/owner" 2>/dev/null || true
  rmdir "$1" 2>/dev/null || true
}

# Puts things right after runs that were cut off for good (the Mac lost power, the Terminal was killed), then
# clears away what they left. Only for a run that has its own folder, and so knows no other run is going.
settle() {
  local d k
  for d in "$DIR/$PREFIX"*; do
    if [ ! -d "$d" ]; then continue; fi
    k=$(kind "$d")
    if [ "$k" != dead ] && [ "$k" != old ]; then continue; fi
    if [ -d "$d/previous.app" ]; then
      if [ ! -e "$TARGET" ]; then
        # Cut off between the two renames of the swap: nothing is installed, and the copy set aside goes back.
        mv "$d/previous.app" "$TARGET" 2>/dev/null || true
      elif ! verify "$TARGET" && verify "$d/previous.app"; then
        # What stands in the app's place can't be used and the copy set aside can: they change places.
        rm -rf "$d/rejected.app" 2>/dev/null || true
        if mv "$TARGET" "$d/rejected.app" 2>/dev/null; then
          mv "$d/previous.app" "$TARGET" 2>/dev/null || mv "$d/rejected.app" "$TARGET" 2>/dev/null || true
        fi
      fi
    fi
    retire "$d"
  done
}

# Runs however the script ends. What it does is read from what is on the disk, not from how far the script
# thinks it got, so being stopped between any two steps leaves an installed copy in place.
cleanup() {
  local code=$?
  trap - EXIT
  if [ -n "$stage" ] && [ -d "$stage" ]; then
    if [ "$accepted" != 1 ]; then
      if [ -d "$stage/previous.app" ]; then
        # The installed copy was moved aside: whatever stands in its place is the new one, which was not accepted.
        if [ -e "$TARGET" ]; then mv "$TARGET" "$stage/rejected.app" 2>/dev/null || true; fi
        if [ ! -e "$TARGET" ] && mv "$stage/previous.app" "$TARGET" 2>/dev/null; then
          echo "$MSG_BACK" >&2
        else
          # It stays where it is, in this run's folder; the next run puts it back before anything else.
          echo "$MSG_KEPT$stage/previous.app" >&2
          stage=""
        fi
      elif [ "$fresh" = 1 ] && [ -n "$NEW" ] && [ ! -e "$NEW" ] && [ -e "$TARGET" ]; then
        # A first installation that did not pass its check in place is not left there.
        mv "$TARGET" "$stage/rejected.app" 2>/dev/null || true
      fi
      # A copy that quit for this run and is still the installed one is started again.
      if [ "$was_running" = 1 ] && [ -d "$TARGET" ] && [ "${NO_LAUNCH:-}" != 1 ]; then
        open "$TARGET" 2>/dev/null || true
      fi
    fi
    if [ -n "$stage" ]; then rm -rf "$stage"; fi
  fi
  exit "$code"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

running() { pgrep -f "^$TARGET/Contents/MacOS/" >/dev/null 2>&1; }

# Only the copy being replaced is asked to quit: by its process, so that another copy of the app open from
# somewhere else is not the one that hears it, and in the normal way, so that it saves the open chat and the
# draft first (it may ask about something it could not save). It is asked only now that the new copy is ready
# beside it. Nothing is forced: a copy that stays open stops the run.
quit_running() {
  local pid said
  if ! running; then return 0; fi
  was_running=1
  for pid in $(pgrep -f "^$TARGET/Contents/MacOS/" 2>/dev/null || true); do
    said=$(osascript -l JavaScript -e "Application($pid).quit()" 2>&1) || true
    # It answered that it stays open (it asked about something not saved and was told to stay): no use waiting.
    case "$said" in *"(-128)"*) was_running=0; fail "$MSG_NO_QUIT" ;; esac
  done
  for _ in $(seq 1 40); do
    if ! running; then return 0; fi
    sleep 0.25
  done
  was_running=0
  fail "$MSG_NO_QUIT"
}

# The swap. Until the new copy has passed its check where it now is, anything that stops this script (an error,
# Ctrl-C, the window closing) puts the earlier copy back.
swap() {
  if [ -e "$TARGET" ]; then
    mv "$TARGET" "$stage/previous.app"
  else
    fresh=1
  fi
  mv "$NEW" "$TARGET"
  verify "$TARGET" || fail "$MSG_NOT_ACCEPTED"
  accepted=1
  settle
  rm -rf "$stage"
  stage=""
}
# <<< shared

claim
settle

mkdir "$stage/new"
ditto "$SRC" "$stage/new/$NAME.app"
NEW="$stage/new/$NAME.app"
verify "$NEW" || fail "not installed; the built app does not pass its signature check"

quit_running
swap
echo "installed $TARGET"
