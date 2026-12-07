#!/usr/bin/env bash
#
# Turns the per-area TSVs into one SQLite database per tile, plus a manifest.
#
# Tiles are a fixed grid in degrees, named after their south-west corner, and only the
# non-empty ones are written: a tile missing from the manifest holds no places. Each tile
# is built with an overlap, so a place just outside its edge is still inside the file, and
# a consumer looking near a boundary does not have to fetch the neighbor.
#
# Rows are clustered on a coarse cell, which is the table's primary key rather than a
# secondary index: rows near each other in space sit on the same pages, so a bounding-box
# query is a range scan over the table itself. It costs a few bytes per row where an index
# costs five times as much.
#
#   cell = floor((lat + 90) / cell_degrees) * (360 / cell_degrees)
#        + floor((lon + 180) / cell_degrees)
#
# Coordinates are integers scaled by 100000, a little over a meter.
#
# Usage:
#   ./tile.sh [-i TSVDIR] [-o OUTDIR] [-d DEGREES] [-c CELL_DEGREES]
#             [-b OVERLAP_DEGREES] [-t TYPES] [-v VERSION] [-n]
#
#   -i TSVDIR  input directory of .tsv files (default: work/tsv)
#   -o OUTDIR  output directory (default: work/tiles)
#   -d DEG     tile size in degrees (default: 5)
#   -c DEG     clustering cell size in degrees (default: 0.1)
#   -b DEG     overlap added on every side of a tile (default: 0.1, about 11 km)
#   -t TYPES   comma-separated place=* values, in the order their ids are assigned;
#              must match what extract.sh was given
#   -v VERSION version string for the manifest (default: today, UTC)
#   -r WHAT    what the build covered, recorded in the manifest as a label (default:
#              planet). Nothing reads it; it is there so that a file found later says
#              what it is, rather than leaving a reader to wonder why a country is
#              missing from it.
#   -l LANGS   what extract.sh was given, recorded in the manifest so a consumer knows
#              which localized names the tiles hold. The column itself is written
#              whenever the data has one, with or without this.
#   -n         drop osm_type and osm_id from the tiles, saving about 7 bytes a place
#
set -euo pipefail

TSVDIR="work/tsv"
OUTDIR="work/tiles"
DEG=5
CELL=0.1
OVERLAP=0.1
TYPES="town,village,city,suburb,hamlet,locality"
VERSION="$(date -u +%Y-%m-%d)"
LANGS=""
COVERAGE="planet"
WITH_OSM=1

while getopts ":i:o:d:c:b:t:v:l:r:nh" opt; do
  case "$opt" in
    i) TSVDIR="$OPTARG" ;;
    o) OUTDIR="$OPTARG" ;;
    d) DEG="$OPTARG" ;;
    c) CELL="$OPTARG" ;;
    b) OVERLAP="$OPTARG" ;;
    t) TYPES="$OPTARG" ;;
    v) VERSION="$OPTARG" ;;
    l) LANGS="$OPTARG" ;;
    r) COVERAGE="${OPTARG:-planet}" ;;
    n) WITH_OSM=0 ;;
    h) sed -n '2,40p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option -$OPTARG (try -h)" >&2; exit 2 ;;
  esac
done

for tool in sqlite3 jq gzip; do
  command -v "$tool" >/dev/null || { echo "missing $tool" >&2; exit 1; }
