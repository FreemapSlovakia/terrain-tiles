#!/usr/bin/env bash
# Fills the gaps of one GEDTM30 band source (build-gedtm30.sh) for shading:
# pixels inside LIMIT and north of 60° S where neither the band nor the ocean
# has data, interpolated (gdal_fillnodata, no smoothing) from the band, the
# ocean's 0 m and WATER polygons burnt at their `ele` in metres, else 0 m. A gap
# wider than twice the search reach keeps a nodata middle: a big lake needs a
# polygon with its level. OUT holds only the gap pixels, on the band's grid and
# in the build-source.sh format.
#
#   build-gedtm30-fill.sh OUT.tif BAND.tif LIMIT.geojson OCEAN.tif WATER.geojson
#
# Resumable: OUT's work directory keeps each checked tile until OUT is written.

set -euo pipefail

out=$1 band=$2 limit=$3 ocean=$4 water=$5
work=${out%.tif}.work
mkdir -p "$work/tiles"

ogr2ogr -overwrite -t_srs EPSG:3857 -nln limit "$work/limit.gpkg" "$limit"
ogr2ogr -overwrite -t_srs EPSG:3857 -nln water "$work/water.gpkg" "$water"

zoom=$(python3 -I - "$work" "$band" "$ocean" <<'EOF'
import math, os, sys, time
import multiprocessing as mp
import numpy as np
from osgeo import gdal, ogr
gdal.UseExceptions()

work, band_path, ocean_path = sys.argv[1:4]
NODATA = -2**31
TILE = 4096
WORKERS = 6
R = 20037508.342789244
SEARCH_M = 30000  # Mercator metres: 15 km on the ground at 60°
SOUTH = -60

def log(*a):
    print(time.strftime('%FT%T'), *a, file=sys.stderr, flush=True)

ds = gdal.Open(band_path)
gt, W, H, srs = ds.GetGeoTransform(), ds.RasterXSize, ds.RasterYSize, ds.GetProjection()
ds = None
og = gdal.Open(ocean_path).GetGeoTransform()
px = gt[1]
zoom = round(math.log2(2 * R / 256 / px))
# The ocean is the coarser grid, f band pixels to its one, aligned to both.
f = round(og[1] / px)
ox, oy = round((gt[0] - og[0]) / og[1]), round((og[3] - gt[3]) / og[1])
md = round(SEARCH_M / px / f) * f
y_south = R / math.pi * math.log(math.tan(math.pi / 4 + math.radians(SOUTH) / 2))
south_row = min(H, math.ceil((gt[3] - y_south) / px))

def init():
    global band_ds, band, ocean_ds, limit_ds, water_ds
    gdal.SetCacheMax(256 << 20)
    band_ds = gdal.Open(band_path)
    band = band_ds.GetRasterBand(1)
    ocean_ds = gdal.Open(ocean_path)
    limit_ds = ogr.Open(f'{work}/limit.gpkg')
    water_ds = ogr.Open(f'{work}/water.gpkg')

def mem(x0, y0, w, h, dtype):
    m = gdal.GetDriverByName('MEM').Create('', w, h, 1, dtype)
    m.SetGeoTransform((gt[0] + x0 * px, px, 0, gt[3] - y0 * px, 0, -px))
    m.SetProjection(srs)
    return m

def burn(ds, x0, y0, w, h):
    m = mem(x0, y0, w, h, gdal.GDT_Byte)
    gdal.RasterizeLayer(m, [1], ds.GetLayer(), burn_values=[1])
    return m.ReadAsArray().astype(bool)

def burn_water(x0, y0, w, h):
    m = mem(x0, y0, w, h, gdal.GDT_Int32)
    m.GetRasterBand(1).Fill(NODATA)
    gdal.RasterizeLayer(m, [1], water_ds.GetLayer(), options=['ATTRIBUTE=v'])
    return m.ReadAsArray()

def read_ocean(x0, y0, w, h):
    a = ocean_ds.GetRasterBand(1).ReadAsArray(ox + x0 // f, oy + y0 // f, w // f, h // f)
    return a.repeat(f, 0).repeat(f, 1)

def job(t):
    tx, ty = t
    cx0, cy0 = tx * TILE, ty * TILE
    cw, ch = min(TILE, W - cx0), min(TILE, H - cy0)
    gap = burn(limit_ds, cx0, cy0, cw, ch)
    gap[max(0, south_row - cy0):] = False
    if gap.any():
        gap &= read_ocean(cx0, cy0, cw, ch) == NODATA
    if gap.any():
        gap &= band.ReadAsArray(cx0, cy0, cw, ch) == NODATA
    if not gap.any():
        return t, 0
    x0, y0 = max(0, cx0 - md), max(0, cy0 - md)
    x1, y1 = min(W, cx0 + cw + md), min(H, cy0 + ch + md)
    w, h = x1 - x0, y1 - y0
    a = band.ReadAsArray(x0, y0, w, h)
    # TODO: the window sees neither the neighbouring band nor Europe's source
    # nor across the antimeridian, so a gap at those edges fills from one side.
    a = np.where(a != NODATA, a, read_ocean(x0, y0, w, h))
    wat = burn_water(x0, y0, w, h)
    put = (wat != NODATA) & burn(limit_ds, x0, y0, w, h) & (a == NODATA)
    a[put] = wat[put]
    m = mem(x0, y0, w, h, gdal.GDT_Int32)
    b = m.GetRasterBand(1)
    b.SetNoDataValue(NODATA)
    b.WriteArray(a)
    gdal.FillNodata(b, None, md, 0)
    out = np.where(gap, b.ReadAsArray(cx0 - x0, cy0 - y0, cw, ch), NODATA).astype(np.int32)
    n = int((out != NODATA).sum())
    if n:
        p = f'{work}/tiles/{tx}_{ty}'
        np.savez_compressed(p + '.part.npz', a=out)
        os.replace(p + '.part.npz', p + '.npz')
    return t, n

if __name__ == '__main__':
    # Each polygon's level in 2 mm steps.
    wds = ogr.Open(f'{work}/water.gpkg', 1)
    wl = wds.GetLayer()
    has_ele = wl.GetLayerDefn().GetFieldIndex('ele') >= 0
    wl.CreateField(ogr.FieldDefn('v', ogr.OFTInteger))
    for feat in wl:
        ele = feat.GetField('ele') if has_ele and feat.IsFieldSetAndNotNull('ele') else 0
        feat.SetField('v', round(float(ele) / 0.002))
        wl.SetFeature(feat)
    wds = wl = None

    done_path = f'{work}/done'
    done = set()
    if os.path.exists(done_path):
        # A torn last line is a tile not done.
        done = {(int(p[0]), int(p[1])) for p in (l.split() for l in open(done_path)) if len(p) == 3}
    todo = [(tx, ty) for ty in range(math.ceil(south_row / TILE))
            for tx in range(math.ceil(W / TILE)) if (tx, ty) not in done]
    log(f'z{zoom}: {len(todo)} tiles to check, search {md} px')
    filled = 0
    # Fork: the script comes from stdin, which a spawned worker cannot import.
    with open(done_path, 'a') as d, mp.get_context('fork').Pool(WORKERS, init) as pool:
        for i, ((tx, ty), n) in enumerate(pool.imap_unordered(job, todo), 1):
            d.write(f'{tx} {ty} {n}\n')
            d.flush()
            filled += n
            if i % 200 == 0:
                log(f'z{zoom}: {i}/{len(todo)} tiles, {filled} px filled')

    log(f'z{zoom}: writing')
    o = gdal.GetDriverByName('GTiff').Create(
        f'{work}/out.tif', W, H, 1, gdal.GDT_Int32,
        ['TILED=YES', 'BLOCKXSIZE=256', 'BLOCKYSIZE=256', 'BIGTIFF=YES', 'SPARSE_OK=TRUE',
         'COMPRESS=ZSTD', 'ZSTD_LEVEL=9', 'PREDICTOR=2'])
    o.SetGeoTransform(gt)
    o.SetProjection(srs)
    ob = o.GetRasterBand(1)
    ob.SetNoDataValue(NODATA)
    ob.SetScale(0.002)
    ob.SetOffset(0)
    for name in sorted(os.listdir(f'{work}/tiles')):
        if name.endswith('.npz') and '.part' not in name:
            tx, ty = map(int, name[:-4].split('_'))
            ob.WriteArray(np.load(f'{work}/tiles/{name}')['a'], tx * TILE, ty * TILE)
            o.FlushCache()
    o = None
    print(zoom)
EOF
)

factors=()
for ((i = 1; i <= zoom - 2; i++)); do factors+=($((1 << i))); done

echo "$(date -Is) z$zoom: overviews ${factors[*]}"
gdaladdo -q -r average \
  --config COMPRESS_OVERVIEW ZSTD --config ZSTD_LEVEL_OVERVIEW 9 --config PREDICTOR_OVERVIEW 2 \
  --config BIGTIFF_OVERVIEW YES --config SPARSE_OK_OVERVIEW YES \
  --config GDAL_NUM_THREADS ALL_CPUS --config GDAL_CACHEMAX 4096 \
  "$work/out.tif" "${factors[@]}"

mv "$work/out.tif" "$out"
# The tiles hold the old inputs' fill: a rebuild must not resume from them.
rm -r "$work"
echo "$(date -Is) $out: done, $(du -h "$out" | cut -f1)"
