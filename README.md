# osm-place-index

Builds an offline index of OpenStreetMap's named places, cut into small SQLite databases
on a degree grid, with a manifest describing them.

The point is to answer "what places are near this coordinate" without a network call.
Overpass can answer it live, but it is a shared, heavily loaded service, and for data that
changes as slowly as the names and positions of settlements there is little reason to ask
it twice. One build produces files that an app, a device, or a batch job can carry.

Nothing here is specific to any consumer: the output is a plain SQLite schema and a JSON
manifest.

## What you get

```
tiles/
  manifest.json
  t+45+15.db.gz
  t+45+20.db.gz
  ...
```

One gzipped SQLite database per 5° by 5° tile, named after its south-west corner, and only
for tiles that hold something. A tile missing from the manifest holds no places, which a
consumer should treat as empty rather than as an error.

Each tile:

```sql
CREATE TABLE place_types (id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE);
CREATE TABLE places (
  cell     INTEGER NOT NULL,
  lat_e5   INTEGER NOT NULL,   -- degrees * 100000, a little over a meter
  lon_e5   INTEGER NOT NULL,
  name      TEXT NOT NULL,
  type_id   INTEGER NOT NULL REFERENCES place_types(id),
  name_intl TEXT,              -- {"hu":"Kolozsvár","en":"Cluj-Napoca"}; only with -l
  osm_type  INTEGER NOT NULL,  -- 0 node, 1 way, 2 relation; omitted with -n
  osm_id    INTEGER NOT NULL,  -- omitted with -n
  PRIMARY KEY (cell, lat_e5, lon_e5, name)
) WITHOUT ROWID;
```

The manifest carries the grid's parameters, the type ids, and for every tile its file
name, byte count, sha256, and row count:

```json
{
  "version": "2026-12-01",
  "tile_degrees": 5,
  "cell_degrees": 0.1,
  "overlap_degrees": 0.1,
  "coordinate_scale": 100000,
  "coverage": "planet",
  "place_types": { "1": "town", "2": "village", "3": "city",
                   "4": "suburb", "5": "hamlet", "6": "locality" },
  "languages": ["hu", "en", "de"],
  "tiles": { "45,15": { "file": "t+45+15.db.gz", "bytes": 247373,
                        "sha256": "0de50a…", "rows": 12196 } }
}
```

## Building

Needs `osmium` (osmium-tool), `osmconvert` (osmctools), `sqlite3`, `jq`, and `curl`.

```sh
brew install osmium-tool osmctools jq            # macOS
sudo apt install osmium-tool osmctools jq sqlite3  # Debian, Ubuntu

./bin/build.sh -r europe          # a continent
./bin/build.sh -r hungary         # one country
./bin/build.sh -r bayern          # one sub-region, or any level in between
./bin/build.sh                    # the planet
```

Options worth knowing: `-d` for the tile size in degrees, `-t` for which `place=*` values
to keep, `-l` for localized names, `-n` to drop the OSM identity and save about 7 bytes a
place, `-j` for how many areas to download at once.

The scripts also run on their own: `bin/areas.sh` resolves the work list, `bin/extract.sh`
reduces one `.osm.pbf` to a TSV, and `bin/tile.sh` turns a directory of those into tiles.

`.github/workflows/build.yml` is the same three scripts spread over a job matrix, which is
how a planet build is meant to run. It publishes the tiles as release assets, which are
then fetched by URL with no API call and no authentication.

It runs quarterly. Settlement names and positions change slowly enough that a fresher
build would mostly re-serve the same rows, and the input is a donated service: a planet
build moves on the order of a hundred gigabytes out of Geofabrik. Note that GitHub
disables a scheduled workflow after 60 days without repository activity, which is shorter
than the gap between quarterly runs, so the cron needs an occasional manual run or commit
to stay alive.

`.github/workflows/rerun.yml` watches for a failed build and reruns its failed jobs, up to
three times, waiting 10, 20, and 40 minutes. Geofabrik sometimes refuses every connection
from one runner, and a single chunk that fails keeps the whole build from being published.
A rerun gets a new runner and keeps the output of the chunks that succeeded. If the build
still fails after the third, the rerun workflow fails too.

Both the scheduled and the manual run carry every `name:xx` tag the data has, since a
consumer that gains a display language should not have to wait for the next quarterly build
to show it. A manual run can ask for a named list instead, or for `none`.

The scheduled run takes no inputs, so it builds the planet and publishes a full release: it
is the one a consumer resolving the latest release will find. A manual run defaults to one
country and to a prerelease, because a manual run is a test. Untick that input to publish a
manual build as a release, or promote one afterwards with
`gh release edit <tag> --prerelease=false`.

## Localized names

```sh
./bin/build.sh -r europe -l hu,en,de     # these languages
./bin/build.sh -r europe -l all          # every name:xx the data carries
```

`name_intl` then holds a JSON object of the `name:xx` tags, null for a row that has none,
which is how a consumer can show Kolozsvár to one reader and Cluj-Napoca to another. A
value identical to the plain `name` is dropped rather than stored twice, and the manifest
records which languages the build asked for.

The cost of `all` is real but lopsided. In Hungary, 30% of places carry at least one
`name:xx`, spread over 140 languages, and the tag counts are dominated by bulk
transliterations: 4597 rows have `name:sr` and 1424 have `name:ru`, against 35 with
`name:en`. Measured on the gzipped tiles:

| | size | over plain |
| --- | --- | --- |
| no localized names | 352 KB | |
| `-l hu,en,de,ro,sk` | 364 KB | +3% |
| `-l all` | 436 KB | +24% |

