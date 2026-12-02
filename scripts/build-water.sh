#!/usr/bin/env bash
# Builds the `water` source: OSM water areas that no DTM covers, each at one
# flat level: the median of the DTM cells on the water where there are 20 or
# more, else the 10th percentile of its shore. Ranked below every DTM, so only
# their gaps take it. Reads the pyramid's z11 mosaic, so run it once the
# pyramid indexes every DTM and not yet `water` itself.
#
#   build-water.sh OUT_DIR WATER.gpkg LIMIT.geojson Z11.gti.gpkg OCEAN.tif GEDTM30.tif
#
# OUT_DIR gets water.tif (EPSG:3857, the build-source.sh format at z13) and
# water-4326.tif (Float32 metres on GEDTM30's grid, for the elevation API).
# WATER.gpkg, from the outdoor map's database on fm5:
#
#   ogr2ogr -f GPKG water.gpkg PG:"host=localhost dbname=freemap user=freemap" -nln water \
#     -sql "SELECT osm_id, type, water, geometry FROM osm_waterareas WHERE type IN
#       ('water', 'reservoir', 'basin', 'riverbank') AND area >= 20000
#       AND NOT coalesce(intermittent, false) AND NOT coalesce(seasonal, false)"

set -euo pipefail

out=$1 water=$2 limit=$3 gti=$4 ocean=$5 gedtm=$6
mkdir -p "$out"
work=$out/work
mkdir -p "$work"

echo "$(date -Is) gap mask from $gti"

# Rasterising does not reproject, and the mask is on the pyramid's grid.
ogr2ogr -overwrite -t_srs EPSG:3857 "$work/limit-3857.gpkg" "$limit"

# Where no DTM answers, the ocean has no data and the area is inside LIMIT.
python3 -I - "$gti" "$ocean" "$work/limit-3857.gpkg" "$work/gaps.tif" <<'EOF'
import sys
import numpy as np
from osgeo import gdal, ogr
gdal.UseExceptions()
gti, ocean, limit, dst = sys.argv[1:5]
src = gdal.Open(gti)
gt, (nx, ny) = src.GetGeoTransform(), (src.RasterXSize, src.RasterYSize)
bounds = (gt[0], gt[3] + gt[5] * ny, gt[0] + gt[1] * nx, gt[3])
# The datasets are kept: a band outlives nothing in the Python bindings.
inside_ds = gdal.Rasterize(dst + '.limit.tif', limit, burnValues=[1], outputBounds=bounds,
                           width=nx, height=ny, outputType=gdal.GDT_Byte,
                           creationOptions=['TILED=YES', 'COMPRESS=ZSTD', 'BIGTIFF=YES'])
sea_nd = -2147483648
sea_ds = gdal.Warp('', ocean, format='VRT', dstSRS='EPSG:3857', resampleAlg='near',
                   outputBounds=bounds, width=nx, height=ny, srcNodata=sea_nd, dstNodata=sea_nd)
inside, sea = inside_ds.GetRasterBand(1), sea_ds.GetRasterBand(1)
out = gdal.GetDriverByName('GTiff').Create(dst, nx, ny, 1, gdal.GDT_Byte,
                                           ['TILED=YES', 'COMPRESS=ZSTD', 'BIGTIFF=YES', 'SPARSE_OK=TRUE'])
out.SetGeoTransform(gt)
out.SetProjection(src.GetProjection())
ob = out.GetRasterBand(1)
ob.SetNoDataValue(0)
band = src.GetRasterBand(1)
step = 256  # rows per strip, each the mosaic's full width
for y in range(0, ny, step):
    h = min(step, ny - y)
    gap = ((band.ReadAsArray(0, y, nx, h) == 0)
           & (sea.ReadAsArray(0, y, nx, h) == sea_nd)
           & (inside.ReadAsArray(0, y, nx, h) == 1))
    if gap.any():
        ob.WriteArray(gap.astype(np.uint8), 0, y)
    if y // step % 40 == 0:
        print(f'gaps: row {y}/{ny}', flush=True)
EOF

echo "$(date -Is) polygonizing the gaps"
rm -f "$work/gaps.gpkg"
gdal_polygonize.py -q -8 "$work/gaps.tif" -f GPKG "$work/gaps.gpkg" gaps

