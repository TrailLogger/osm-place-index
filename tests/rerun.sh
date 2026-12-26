#!/usr/bin/env bash
#
# Tests bin/rerun.sh against a stand-in for gh, so no real run is touched.
#
# Each case lists the states gh reports, one per query, the last one repeating. An empty
# line is a query that fails.
#
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

mkdir "$WORK/bin"
cat > "$WORK/bin/gh" <<'GH'
#!/usr/bin/env bash
if [ "$2" = rerun ]; then echo "$*" >> "$CASE/reruns"; exit 0; fi
n=$(( $(cat "$CASE/n") + 1 )); echo "$n" > "$CASE/n"
total=$(wc -l < "$CASE/states"); [ "$n" -le "$total" ] || n=$total
line="$(sed -n "${n}p" "$CASE/states")"
[ -n "$line" ] || { echo "HTTP 502" >&2; exit 1; }
echo "$line"
GH
chmod +x "$WORK/bin/gh"

FAILED=0
# check NAME EXPECTED_EXIT EXPECTED_RERUNS STATE...
check() {
  local name="$1" want="$2" reruns="$3" got=0 count
  shift 3
  export CASE="$WORK/$name"
  mkdir "$CASE"; printf '%s\n' "$@" > "$CASE/states"; echo 0 > "$CASE/n"; : > "$CASE/reruns"
  PATH="$WORK/bin:$PATH" ./bin/rerun.sh -n 3 -w 0 -p 0 42 > "$CASE/out" 2>&1 || got=$?
  count=$(grep -c '^run rerun 42 --failed$' "$CASE/reruns" || true)
  if [ "$got" = "$want" ] && [ "$count" = "$reruns" ]; then echo "ok   $name"
  else echo "FAIL $name: exit $got (want $want), reruns $count (want $reruns)"; cat "$CASE/out"; FAILED=1; fi
}

F1="1 completed failure" F2="2 completed failure" F3="3 completed failure" F4="4 completed failure"
check already-succeeded 0 0 "1 completed success"
check first-rerun       0 1 "$F1" "$F1" "2 in_progress " "2 completed success"
check stale-state       0 1 "$F1" "$F1" "$F1" "2 queued " "2 completed success"
check second-rerun      0 2 "$F1" "$F1" "$F2" "$F2" "3 completed success"
check gives-up          1 3 "$F1" "$F1" "$F2" "$F2" "$F3" "$F3" "$F4"
check canceled          1 1 "$F1" "$F1" "2 completed cancelled"
check manual-rerun      0 0 "$F1" "2 in_progress " "2 completed success"
check query-fails       0 1 "$F1" "$F1" "" "2 completed success"
exit "$FAILED"
