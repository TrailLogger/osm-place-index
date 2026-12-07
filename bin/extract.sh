#!/usr/bin/env bash
#
# Reduces one .osm.pbf to a TSV of named places.
#
# Three existing tools in a line:
#
#   osmium tags-filter   keep objects carrying one of the wanted place=* values, plus the
#                        nodes that matching ways and relations reference
#   osmconvert           --all-to-nodes, which replaces each way and relation with a node
#                        at its geographic center, so nothing downstream handles polygons.
#                        A way's id comes back offset by 10^15 and a relation's by 2*10^15,
#                        which is how the original type is recovered.
#   cut                  nothing else: filtering by name and deduplicating are the
#                        database's job, once, across every area
#
# Columns, tab separated, no header: id, lat, lon, place, name. The id still carries
# osmconvert's offsets at this stage.
#
# Usage:
#   ./extract.sh [-t TYPES] [-o OUTDIR] [-k] <area-id> <pbf-url-or-path>
#
#   -t TYPES   comma-separated place=* values to keep
#   -o OUTDIR  where the TSV goes (default: ./work/tsv)
#   -k         keep the downloaded .osm.pbf instead of deleting it
#
set -euo pipefail

TYPES="town,village,city,suburb,hamlet,locality"
OUTDIR="work/tsv"
KEEP=0

while getopts ":t:o:kh" opt; do
  case "$opt" in
    t) TYPES="$OPTARG" ;;
    o) OUTDIR="$OPTARG" ;;
    k) KEEP=1 ;;
    h) sed -n '2,24p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option -$OPTARG (try -h)" >&2; exit 2 ;;
  esac
done
shift $((OPTIND - 1))
[ $# -eq 2 ] || { echo "usage: extract.sh [options] <area-id> <pbf-url-or-path>" >&2; exit 2; }

AREA="$1"
SOURCE="$2"
# An area id can contain a slash (us/california), which must not become a directory here.
SAFE="${AREA//\//_}"

for tool in osmium osmconvert; do
  command -v "$tool" >/dev/null || { echo "missing $tool" >&2; exit 1; }
done

mkdir -p "$OUTDIR"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

T0=$(date +%s)
say() { printf '[%s] +%ss %s\n' "$AREA" "$(( $(date +%s) - T0 ))" "$*" >&2; }

if [ -f "$SOURCE" ]; then
  PBF="$SOURCE"
else
  PBF="$WORK/$SAFE.osm.pbf"
  say "downloading"
  curl -fsSL -A 'osm-place-index/1.0' -o "$PBF" "$SOURCE"
fi
say "downloaded $(du -h "$PBF" | cut -f1)"

osmium tags-filter --overwrite -o "$WORK/places.pbf" "$PBF" "nwr/place=$TYPES"
[ "$KEEP" = 1 ] || [ "$PBF" = "$SOURCE" ] || rm -f "$PBF"
say "filtered"

osmconvert "$WORK/places.pbf" \
  --all-to-nodes \
  --csv="@id @lat @lon place name" \
  --csv-separator=$'\t' \
  -o="$OUTDIR/$SAFE.tsv"

say "wrote $OUTDIR/$SAFE.tsv ($(wc -l < "$OUTDIR/$SAFE.tsv" | tr -d ' ') rows)"
