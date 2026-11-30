#!/usr/bin/env bash
# Builds the `ocean` source: 0 m over the oceans, nodata on land, worldwide at
# z10 in the build-source.sh format. From the OSM water polygons, the Caspian
# left out, grown two pixels inland so it closes the gap between a DTM's edge
# and the coastline; ranked last, it never overrides real data.
#
#   build-sea.sh OUT.tif [WORKDIR]

set -euo pipefail

out=$1
work=${2:-${out%.tif}.work}
zoom=10
mkdir -p "$work"

read -r px grow caspian < <(python3 - "$zoom" <<'EOF'
import math, sys
R = 20037508.342789244
px = 2 * R / 256 / 2 ** int(sys.argv[1])
x = lambda lon: lon * R / 180
y = lambda lat: math.log(math.tan(math.pi / 4 + math.radians(lat) / 2)) * R / math.pi
print(f'{px!r} {2 * px!r} {x(46)!r},{y(36)!r},{x(55.5)!r},{y(47.5)!r}')
EOF
)
R=20037508.342789244

zip=$work/water-polygons-split-3857.zip
if [ ! -f "$zip" ]; then
  curl -fL --retry 3 -o "$zip.part" https://osmdata.openstreetmap.de/download/water-polygons-split-3857.zip
  mv "$zip.part" "$zip"
fi

echo "$(date -Is) $out: growing the water polygons by $grow m"

ogr2ogr -overwrite -f GPKG -nln sea "$work/sea.gpkg" \
  "/vsizip/$zip/water-polygons-split-3857/water_polygons.shp" \
  -dialect SQLite -sql "SELECT ST_Buffer(geometry, $grow) AS geometry FROM water_polygons
    WHERE NOT MbrIntersects(geometry, BuildMbr($caspian))"

echo "$(date -Is) $out: rasterising at z$zoom, px $px"

tmp=${out%.tif}.tmp.tif
gdal_rasterize -l sea -burn 0 -at -init -2147483648 -a_nodata -2147483648 -ot Int32 \
  -a_srs EPSG:3857 -te -$R -$R $R $R -tr "$px" "$px" \
  -co TILED=YES -co BLOCKXSIZE=256 -co BLOCKYSIZE=256 -co BIGTIFF=YES -co SPARSE_OK=TRUE \
  -co COMPRESS=ZSTD -co ZSTD_LEVEL=9 -co PREDICTOR=2 -co NUM_THREADS=ALL_CPUS \
  --config GDAL_CACHEMAX 4096 --config GDAL_NUM_THREADS ALL_CPUS \
  "$work/sea.gpkg" "$tmp"

gdal_edit.py -scale 0.002 -offset 0 "$tmp"

gdaladdo -r average \
  --config COMPRESS_OVERVIEW ZSTD --config ZSTD_LEVEL_OVERVIEW 9 --config PREDICTOR_OVERVIEW 2 \
  --config BIGTIFF_OVERVIEW YES --config SPARSE_OK_OVERVIEW YES \
  --config GDAL_NUM_THREADS ALL_CPUS --config GDAL_CACHEMAX 4096 \
  "$tmp" 2 4

# Open sea, then Bratislava and the Caspian: 0, then nodata twice.
for p in "-20 45" "17.1 48.15" "50.5 42"; do
  echo "$p: $(gdallocationinfo -valonly -wgs84 "$tmp" $p)"
done

mv "$tmp" "$out"

echo "$(date -Is) $out: done, $(du -h "$out" | cut -f1)"
