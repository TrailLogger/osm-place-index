#!/usr/bin/env bash
#
# Reruns the failed jobs of a GitHub Actions run until it succeeds or a limit is reached.
#
# Geofabrik sometimes refuses every connection from a particular runner, and curl's own
# retries cannot help there, since they come from the same machine. Rerunning the job
# gets a new one. Jobs that succeeded are not repeated, so neither are their downloads.
#
# One process sees the whole sequence through, waiting between attempts, so that nothing
# depends on GitHub sending another event when a rerun fails.
#
# Usage:
#   ./rerun.sh [-n RERUNS] [-w SECONDS] [-p SECONDS] <run-id>
#
#   -n RERUNS   how many reruns to try (default: 3)
#   -w SECONDS  wait before the first rerun, doubled before each later one (default: 600)
#   -p SECONDS  how often to check on a rerun in progress (default: 60)
#
# Needs GH_TOKEN with actions: write, and GH_REPO when run outside a checkout. Exits with
# an error if the run still fails after the last rerun.
#
set -euo pipefail

RERUNS=3
WAIT=600
POLL=60

while getopts ":n:w:p:h" opt; do
  case "$opt" in
    n) RERUNS="$OPTARG" ;;
    w) WAIT="$OPTARG" ;;
    p) POLL="$OPTARG" ;;
    h) sed -n '2,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option -$OPTARG (try -h)" >&2; exit 2 ;;
  esac
done
shift $((OPTIND - 1))
[ $# -eq 1 ] || { echo "usage: rerun.sh [options] <run-id>" >&2; exit 2; }
RUN="$1"

command -v gh >/dev/null || { echo "missing gh" >&2; exit 1; }

# Prints "<attempt> <status> <conclusion>". A failed query prints nothing and is asked
# again on the next poll, since one bad response should not abandon the build.
state() {
  gh run view "$RUN" --json attempt,status,conclusion \
    -q '"\(.attempt) \(.status) \(.conclusion)"' || true
}

# Waits until attempt $1 or a later one has completed, and leaves the result in ATTEMPT
# and CONCLUSION. Comparing the attempt matters: just after a rerun is requested, the run
# can still be reported as completed, with the previous attempt's conclusion.
wait_for() {
  local status
  while :; do
    ATTEMPT="" status="" CONCLUSION=""
    read -r ATTEMPT status CONCLUSION <<< "$(state)" || true
    if [ "${ATTEMPT:-0}" -ge "$1" ] && [ "$status" = completed ]; then return; fi
    sleep "$POLL"
  done
}

wait_for 1
for ((i = 1; i <= RERUNS; i++)); do
  [ "$CONCLUSION" = failure ] || break
  echo "attempt $ATTEMPT failed; rerun $i of $RERUNS in ${WAIT}s"
  sleep "$WAIT"
  WAIT=$((WAIT * 2))
  # Someone may have rerun it by hand during the wait, in which case that attempt is the
  # one to follow.
  SEEN="$ATTEMPT"
  NOW="$(state)"
  if [ "${NOW%% *}" = "$SEEN" ]; then
    gh run rerun "$RUN" --failed
  fi
  wait_for $((SEEN + 1))
done

echo "attempt $ATTEMPT: $CONCLUSION"
[ "$CONCLUSION" = success ]