So a named list is not a compromise, it is the better product for most consumers, and
`all` is there for completeness.

With a list, the languages are extra columns asked of `osmconvert` and the pipeline is
unchanged. `all` cannot work that way, since a tag name cannot be globbed, so that mode
converts to centers first and then exports JSON through `jq`, which is cheap because it
runs on the filtered file rather than on the whole extract. A key counts as a language
only if it looks like one, so `name:zh-Hant` is kept while `name:etymology` and
`name:left` are not.

## Consuming the tiles

Start from one fixed URL, which always redirects to the newest release:

```
https://github.com/TrailLogger/osm-place-index/releases/latest/download/manifest.json
```

The manifest names its own release in `version`, and the tiles are then fetched from that
tag rather than from `latest` again:

```
https://github.com/TrailLogger/osm-place-index/releases/download/2027-01-01/t+45+15.db.gz
```

The difference matters when a build is published while a download is in progress: `latest`
would start serving files from a release whose checksums are not the ones just read. Verify
each file against the `sha256` in the manifest before using it, and keep the tag and the
checksum alongside the tile. An update then costs one manifest fetch and a comparison per
tile, so a quarterly build that changed four tiles means four downloads rather than a
region.

Two conventions to rely on. A tile absent from the manifest holds no places, which a
consumer should treat as empty rather than as an error. And `latest` skips prereleases,
which is what partial and test builds are published as, so what it resolves to is a full
build. The `coverage` field says which, in words.

No API call, no token, and no rate limit: release assets on a public repository are plain
redirecting downloads.

## How it works

**The work list is Geofabrik's own index**, `index-v1-nogeom.json`, walked to its leaves,
with `-r` naming any level of that tree to restrict to: an area is taken when it or any of
its parents is named, so `-r germany` means its 29 leaves and `-r bayern` means its seven.
Leaves means sub-country areas wherever a country has them: Bavaria rather than Germany,
California rather than the United States. The largest download is then a few hundred
megabytes instead of several gigabytes, which fits a modest machine, parallelizes, and
makes a failure cheap to retry. Four leaves are cross-border composites that duplicate
country extracts and are skipped: `alps`, `dach`, `britain-and-ireland`, and
`great-britain`.

**Each area is reduced before the next is fetched.** `osmium tags-filter` keeps the
objects carrying a wanted `place=*` value, and `osmconvert --all-to-nodes` replaces each
way and relation with a node at its geographic center, so nothing downstream deals with
polygons. The `.osm.pbf` is deleted as soon as it has been filtered, so the disk holds one
at a time rather than the hundred gigabytes a planet's worth of extracts would need.

**Deduplication is on the OSM id.** Neighboring extracts overlap at their borders, so the
same village arrives several times, and the id is the only exact way to know it is the
same village. This is also why the id is carried through the build even when `-n` drops it
from the output.

**Rows are clustered, not indexed.** `cell` is a coarse quantization of the coordinate and
it is the table's primary key, so rows near each other in space sit on the same pages and a
bounding-box query is a range scan over the table itself:

```sql
SELECT name, lat_e5, lon_e5, type_id
  FROM places
 WHERE cell BETWEEN ? AND ?
   AND lat_e5 BETWEEN ? AND ? AND lon_e5 BETWEEN ? AND ?;
```

```
cell = floor((lat + 90) / cell_degrees) * (360 / cell_degrees)
     + floor((lon + 180) / cell_degrees)
```

Cells are contiguous within one band of latitude, so a bounding box is a few ranges rather
than one. Clustering costs about 2.5 bytes a row where a secondary index on the
coordinates costs 15.

**Tiles are built with an overlap**, 0.1° on every side by default, so a place just outside
a tile's edge is still in the file and a consumer working near a boundary does not have to
fetch the neighbor. The duplicate rows are harmless: `INSERT OR IGNORE` against the primary
key collapses them when two tiles are merged.

## What it weighs

Measured, with the six default place types:

| | places | tile file |
| --- | --- | --- |
| Hungary | 16730 | 524 KB, 32 bytes a place |
| Albania | 4570 | |
| Denmark | 10133 | |

Dropping the OSM identity with `-n` takes it to 29.6 bytes a place. Gzipped, which is how
the tiles are published, it is nearer 18.

Extrapolating by area, which predicts place counts far better than extract size does,
Europe is 1.0 to 1.45 million places without Russia and Turkey, about 45 MB with them, and
the planet is somewhere between 3 and 7 million, 100 to 220 MB. One country is under a
megabyte.

A country extract takes seconds: Hungary's 317 MB of PBF yields its tiles in about three.
The cost of a large build is almost entirely downloading.

## Limits

- **No antimeridian wrapping.** A tile at 175°E does not include places just across 180°.
- **Tiles are equal in degrees, not in area**, so polar tiles are narrow and numerous.
  Antarctica's 300 places land in 81 tiles.
- **`locality` is tagged unevenly.** It is 57% of Hungary's rows, 10% of Denmark's, and 1%
  of Albania's, and unlike the other five it does not mean a settlement. Drop it with `-t`
  if that is not what you want.
- **Beyond `name` and the `name:xx` that `-l` asks for**, nothing is kept: not
  `int_name`, not `alt_name`, not `population`.

## License

The scripts are MIT, see `LICENSE`. The databases they build are derived from
OpenStreetMap and are subject to ODbL: see `ATTRIBUTION.md` for what has to be credited
and where.
