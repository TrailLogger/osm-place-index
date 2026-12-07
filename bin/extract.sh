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
# Columns, tab separated, no header: id, lat, lon, place, name, name_intl. The id still
# carries osmconvert's offsets at this stage, and name_intl is a JSON object of localized
# names, empty unless -l asked for them.
#
# Usage:
#   ./extract.sh [-t TYPES] [-l LANGS] [-o OUTDIR] [-k] <area-id> <pbf-url-or-path>
#
#   -t TYPES   comma-separated place=* values to keep
#   -l LANGS   localized names to keep, as a comma-separated list of language codes
#              (`hu,en,de`), or `all` for every name:xx the data carries. A value equal
#              to the plain name is dropped rather than stored twice. Off by default:
#              in one country's data, a list of five languages added 5% to the output
#              and `all` added 40%, most of it transliterations into languages no
#              consumer asked for.
#   -o OUTDIR  where the TSV goes (default: ./work/tsv)
#   -k         keep the downloaded .osm.pbf instead of deleting it
#
set -euo pipefail

TYPES="town,village,city,suburb,hamlet,locality"
LANGS=""
OUTDIR="work/tsv"
KEEP=0

while getopts ":t:l:o:kh" opt; do
  case "$opt" in
    t) TYPES="$OPTARG" ;;
    l) LANGS="$OPTARG" ;;
    o) OUTDIR="$OPTARG" ;;
    k) KEEP=1 ;;
    h) sed -n '2,32p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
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
  # Retries because the failure mode here is a refused connection rather than a missing
  # file: one download of several hundred gets dropped, and a chunk that fails takes the
  # tiling stage with it, since that stage waits on every chunk.
  curl -fsSL -A 'osm-place-index/1.0' \
    --retry 5 --retry-delay 5 --retry-connrefused --retry-all-errors --connect-timeout 20 \
    -o "$PBF" "$SOURCE"
fi
say "downloaded $(du -h "$PBF" | cut -f1)"

osmium tags-filter --overwrite -o "$WORK/places.pbf" "$PBF" "nwr/place=$TYPES"
[ "$KEEP" = 1 ] || [ "$PBF" = "$SOURCE" ] || rm -f "$PBF"
say "filtered"

if [ "$LANGS" = all ]; then
  # osmconvert's CSV mode needs its columns named, and a tag name cannot be globbed, so
  # every-language mode goes the long way: centers first, then a JSON export of what is
  # left. It is cheap because it runs on the filtered file, tens of thousands of objects
  # rather than the whole extract.
  command -v jq >/dev/null || { echo "missing jq (needed for -l all)" >&2; exit 1; }
  osmconvert "$WORK/places.pbf" --all-to-nodes -o="$WORK/centers.pbf"
  osmium export "$WORK/centers.pbf" -f geojsonseq --add-unique-id=type_id \
    -o "$WORK/centers.geojsonseq" --overwrite
  # A key is taken as a language only if it looks like one: name:zh-Hant yes,
  # name:etymology and name:left no.
  # Each record arrives prefixed with an ASCII record separator, which is what the "seq"
  # in geojsonseq means and which jq will not parse; dropping it leaves one object a line.
  tr -d '\036' < "$WORK/centers.geojsonseq" | jq -rj '
    .properties as $p
    # The id is a feature-level field rather than a property, and reads "n123" because
    # everything is a node by now; the letter goes, and the offsets that osmconvert put
    # inside the number are left to the tiler.
    | (.id | ltrimstr("n")) as $id
    | ($p.name // "") as $name
    | [ $p | to_entries[]
        | select(.key | startswith("name:"))
        | {key: .key[5:], value: .value}
        | select(.key | test("^[a-z]{2,3}(-[A-Za-z0-9]+)$|^[a-z]{2,3}$"))
        | select(.value != $name) ] as $intl
    | [ $id, (.geometry.coordinates[1] | tostring), (.geometry.coordinates[0] | tostring),
        ($p.place // ""), $name,
        (if ($intl | length) > 0 then ($intl | from_entries | tojson) else "" end) ]
    | @tsv, "\n"
  ' > "$OUTDIR/$SAFE.tsv"
else
  # The named-language path stays on osmconvert alone: each language is simply another
  # requested column, which awk then folds into the JSON object.
  COLS="@id @lat @lon place name"
  for lang in ${LANGS//,/ }; do COLS="$COLS name:$lang"; done

  osmconvert "$WORK/places.pbf" \
    --all-to-nodes \
    --csv="$COLS" \
    --csv-separator=$'\t' \
    -o="$WORK/raw.tsv"

  awk -v langs="$LANGS" '
    function esc(s) { gsub(/\\/, "\\\\", s); gsub(/"/, "\\\"", s); return s }
    BEGIN { FS = OFS = "\t"; n = split(langs, L, ",") }
    {
      intl = ""
      for (i = 1; i <= n; i++) {
        v = $(5 + i)
        # Nothing to say, or the same thing the plain name already says.
        if (v == "" || v == $5) continue
        intl = intl (intl == "" ? "" : ",") "\"" L[i] "\":\"" esc(v) "\""
      }
      print $1, $2, $3, $4, $5, (intl == "" ? "" : "{" intl "}")
    }
  ' "$WORK/raw.tsv" > "$OUTDIR/$SAFE.tsv"
fi

say "wrote $OUTDIR/$SAFE.tsv ($(wc -l < "$OUTDIR/$SAFE.tsv" | tr -d ' ') rows)"