echo "$(date -Is) levels of the water areas the gaps touch"

python3 -I - "$water" "$work/gaps.gpkg" "$gti" "$work/levels.gpkg" <<'EOF'
import sys
import numpy as np
from osgeo import gdal, ogr, osr
gdal.UseExceptions()
water, gaps, gti, dst = sys.argv[1:5]
src = gdal.Open(gti)
band = src.GetRasterBand(1)
gt = src.GetGeoTransform()
px = gt[1]
wds, gds = ogr.Open(water), ogr.Open(gaps)
wl, gl = wds.GetLayer(), gds.GetLayer()

touched = {}
for g in gl:
    geom = g.GetGeometryRef()
    wl.SetSpatialFilter(geom)
    for w in wl:
        if w.GetFID() in touched:
            continue
        try:
            wg = w.GetGeometryRef().MakeValid()
            if not wg.Intersects(geom):
                continue
        except RuntimeError as e:
            print(f'levels: skipped {w.GetFID()}, {e}', flush=True)
            continue
        river = w.GetField('type') == 'riverbank' or w.GetField('water') in ('river', 'canal', 'stream')
        touched[w.GetFID()] = (wg.Clone(), river)
wl.SetSpatialFilter(None)
print(f'levels: {len(touched)} water areas touch a gap', flush=True)

srs = osr.SpatialReference()
srs.ImportFromEPSG(3857)
ods = ogr.GetDriverByName('GPKG').CreateDataSource(dst)
ol = ods.CreateLayer('levels', srs, ogr.wkbMultiPolygon)
ol.CreateField(ogr.FieldDefn('level', ogr.OFTReal))
ol.CreateField(ogr.FieldDefn('raw', ogr.OFTInteger))
ol.CreateField(ogr.FieldDefn('area', ogr.OFTReal))
ods.StartTransaction()
kept = skipped = 0
for fid, (geom, river) in touched.items():
    # The shore: a ring one cell wide just outside the water.
    try:
        ring = geom.Buffer(px).Difference(geom)
    except RuntimeError as e:
        print(f'levels: skipped {fid}, {e}', flush=True)
        skipped += 1
        continue
    x0, x1, y0, y1 = ring.GetEnvelope()
    c0, c1 = max(0, int((x0 - gt[0]) / px)), min(src.RasterXSize, int((x1 - gt[0]) / px) + 1)
    r0, r1 = max(0, int((gt[3] - y1) / px)), min(src.RasterYSize, int((gt[3] - y0) / px) + 1)
    if c1 <= c0 or r1 <= r0:
        continue
    mem = gdal.GetDriverByName('MEM').Create('', c1 - c0, r1 - r0, 1, gdal.GDT_Byte)
    mem.SetGeoTransform((gt[0] + c0 * px, px, 0, gt[3] - r0 * px, 0, -px))
    mem.SetProjection(srs.ExportToWkt())
    mds = ogr.GetDriverByName('Memory').CreateDataSource('')
    ml = mds.CreateLayer('r', srs)
    ml.CreateField(ogr.FieldDefn('zone', ogr.OFTInteger))
    # 1 the shore ring, 2 the water.
    for z, g in ((1, ring), (2, geom)):
        f = ogr.Feature(ml.GetLayerDefn())
        f.SetGeometry(g)
        f.SetField('zone', z)
        ml.CreateFeature(f)
    gdal.RasterizeLayer(mem, [1], ml, options=['ATTRIBUTE=zone'])
    zone = mem.ReadAsArray()
    h = band.ReadAsArray(c0, r0, c1 - c0, r1 - r0)
    inner = h[(zone == 2) & (h > 0)] * 0.1 - 500.0
    shore = h[(zone == 1) & (h > 0)] * 0.1 - 500.0
    # A DTM's values on the water itself are its level; behind dikes the
    # shore lies far above and below it.
    if inner.size >= 20:
        lo, hi = np.percentile(inner, [25, 75])
        level = float(np.median(inner))
    elif shore.size >= 3:
        # A lake's banks rise from it, so only a river's spread counts below.
        lo, hi = np.percentile(shore, [10, 90])
        level = float(lo)
        hi = hi if river else lo
    else:
        skipped += 1
        continue
    # A level varying that much slopes, which one flat level would step.
    if hi - lo > 5.0:
        print(f'levels: skipped {fid}, {lo:.1f}..{hi:.1f} m', flush=True)
        skipped += 1
        continue
    o = ogr.Feature(ol.GetLayerDefn())
    o.SetGeometry(ogr.ForceToMultiPolygon(geom))
    o.SetField('level', level)
    o.SetField('raw', int(round(level * 500)))
    o.SetField('area', geom.GetArea())
    ol.CreateFeature(o)
    kept += 1
