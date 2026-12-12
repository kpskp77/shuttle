#!/usr/bin/env bash
# Expected-death check for shuttle's fatal path (detail::check_self_blocked → weave::fatal →
# SystemC SC_REPORT_FATAL + abort / SVDPI $fatal).
#
# Usage:
#   tests/expect_fatal.sh [--cwd <dir>] [--expect <text>]... <command...>
#
# The command must die with the diagnosis headline "weave: fatal:" on its output and must never
# reach the pass marker. This is the inverse of the normal judgement, so it can only be used with a
# payload whose body deliberately ends the run (tests/shuttle_tests_fatal.cpp): a diagnosis that is
# caught somewhere, downgraded into an ordinary failure or silently swallowed turns this script into
# a failure — which is exactly the regression it encodes.
#
# Each --expect <text> adds a fixed-string match the output must also satisfy, for the payload's own
# wording, so the report path cannot pass on the generic headline alone.
#
# --cwd <dir> runs the command from that directory. The kernel's core_pattern may be the relative
# "core", in which case the SIGABRT of the SystemC path dumps into the command's working directory:
# pointing it at a directory under build/ keeps the dump out of the source tree while leaving it
# available for a debugger.
#
# Note: the log is captured and replayed rather than streamed, so the checks work on both the
# SystemC binary's stdout/stderr and a simulator log.
set -uo pipefail

marker=${SHUTTLE_PASS_MARKER:-SHUTTLE TESTS PASSED}
expects=()
cwd=""
while [[ $# -gt 0 ]]; do
  case "$1" in
  --cwd)
    if [[ $# -lt 2 ]]; then
      echo "[expect-fatal] --cwd needs a directory argument" >&2
      exit 2
    fi
    cwd=$2
    shift 2
    ;;
  --expect)
    if [[ $# -lt 2 ]]; then
      echo "[expect-fatal] --expect needs a text argument" >&2
      exit 2
    fi
    expects+=("$2")
    shift 2
    ;;
  --)
    shift
    break
    ;;
  -*)
    echo "[expect-fatal] unknown option: $1" >&2
    exit 2
    ;;
  *)
    break
    ;;
  esac
done

if [[ $# -eq 0 ]]; then
  echo "[expect-fatal] usage: expect_fatal.sh [--cwd <dir>] [--expect <text>]... <command...>" >&2
  exit 2
fi
if [[ -n $cwd && ! -d $cwd ]]; then
  echo "[expect-fatal] --cwd is not a directory: $cwd" >&2
  exit 2
fi

log=$(mktemp)
trap 'rm -f -- "$log"' EXIT

# The command's own stderr goes to the log (inner redirect wins); the group's stderr is discarded on
# purpose — a run that dies of SIGABRT (the SystemC path) makes bash print an "Aborted (core dumped)"
# job notice of its own, which is noise next to the diagnosis we are about to print.
if [[ -n $cwd ]]; then
  # The command is usually a path relative to the caller's directory (xmake hands over a path
  # relative to the project root), which no longer resolves after the cd: make it absolute first.
  cmd=("$@")
  if [[ ${cmd[0]} == */* && ${cmd[0]} != /* ]]; then
    cmd[0]="$(cd -- "$(dirname -- "${cmd[0]}")" && pwd)/$(basename -- "${cmd[0]}")"
  fi
  { (cd -- "$cwd" && exec "${cmd[@]}") >"$log" 2>&1; } 2>/dev/null
else
  { "$@" >"$log" 2>&1; } 2>/dev/null
fi
status=$?
cat "$log"
if grep -qF "$marker" "$log"; then
  echo "[expect-fatal] FAIL: the run reached the pass marker instead of dying" >&2
  exit 1
fi
if ! grep -q "weave: fatal:" "$log"; then
  echo "[expect-fatal] FAIL: no 'weave: fatal:' headline in the output" >&2
  exit 1
fi
for want in ${expects[@]+"${expects[@]}"}; do
  if ! grep -qF -- "$want" "$log"; then
    echo "[expect-fatal] FAIL: the output lacks the expected text: $want" >&2
    exit 1
  fi
done
if [[ $status -eq 0 ]]; then
  echo "[expect-fatal] FAIL: the run exited 0 (the fatal path must not return)" >&2
  exit 1
fi

echo "[expect-fatal] ok: the run terminated on the fatal path (exit $status)"
