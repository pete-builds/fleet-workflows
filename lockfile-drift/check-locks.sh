#!/usr/bin/env bash
# Detect drift in every uv lockfile: recompile each from the command recorded in its own
# header and diff against what is committed, comments stripped.
#
# FULL RECOMPILE, NOT PIN CONSISTENCY. A check that only verifies the `==` pins in
# requirements.in appear in the lock lets TRANSITIVE dependencies drift arbitrarily far
# while staying green. Measured on this fleet's first recompile run, pin-consistency repos
# had drifted 1 to 35 packages; full-recompile repos, 0 to 2. Only a fresh resolution
# compared against the committed lock bounds the whole tree.
#
# WHY IT COMPILES TO A TEMP PATH
#   `uv pip compile -o <existing lock>` reads that lock as PREFERENCES and keeps old pins,
#   so compiling onto the lock would pass while checking nothing. Same rule as the
#   recompile loop; the two MUST share this shape or they disagree about what "current"
#   means.
#
# WHY THE COMMAND IS READ OUT OF THE LOCK
#   The fleet does not share one compile command (--universal and --python-platform linux
#   are both live, and one repo compiles from pyproject.toml). The header uv writes is the
#   authoritative per-repo answer. A lock with no header is SKIPPED AND NAMED, never
#   guessed at: a guessed command produces a diff against the wrong resolution, which
#   fails healthy repos.
#
# Exit: 0 all locks current, 1 drift found, 2 no verdict (a compile failed, a header had
# no -o target, an output came back empty, or no lock was checked at all). Never a silent
# pass: a drift check that checks nothing is indistinguishable from a passing one. The two
# failures differ so a control can require DRIFT, not just any failure: before 2026-12-08
# both were exit 1, and the smoke control's "must fail" step passed on a broken install.

set -Eeuo pipefail
# Any failure nobody handled is "no verdict", never drift: exit 1 is reserved for the one
# explicit drift branch below. -E carries the trap into functions and subshells.
trap 'echo "error: unexpected failure (exit $?) at line $LINENO; no verdict" >&2; exit 2' ERR
# Catch-all for what ERR cannot see (a `set -u` abort is fatal, not an ERR): exit 1 is
# kept only when the drift branch set DRIFT_FOUND; any other exit 1 becomes 2.
# It also removes the current lock's temp directory on every exit path.
DRIFT_FOUND=""
work=""
trap 'rc=$?; [ -n "$work" ] && rm -rf "$work"; if [ "$rc" -eq 1 ] && [ -z "$DRIFT_FOUND" ]; then echo "error: exit 1 without a drift verdict; reporting no verdict" >&2; exit 2; fi; exit "$rc"' EXIT

# strip_comments SRC DST: grep exit 1 (no non-comment lines) is a valid empty result,
# above 1 is a read error. Separate arguments, so no path needs a delimiter.
strip_comments() {
  local grc=0
  grep -v '^#' "$1" > "$2" || grc=$?
  if [ "$grc" -gt 1 ]; then
    echo "error: could not read $1 (grep exit $grc)" >&2
    exit 2
  fi
}

drifted=""
skipped=""
checked=0

for lock in $(git ls-files '*.lock' | sort); do
  cmd="$(sed -n 's/^#[[:space:]]*\(uv pip compile .*\)$/\1/p' "$lock" | head -1)"
  if [ -z "$cmd" ]; then
    skipped="$skipped $lock"
    continue
  fi

  # A private directory per lock: the compile target must not exist yet (uv reads an
  # existing -o file as preferences), and the comparison files must not be openable by
  # anyone else on a shared runner.
  if ! work="$(mktemp -d)"; then
    echo "error: could not create a temp directory for $lock" >&2
    exit 2
  fi
  fresh="$work/fresh.lock"
  regen="$(printf '%s' "$cmd" | sed -E "s#-o[[:space:]]+[^[:space:]]+#-o $fresh#")"
  if [ "$regen" = "$cmd" ]; then
    echo "error: could not find the -o target in: $cmd" >&2
    exit 2
  fi

  # In a subshell: an expansion error in the header (an unset variable under set -u) is
  # fatal to the shell that hits it, so it must not be this one.
  if ! ( eval "$regen --quiet" ); then
    echo "error: the compile failed for $lock: $regen" >&2
    exit 2
  fi
  # An empty or missing output must never be compared against: the diff below would
  # "pass" while comparing nothing.
  if ! test -s "$fresh"; then
    echo "error: the compile for $lock produced no output" >&2
    exit 2
  fi
  checked=$((checked + 1))

  # Strip comments into files first, so each filter's own status is checked: a filter
  # that failed into an empty stream must not be diffed as if it were a lock.
  strip_comments "$lock" "$work/committed"
  strip_comments "$fresh" "$work/regen"
  # diff: 0 same, 1 different, anything else is trouble, not drift.
  rc=0
  diff -u "$work/committed" "$work/regen" || rc=$?
  rm -rf "$work"; work=""
  case "$rc" in
    0) ;;
    1) drifted="$drifted $lock" ;;
    *) echo "error: diff failed with exit $rc for $lock" >&2; exit 2 ;;
  esac
done

if [ -n "$skipped" ]; then
  echo "skipped (no uv header, cannot check):${skipped}"
fi

if [ "$checked" -eq 0 ]; then
  echo "::error::no uv lockfile was checked. If this repo has no uv locks, remove this" \
       "workflow; a drift check that checks nothing reads as coverage while providing none."
  exit 2
fi

if [ -n "$drifted" ]; then
  DRIFT_FOUND=1
  echo "::error::lockfile drift detected:${drifted}"
  echo "::error::Fix: dispatch the lockfile-recompile workflow (gh workflow run" \
       "lockfile-recompile.yml), which recompiles from each lock's own header and opens a PR."
  echo "::error::Or locally: rerun the header command with --upgrade added."
  echo "::error::If this appeared with no dependency change, compare uv versions between" \
       "this check and the recompile loop; they must be pinned to the same version."
  exit 1
fi

echo "all ${checked} lock(s) current"