ods.CommitTransaction()
print(f'levels: {kept} kept, {skipped} skipped', flush=True)
EOF

co=(-co TILED=YES -co BLOCKXSIZE=256 -co BLOCKYSIZE=256 -co BIGTIFF=YES -co SPARSE_OK=TRUE
  -co COMPRESS=ZSTD -co ZSTD_LEVEL=9 -co PREDICTOR=2 -co NUM_THREADS=ALL_CPUS)

read -r merc geo tr < <(python3 -I - "$limit" "$gedtm" <<'EOF'
import math, sys
from osgeo import gdal, ogr
gdal.UseExceptions()
lim = ogr.Open(sys.argv[1])
w, e, s, n = lim.GetLayer().GetExtent()
R = 20037508.342789244
q = 2 * R / 256  # one z8 tile
mx = lambda lon: lon * R / 180
my = lambda lat: math.log(math.tan(math.pi / 4 + math.radians(min(lat, 85.0511)) / 2)) * R / math.pi
snap = lambda v, f: f((v + R) / q) * q - R
merc = (snap(mx(w), math.floor), snap(my(s), math.floor), snap(mx(e), math.ceil), snap(my(n), math.ceil))
x0, px, _, y0, _, py = gdal.Open(sys.argv[2]).GetGeoTransform()
g = lambda v, o, p, f: o + f((v - o) / p) * p
geo = (g(w, x0, px, math.floor), g(s, y0, py, math.ceil), g(e, x0, px, math.ceil), g(n, y0, py, math.floor))
print(','.join(map(repr, merc)), ','.join(map(repr, geo)), repr(px))
EOF
)

echo "$(date -Is) rasterising water.tif at z13"
IFS=, read -r w s e n <<< "$merc"
px13=$(python3 -c "print(2 * 20037508.342789244 / 256 / 2**13)")
# Largest first, so a smaller area inside or over another keeps its own level.
burn="SELECT * FROM levels ORDER BY area DESC"
gdal_rasterize -sql "$burn" -a raw -init -2147483648 -a_nodata -2147483648 -ot Int32 \
  -a_srs EPSG:3857 -te "$w" "$s" "$e" "$n" -tr "$px13" "$px13" "${co[@]}" \
  --config GDAL_CACHEMAX 4096 "$work/levels.gpkg" "$out/water.tmp.tif"
gdal_edit.py -scale 0.002 -offset 0 "$out/water.tmp.tif"
gdaladdo -r average \
  --config COMPRESS_OVERVIEW ZSTD --config ZSTD_LEVEL_OVERVIEW 9 --config PREDICTOR_OVERVIEW 2 \
  --config BIGTIFF_OVERVIEW YES --config SPARSE_OK_OVERVIEW YES --config GDAL_CACHEMAX 4096 \
  "$out/water.tmp.tif" 2 4 8 16 32 64 128 256 512 1024 2048
mv "$out/water.tmp.tif" "$out/water.tif"

echo "$(date -Is) rasterising water-4326.tif"
IFS=, read -r w s e n <<< "$geo"
# gdal_rasterize does not reproject, so the levels go to EPSG:4326 first.
ogr2ogr -overwrite -t_srs EPSG:4326 "$work/levels-4326.gpkg" "$work/levels.gpkg"
gdal_rasterize -sql "$burn" -a level -init -9999 -a_nodata -9999 -ot Float32 \
  -a_srs EPSG:4326 -te "$w" "$s" "$e" "$n" -tr "$tr" "$tr" "${co[@]}" \
  --config GDAL_CACHEMAX 4096 "$work/levels-4326.gpkg" "$out/water-4326.tmp.tif"
mv "$out/water-4326.tmp.tif" "$out/water-4326.tif"

echo "$(date -Is) done: $(du -h "$out/water.tif" "$out/water-4326.tif" | tr '\n' ' ')"
