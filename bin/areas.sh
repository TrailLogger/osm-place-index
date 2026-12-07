#!/usr/bin/env bash
#
# Resolves Geofabrik's download index into the list of areas to process.
#
# The index is the authoritative list of what Geofabrik publishes. Each entry carries an
# id, a parent, and the URL of its .osm.pbf. Taking the LEAVES of that tree gives a cover
# of the planet at the finest granularity offered, which is sub-country wherever a country
# has sub-regions: Bavaria rather than Germany, California rather than the United States.
#
# Leaves rather than whole countries because the largest file then drops from several
# gigabytes to a few hundred megabytes, which fits a modest build machine, parallelizes,
# and makes a failure cheap to retry. The bytes downloaded in total are about the same.
#
# Four leaves are cross-border composites that duplicate country extracts and are skipped.
# Downloading them would waste bandwidth rather than corrupt anything, since the build
# deduplicates on the OSM id regardless, which it must do for the ordinary overlap between
# neighboring extracts.
#
# Output is one line per area: <id><TAB><pbf url>
#
# Usage:
#   ./areas.sh [-r ROOTS] [-i INDEX_URL]
#
#   -r ROOTS   comma-separated areas to restrict to, at any level: "europe",
#              "europe,russia", "germany", or "bayern". An area is included when it or
#              any of its parents is named. Default is everything, meaning the planet.
#   -i URL     override the index URL
#
set -euo pipefail

INDEX_URL="https://download.geofabrik.de/index-v1-nogeom.json"
ROOTS=""
# Composites that overlap the country extracts they are made of.
SKIP="alps dach britain-and-ireland great-britain"

while getopts ":r:i:h" opt; do
  case "$opt" in
    r) ROOTS="$OPTARG" ;;
    i) INDEX_URL="$OPTARG" ;;
    h) sed -n '2,25p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option -$OPTARG (try -h)" >&2; exit 2 ;;
  esac
done

for tool in curl jq; do
  command -v "$tool" >/dev/null || { echo "missing $tool" >&2; exit 1; }
done

curl -fsSL -A 'osm-place-index/1.0' --retry 5 --retry-delay 5 --retry-connrefused --retry-all-errors --connect-timeout 20 "$INDEX_URL" |
jq -r --arg roots "$ROOTS" --arg skip "$SKIP" '
  [.features[].properties] as $all
  # An id with no children is a leaf, and a leaf is what gets downloaded.
  | ($all | map(.parent) | unique) as $parents
  | ($skip | split(" ")) as $skip
  # null rather than an empty list when no roots are given: `empty` would make the whole
  # expression produce nothing at all.
  | (if ($roots | length) > 0 then ($roots | split(",")) else null end) as $roots
  # Walk each area up through its parents, so -r can name any level: a continent, a
  # country, or one sub-region.
  | ($all | map({key: .id, value: .parent}) | from_entries) as $up
  | def chain($id): [$id] + (if $up[$id] == null then [] else chain($up[$id]) end);
    $all
    | map(select((.id | IN($parents[])) | not))
    | map(select(.id | IN($skip[]) | not))
    | if $roots then map(select(chain(.id) | any(IN($roots[])))) else . end
    | .[] | "\(.id)\t\(.urls.pbf)"
'
