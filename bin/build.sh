#!/usr/bin/env bash
#
# The whole build on one machine: resolve the areas, extract each, tile the lot.
#
# Fine for a country or a continent. A planet build is better run as the parallel
# workflow in .github/workflows/build.yml, which is the same three scripts spread over
# many machines.
#
# Usage:
#   ./build.sh [-r ROOTS] [-j JOBS] [-o OUTDIR] [-t TYPES] [-d DEGREES] [-v VERSION] [-n]
#
#   -r ROOTS   subtree roots, e.g. "europe"; default is the whole planet
#   -j JOBS    areas to extract at once (default: 3). Geofabrik is volunteer-funded;
#              there is no reason to point a wide pipe at it
#   -o OUTDIR  where the tiles and manifest go (default: work/tiles)
#   -t TYPES   comma-separated place=* values
#   -l LANGS   localized names to keep: a comma-separated list of language codes, or
#              `all`. Off by default; see extract.sh for what it costs.
#   -d DEG     tile size in degrees (default: 5)
#   -v VERSION version string for the manifest (default: today, UTC)
#   -n         drop osm_type and osm_id from the tiles
#
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

ROOTS=""; JOBS=3; OUTDIR="work/tiles"; TYPES="town,village,city,suburb,hamlet,locality"
DEG=5; VERSION="$(date -u +%Y-%m-%d)"; NO_OSM=""; LANGS=""

while getopts ":r:j:o:t:l:d:v:nh" opt; do
  case "$opt" in
    r) ROOTS="$OPTARG" ;; j) JOBS="$OPTARG" ;; o) OUTDIR="$OPTARG" ;;
    t) TYPES="$OPTARG" ;; l) LANGS="$OPTARG" ;; d) DEG="$OPTARG" ;;
    v) VERSION="$OPTARG" ;; n) NO_OSM="-n" ;;
    h) sed -n '2,21p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option -$OPTARG (try -h)" >&2; exit 2 ;;
  esac
done

TSVDIR="work/tsv"
mkdir -p "$TSVDIR"

if [ -n "$ROOTS" ]; then "$HERE/areas.sh" -r "$ROOTS" > work/areas.tsv
else "$HERE/areas.sh" > work/areas.tsv; fi
echo "[build] $(wc -l < work/areas.tsv | tr -d ' ') areas" >&2

# xargs rather than a loop: the areas are independent, and the only reason not to run all
# of them at once is politeness to the server.
LANG_OPT=""; [ -n "$LANGS" ] && LANG_OPT="-l $LANGS"
# shellcheck disable=SC2086
xargs -P "$JOBS" -L 1 "$HERE/extract.sh" -t "$TYPES" $LANG_OPT -o "$TSVDIR" < work/areas.tsv

"$HERE/tile.sh" -i "$TSVDIR" -o "$OUTDIR" -d "$DEG" -t "$TYPES" -v "$VERSION" \
  -r "${ROOTS:-planet}" $LANG_OPT $NO_OSM
