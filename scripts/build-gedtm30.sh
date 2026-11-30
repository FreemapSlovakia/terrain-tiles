#!/usr/bin/env bash
# Builds the gedtm30 source through build-source.sh at z13, clipped to the
# outdoor map's area: the bbox of LIMIT, and nodata outside the polygon.
# The clip runs on GEDTM30's own grid, nearest, so the one resampling is
# build-source.sh's warp.
#
#   build-gedtm30.sh OUT.tif GEDTM30.tif LIMIT.geojson CT_FILE

set -euo pipefail

out=$1 src=$2 limit=$3 ct=$4
here=$(dirname "$(realpath "$0")")
cut=${out%.tif}.cut.vrt

read -r te tr nodata merc < <(python3 -I - "$src" "$limit" <<'EOF'
import math, sys
from osgeo import gdal, ogr
gdal.UseExceptions()
src, limit = sys.argv[1:3]
ds = gdal.Open(src)
x0, px, _, y0, _, py = ds.GetGeoTransform()
lim = ogr.Open(limit)
w, e, s, n = lim.GetLayer().GetExtent()
m = 0.01  # degrees beyond the polygon, so the cutline alone decides the edge
snap = lambda v, o, p, f: o + f((v - o) / p) * p
te = (snap(w - m, x0, px, math.floor), snap(s - m, y0, py, math.ceil),
      snap(e + m, x0, px, math.ceil), snap(n + m, y0, py, math.floor))
R = 20037508.342789244
mx = lambda lon: lon * R / 180
my = lambda lat: math.log(math.tan(math.pi / 4 + math.radians(min(lat, 85.0511)) / 2)) * R / math.pi
print(','.join(map(repr, te)), repr(px), repr(ds.GetRasterBand(1).GetNoDataValue()),
      ','.join(map(repr, (mx(w), my(s), mx(e), my(n)))))
EOF
)

IFS=, read -r w s e n <<< "$te"
gdalwarp -q -overwrite -of VRT -r near -te "$w" "$s" "$e" "$n" -tr "$tr" "$tr" \
  -cutline "$limit" -dstnodata "$nodata" "$src" "$cut"

IFS=, read -r w s e n <<< "$merc"
"$here/build-source.sh" "$out" "$cut" EPSG:4326 "$ct" 13 "$w" "$s" "$e" "$n"

rm -f "$cut"
