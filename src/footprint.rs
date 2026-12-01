//! Where a source actually has data, from an overview: a tile that
//! misses it is skipped before a handle is taken.

use crate::error::AppError;
use gdal::Dataset;

const MAX_CELLS: usize = 1 << 24;

pub struct Footprint {
    west: f64,
    north: f64,
    /// Projected metres per mask cell.
    cell: f64,
    width: usize,
    height: usize,
    /// Row-major; true where any overview pixel under the cell has data.
    mask: Vec<bool>,
}

impl Footprint {
    /// `None` when the file has no overviews to build it from cheaply.
    pub fn build(ds: &Dataset) -> Result<Option<Self>, AppError> {
        let band = ds.rasterband(1)?;
        let count = band.overview_count()?;

        if count < 1 {
            return Ok(None);
        }

        // The finest overview that fits MAX_CELLS, else the coarsest.
        let mut ov = band.overview(count as usize - 1)?;

        for i in 0..count as usize {
            let candidate = band.overview(i)?;
            let (w, h) = candidate.size();

            if w * h <= MAX_CELLS {
                ov = candidate;

                break;
            }
        }

        let (ov_width, ov_height) = ov.size();
        let nodata = band.no_data_value();

        // Too large still (a world source whose overviews stop at z8): read it in
        // strips and OR k×k overview pixels into one cell, so memory stays bounded.
        let k = ((ov_width * ov_height) as f64 / MAX_CELLS as f64)
            .sqrt()
            .ceil()
            .max(1.0) as usize;
        let width = ov_width.div_ceil(k);
        let height = ov_height.div_ceil(k);
        let mut mask = vec![false; width * height];
        let rows = k * 256usize.div_ceil(k);

        for y in (0..ov_height).step_by(rows) {
            let h = rows.min(ov_height - y);

            let data = ov
                .read_as::<i32>((0, y as isize), (ov_width, h), (ov_width, h), None)?
                .into_shape_and_vec()
                .1;

            for (i, &v) in data.iter().enumerate() {
                if nodata != Some(v as f64) {
                    mask[(y + i / ov_width) / k * width + i % ov_width / k] = true;
                }
            }
        }

        let gt = ds.geo_transform()?;

        Ok(Some(Self {
            west: gt[0],
            north: gt[3],
            cell: gt[1] * ds.raster_size().0 as f64 / ov_width as f64 * k as f64,
            width,
            height,
            mask,
        }))
    }

    /// Whether any cell under the box has data. One cell of margin: an
    /// overview pixel averages its children, so a sliver of data can hide in
    /// a neighbour.
    pub fn covers(&self, (west, south, east, north): (f64, f64, f64, f64)) -> bool {
        let col = |x: f64| ((x - self.west) / self.cell).floor() as isize;
        let row = |y: f64| ((self.north - y) / self.cell).floor() as isize;

        let c0 = (col(west) - 1).max(0);
        let c1 = (col(east) + 1).min(self.width as isize - 1);
        let r0 = (row(north) - 1).max(0);
        let r1 = (row(south) + 1).min(self.height as isize - 1);

        (r0..=r1).any(|r| (c0..=c1).any(|c| self.mask[r as usize * self.width + c as usize]))
    }
}