done
ls "$TSVDIR"/*.tsv >/dev/null 2>&1 || { echo "no .tsv files in $TSVDIR" >&2; exit 1; }

# Everything is integer arithmetic at 1e5, so no SQLite build needs the math functions.
e5() { awk -v v="$1" 'BEGIN { printf "%d", (v * 100000) + (v >= 0 ? 0.5 : -0.5) }'; }
DEG_E5=$(e5 "$DEG"); CELL_E5=$(e5 "$CELL"); OVL_E5=$(e5 "$OVERLAP")
LON_CELLS=$(( 36000000 / CELL_E5 ))

mkdir -p "$OUTDIR"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
STAGING="$WORK/staging.db"

T0=$(date +%s)
say() { printf '[tile] +%ss %s\n' "$(( $(date +%s) - T0 ))" "$*" >&2; }

# ------------------------------------------------------------------------------ staging
#
# One table holding every area's rows, deduplicated on the OSM id. Neighboring Geofabrik
# extracts overlap at their borders, so the same village arrives several times; the id is
# the only exact way to tell that it is the same village.
say "loading $(ls "$TSVDIR"/*.tsv | wc -l | tr -d ' ') files"

{
  echo "CREATE TABLE raw (id TEXT, lat TEXT, lon TEXT, place TEXT, name TEXT, name_intl TEXT);"
  # ascii mode rather than tabs: tabs mode still honors the CSV quoting rules, and a name
  # containing a double quote would swallow the rest of its line.
  echo ".mode ascii"
  printf '.separator "\\t" "\\n"\n'
  for f in "$TSVDIR"/*.tsv; do printf ".import '%s' raw\n" "$f"; done
} | sqlite3 "$STAGING"

TYPE_VALUES=$(awk -v t="$TYPES" 'BEGIN { n = split(t, a, ","); for (i = 1; i <= n; i++)
  printf "%s(%d,\x27%s\x27)", (i > 1 ? "," : ""), i, a[i] }')

sqlite3 "$STAGING" <<SQL
CREATE TABLE place_types (id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE);
INSERT INTO place_types (id, name) VALUES $TYPE_VALUES;

CREATE TABLE places (
  osm_type INTEGER NOT NULL,
  osm_id   INTEGER NOT NULL,
  lat_e5   INTEGER NOT NULL,
  lon_e5   INTEGER NOT NULL,
  name     TEXT NOT NULL,
  name_intl TEXT,
  type_id  INTEGER NOT NULL,
  PRIMARY KEY (osm_type, osm_id)
) WITHOUT ROWID;

-- The place filter is applied here, not only by osmium: the nodes a matched way or
-- relation references come along with it and keep their own tags, so values nobody asked
-- for reach the TSV without ever having matched the filter.
INSERT OR IGNORE INTO places (osm_type, osm_id, lat_e5, lon_e5, name, name_intl, type_id)
SELECT CASE WHEN CAST(r.id AS INTEGER) >= 2000000000000000 THEN 2
            WHEN CAST(r.id AS INTEGER) >= 1000000000000000 THEN 1 ELSE 0 END,
       CAST(r.id AS INTEGER) % 1000000000000000,
       CAST(ROUND(CAST(r.lat AS REAL) * 100000) AS INTEGER),
       CAST(ROUND(CAST(r.lon AS REAL) * 100000) AS INTEGER),
       r.name, NULLIF(r.name_intl, ''), t.id
FROM raw r JOIN place_types t ON t.name = r.place
WHERE r.name <> '' AND r.lat <> '' AND r.lon <> '';
DROP TABLE raw;
SQL

TOTAL=$(sqlite3 "$STAGING" "SELECT COUNT(*) FROM places;")
say "$TOTAL places after deduplication"

# --------------------------------------------------------------------------- the tiles
#
# SQLite's integer division truncates toward zero, so a negative coordinate needs one
# subtracted to become a floor. Only the tiles that actually hold something are listed.
FD='CASE WHEN %s < 0 AND %s %% %d <> 0 THEN %s / %d - 1 ELSE %s / %d END'
tile_expr() { printf "$FD" "$1" "$1" "$DEG_E5" "$1" "$DEG_E5" "$1" "$DEG_E5"; }
TLAT=$(tile_expr lat_e5); TLON=$(tile_expr lon_e5)

sqlite3 "$STAGING" "SELECT DISTINCT ($TLAT), ($TLON) FROM places ORDER BY 1, 2;" |
  tr '|' ' ' > "$WORK/tiles.txt"
say "$(wc -l < "$WORK/tiles.txt" | tr -d ' ') non-empty tiles"

COLS="cell, lat_e5, lon_e5, name, type_id"
EXTRA_DDL=""
SELECT_EXTRA=""

# The column is there when the data has something to put in it, so a build without
# localized names carries no empty column, and one with them needs no flag to say so.
HAS_INTL=$(sqlite3 "$STAGING" "SELECT EXISTS (SELECT 1 FROM places WHERE name_intl IS NOT NULL);")
if [ "$HAS_INTL" = 1 ]; then
  COLS="$COLS, name_intl"
  EXTRA_DDL="  name_intl TEXT,
"
  SELECT_EXTRA=", name_intl"
  say "$(sqlite3 "$STAGING" "SELECT COUNT(*) FROM places WHERE name_intl IS NOT NULL;") places carry localized names"
fi

if [ "$WITH_OSM" = 1 ]; then
  COLS="$COLS, osm_type, osm_id"
  EXTRA_DDL="$EXTRA_DDL  osm_type INTEGER NOT NULL,
  osm_id   INTEGER NOT NULL,
"
  SELECT_EXTRA="$SELECT_EXTRA, osm_type, osm_id"
fi

: > "$WORK/index.tsv"
while read -r TI LI; do
  LAT=$(( TI * DEG_E5 )); LON=$(( LI * DEG_E5 ))
  NAME="t$(printf '%+d' $(( LAT / 100000 )))$(printf '%+d' $(( LON / 100000 )))"
  OUT="$OUTDIR/$NAME.db"
  rm -f "$OUT" "$OUT.gz"

  sqlite3 "$STAGING" <<SQL
ATTACH '$OUT' AS t;
CREATE TABLE t.place_types (id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE);
INSERT INTO t.place_types SELECT id, name FROM place_types;
CREATE TABLE t.places (
  cell    INTEGER NOT NULL,
  lat_e5  INTEGER NOT NULL,
  lon_e5  INTEGER NOT NULL,
  name    TEXT NOT NULL,
  type_id INTEGER NOT NULL REFERENCES place_types(id),
$EXTRA_DDL  PRIMARY KEY (cell, lat_e5, lon_e5, name)
) WITHOUT ROWID;
INSERT OR IGNORE INTO t.places ($COLS)
SELECT (CASE WHEN (lat_e5 + 9000000) < 0 THEN (lat_e5 + 9000000) / $CELL_E5 - 1
             ELSE (lat_e5 + 9000000) / $CELL_E5 END) * $LON_CELLS
       + (CASE WHEN (lon_e5 + 18000000) < 0 THEN (lon_e5 + 18000000) / $CELL_E5 - 1
               ELSE (lon_e5 + 18000000) / $CELL_E5 END),
       lat_e5, lon_e5, name, type_id$SELECT_EXTRA
FROM places
WHERE lat_e5 BETWEEN $(( LAT - OVL_E5 )) AND $(( LAT + DEG_E5 + OVL_E5 ))
  AND lon_e5 BETWEEN $(( LON - OVL_E5 )) AND $(( LON + DEG_E5 + OVL_E5 ));
DETACH t;
SQL
  sqlite3 "$OUT" "VACUUM;"
  ROWS=$(sqlite3 "$OUT" "SELECT COUNT(*) FROM places;")
  gzip -9 "$OUT"
  chmod 644 "$OUT.gz"
  BYTES=$(wc -c < "$OUT.gz" | tr -d ' ')
  SHA=$(shasum -a 256 "$OUT.gz" | cut -d' ' -f1)
  printf '%d,%d\t%s\t%d\t%s\t%d\n' $(( LAT / 100000 )) $(( LON / 100000 )) "$NAME.db.gz" "$BYTES" "$SHA" "$ROWS" \
    >> "$WORK/index.tsv"
done < "$WORK/tiles.txt"

# ------------------------------------------------------------------------- the manifest
jq -Rn --arg version "$VERSION" --arg deg "$DEG" --arg cell "$CELL" --arg ovl "$OVERLAP" \
       --arg types "$TYPES" --arg langs "$LANGS" --arg coverage "$COVERAGE" --rawfile rows "$WORK/index.tsv" '
  {
    version: $version,
    built: (now | todate),
    coverage: $coverage,
    tile_degrees: ($deg | tonumber),
    cell_degrees: ($cell | tonumber),
    overlap_degrees: ($ovl | tonumber),
    coordinate_scale: 100000,
    place_types: ([$types | split(",") | to_entries[] | {key: ((.key + 1) | tostring), value: .value}] | from_entries),
    languages: (if $langs == "" then null elif $langs == "all" then "all" else ($langs | split(",")) end),
    tiles: ([$rows | split("\n")[] | select(length > 0) | split("\t")
             | {key: .[0], value: {file: .[1], bytes: (.[2] | tonumber),
                                   sha256: .[3], rows: (.[4] | tonumber)}}] | from_entries)
  }' > "$OUTDIR/manifest.json"

say "wrote $OUTDIR/manifest.json"
