//! Geometry shared by every platform adapter.
//!
//! Two coordinate spaces cross the engine boundary:
//!
//! * **Capture pixels** ([`PixelRect`]): integer rectangles in the delivered
//!   image, top-left origin. Damage (changed regions) always stays in this space.
//! * **Window points** ([`PointRect`]): logical points relative to the selected
//!   window's top-left corner. Element geometry and overlay positions use this space.
//!
//! [`ObservationTransform`] connects the two for one geometry revision. It also
//! records the window origin in global logical points (top-left origin, may be
//! negative on multi-display setups) so an adapter can position overlays.
//! Converting global points to a platform's native screen coordinates stays in
//! the adapter.

use std::fmt;

/// Largest accepted image or rectangle dimension in pixels.
pub const MAX_DIMENSION: u32 = 1 << 16;
/// Largest accepted absolute pixel coordinate.
pub const MAX_COORDINATE: i32 = 1 << 24;
/// Largest accepted logical window dimension in points.
pub const MAX_WINDOW_POINTS: f64 = 1_000_000.0;
/// Largest accepted absolute global coordinate in points.
pub const MAX_GLOBAL_POINTS: f64 = 10_000_000.0;

/// Reasons geometry input was rejected.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum GeometryError {
    /// A width or height is zero where content is required, or exceeds [`MAX_DIMENSION`].
    InvalidDimension,
    /// An origin coordinate exceeds [`MAX_COORDINATE`] or [`MAX_GLOBAL_POINTS`].
    InvalidCoordinate,
    /// A floating-point value is NaN or infinite.
    NonFinite,
    /// The content rectangle does not lie inside the image.
    ContentOutsideImage,
    /// A point or rectangle falls outside the mapped content.
    OutOfRange,
}

impl fmt::Display for GeometryError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let text = match self {
            Self::InvalidDimension => "invalid dimension",
            Self::InvalidCoordinate => "coordinate out of bounds",
            Self::NonFinite => "non-finite value",
            Self::ContentOutsideImage => "content rectangle outside image",
            Self::OutOfRange => "outside mapped content",
        };
        f.write_str(text)
    }
}

impl std::error::Error for GeometryError {}

/// An integer rectangle in capture pixels with a top-left origin.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub struct PixelRect {
    pub x: i32,
    pub y: i32,
    pub width: u32,
    pub height: u32,
}

impl PixelRect {
    #[must_use]
    pub const fn new(x: i32, y: i32, width: u32, height: u32) -> Self {
        Self {
            x,
            y,
            width,
            height,
        }
    }

    /// Checks coordinate and dimension bounds. Empty rectangles are valid.
    ///
    /// # Errors
    ///
    /// [`GeometryError::InvalidDimension`] if a dimension exceeds
    /// [`MAX_DIMENSION`], [`GeometryError::InvalidCoordinate`] if the origin
    /// exceeds [`MAX_COORDINATE`].
    pub fn validate(&self) -> Result<(), GeometryError> {
        if self.width > MAX_DIMENSION || self.height > MAX_DIMENSION {
            return Err(GeometryError::InvalidDimension);
        }
        if self.x.unsigned_abs() > MAX_COORDINATE as u32
            || self.y.unsigned_abs() > MAX_COORDINATE as u32
        {
            return Err(GeometryError::InvalidCoordinate);
        }
        Ok(())
    }

    #[must_use]
    pub const fn is_empty(&self) -> bool {
        self.width == 0 || self.height == 0
    }

    #[must_use]
    pub const fn left(&self) -> i64 {
        self.x as i64
    }

    #[must_use]
    pub const fn top(&self) -> i64 {
        self.y as i64
    }

    #[must_use]
    pub const fn right(&self) -> i64 {
        self.x as i64 + self.width as i64
    }

    #[must_use]
    pub const fn bottom(&self) -> i64 {
        self.y as i64 + self.height as i64
    }

    #[must_use]
    pub const fn area(&self) -> u64 {
        self.width as u64 * self.height as u64
    }

    /// The overlapping part of two rectangles, or `None` if they do not overlap.
    #[must_use]
    pub fn intersection(&self, other: &Self) -> Option<Self> {
        let left = self.left().max(other.left());
        let top = self.top().max(other.top());
        let right = self.right().min(other.right());
        let bottom = self.bottom().min(other.bottom());
        if right <= left || bottom <= top {
            return None;
        }
        Self::from_edges(left, top, right, bottom)
    }

    /// The smallest rectangle containing both inputs. Empty inputs are ignored.
    #[must_use]
    pub fn bounding_union(&self, other: &Self) -> Self {
        if self.is_empty() {
            return *other;
        }
        if other.is_empty() {
            return *self;
        }
        let left = self.left().min(other.left());
        let top = self.top().min(other.top());
        let right = self.right().max(other.right());
        let bottom = self.bottom().max(other.bottom());
        // Both inputs are bounded by MAX_COORDINATE and MAX_DIMENSION, so the
        // union always fits; saturate defensively instead of wrapping.
        Self::from_edges(left, top, right, bottom).unwrap_or(*self)
    }

    #[must_use]
    pub fn overlaps(&self, other: &Self) -> bool {
        self.intersection(other).is_some()
    }

    #[must_use]
    pub fn contains(&self, other: &Self) -> bool {
        other.is_empty()
            || (other.left() >= self.left()
                && other.top() >= self.top()
                && other.right() <= self.right()
                && other.bottom() <= self.bottom())
    }

    fn from_edges(left: i64, top: i64, right: i64, bottom: i64) -> Option<Self> {
        let x = i32::try_from(left).ok()?;
        let y = i32::try_from(top).ok()?;
        let width = u32::try_from(right - left).ok()?;
        let height = u32::try_from(bottom - top).ok()?;
        Some(Self::new(x, y, width, height))
    }

    /// The edges as floating-point pixel coordinates: left, top, right, bottom.
    /// Exact, because every edge is far inside `f64`'s 53-bit mantissa.
    fn float_edges(&self) -> (f64, f64, f64, f64) {
        let left = f64::from(self.x);
        let top = f64::from(self.y);
        (
            left,
            top,
            left + f64::from(self.width),
            top + f64::from(self.height),
        )
    }
}

/// Exact area covered by the union of `rects`, counting overlaps once.
///
/// Uses coordinate compression. Intended for the small, bounded sets the
/// engine works with (at most a few dozen rectangles).
#[must_use]
pub fn union_area(rects: &[PixelRect]) -> u64 {
    let rects: Vec<&PixelRect> = rects.iter().filter(|r| !r.is_empty()).collect();
    match rects.len() {
        0 => return 0,
        1 => return rects[0].area(),
        _ => {}
    }
    let mut xs: Vec<i64> = rects.iter().flat_map(|r| [r.left(), r.right()]).collect();
    xs.sort_unstable();
    xs.dedup();
    let mut total = 0u64;
    let mut spans: Vec<(i64, i64)> = Vec::with_capacity(rects.len());
    for pair in xs.windows(2) {
        let (x0, x1) = (pair[0], pair[1]);
        spans.clear();
        spans.extend(
            rects
                .iter()
                .filter(|r| r.left() <= x0 && r.right() >= x1)
                .map(|r| (r.top(), r.bottom())),
        );
        if spans.is_empty() {
            continue;
        }
        spans.sort_unstable();
        let mut covered = 0i64;
        let (mut start, mut end) = spans[0];
        for &(top, bottom) in &spans[1..] {
            if top > end {
                covered += end - start;
                start = top;
                end = bottom;
            } else {
                end = end.max(bottom);
            }
        }
        covered += end - start;
        // Both are non-negative: `xs` is sorted and every span has top <= bottom.
        total += (x1 - x0).unsigned_abs() * covered.unsigned_abs();
    }
    total
}

/// A rectangle in logical points.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct PointRect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl PointRect {
    #[must_use]
    pub const fn new(x: f64, y: f64, width: f64, height: f64) -> Self {
        Self {
            x,
            y,
            width,
            height,
        }
    }
}

/// The mapping between one delivered image and the selected window for a
/// single geometry revision.
///
/// `content` is where the window content appears inside the image, in image
/// pixels. It captures crop offsets, letterboxing, downscaling and backing
/// scale in one place: points per pixel are derived from `content` and the
/// window's logical size.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct ObservationTransform {
    pub image_width: u32,
    pub image_height: u32,
    pub content: PixelRect,
    pub window_width: f64,
    pub window_height: f64,
    pub window_origin_x: f64,
    pub window_origin_y: f64,
}

impl ObservationTransform {
    /// Validates ranges before any arithmetic depends on them.
    ///
    /// # Errors
    ///
    /// The [`GeometryError`] for the first out-of-range dimension, coordinate
    /// or non-finite value, or [`GeometryError::ContentOutsideImage`].
    pub fn validate(&self) -> Result<(), GeometryError> {
        if self.image_width == 0
            || self.image_height == 0
            || self.image_width > MAX_DIMENSION
            || self.image_height > MAX_DIMENSION
        {
            return Err(GeometryError::InvalidDimension);
        }
        self.content.validate()?;
        if self.content.is_empty() {
            return Err(GeometryError::InvalidDimension);
        }
        let image = PixelRect::new(0, 0, self.image_width, self.image_height);
        if !image.contains(&self.content) {
            return Err(GeometryError::ContentOutsideImage);
        }
        for value in [
            self.window_width,
            self.window_height,
            self.window_origin_x,
            self.window_origin_y,
        ] {
            if !value.is_finite() {
                return Err(GeometryError::NonFinite);
            }
        }
        if self.window_width <= 0.0
            || self.window_height <= 0.0
            || self.window_width > MAX_WINDOW_POINTS
            || self.window_height > MAX_WINDOW_POINTS
        {
            return Err(GeometryError::InvalidDimension);
        }
        if self.window_origin_x.abs() > MAX_GLOBAL_POINTS
            || self.window_origin_y.abs() > MAX_GLOBAL_POINTS
        {
            return Err(GeometryError::InvalidCoordinate);
        }
        Ok(())
    }

    /// Image pixels per window point, horizontally and vertically.
    #[must_use]
    pub fn pixels_per_point(&self) -> (f64, f64) {
        (
            f64::from(self.content.width) / self.window_width,
            f64::from(self.content.height) / self.window_height,
        )
    }

    /// Area in image pixels that corresponds to `points_squared` logical square points.
    #[must_use]
    #[expect(
        clippy::cast_possible_truncation,
        clippy::cast_sign_loss,
        reason = "a finite, positive area; the cast saturates"
    )]
    pub fn points_squared_to_pixels(&self, points_squared: f64) -> u64 {
        let (sx, sy) = self.pixels_per_point();
        let pixels = points_squared * sx * sy;
        if pixels.is_finite() && pixels > 0.0 {
            pixels.round() as u64
        } else {
            0
        }
    }

    /// Maps an image pixel position to window points. Rejects positions
    /// outside the content rectangle (for example letterbox bars).
    ///
    /// # Errors
    ///
    /// [`GeometryError::NonFinite`] or [`GeometryError::OutOfRange`].
    pub fn image_to_window(&self, px: f64, py: f64) -> Result<(f64, f64), GeometryError> {
        if !px.is_finite() || !py.is_finite() {
            return Err(GeometryError::NonFinite);
        }
        let (left, top, right, bottom) = self.content.float_edges();
        if px < left || px > right || py < top || py > bottom {
            return Err(GeometryError::OutOfRange);
        }
        let (sx, sy) = self.pixels_per_point();
        Ok(((px - left) / sx, (py - top) / sy))
    }

    /// Maps a window point to image pixels. Rejects points outside the window.
    ///
    /// # Errors
    ///
    /// [`GeometryError::NonFinite`] or [`GeometryError::OutOfRange`].
    pub fn window_to_image(&self, x: f64, y: f64) -> Result<(f64, f64), GeometryError> {
        if !x.is_finite() || !y.is_finite() {
            return Err(GeometryError::NonFinite);
        }
        if x < 0.0 || y < 0.0 || x > self.window_width || y > self.window_height {
            return Err(GeometryError::OutOfRange);
        }
        let (sx, sy) = self.pixels_per_point();
        let (left, top, _, _) = self.content.float_edges();
        Ok((left + x * sx, top + y * sy))
    }

    /// Maps a window point to global logical points (top-left origin).
    ///
    /// # Errors
    ///
    /// [`GeometryError::NonFinite`] for a NaN or infinite input.
    pub fn window_to_global(&self, x: f64, y: f64) -> Result<(f64, f64), GeometryError> {
        if !x.is_finite() || !y.is_finite() {
            return Err(GeometryError::NonFinite);
        }
        Ok((self.window_origin_x + x, self.window_origin_y + y))
    }

    /// Maps a normalized position in the delivered image (0...1 on both axes,
    /// as a model might report it) to window points.
    ///
    /// # Errors
    ///
    /// [`GeometryError::NonFinite`] or [`GeometryError::OutOfRange`].
    pub fn normalized_to_window(&self, nx: f64, ny: f64) -> Result<(f64, f64), GeometryError> {
        if !nx.is_finite() || !ny.is_finite() {
            return Err(GeometryError::NonFinite);
        }
        if !(0.0..=1.0).contains(&nx) || !(0.0..=1.0).contains(&ny) {
            return Err(GeometryError::OutOfRange);
        }
        self.image_to_window(
            nx * f64::from(self.image_width),
            ny * f64::from(self.image_height),
        )
    }

    /// Maps a pixel rectangle to window points after clipping it to the
    /// content rectangle.
    ///
    /// # Errors
    ///
    /// The [`PixelRect::validate`] error, or [`GeometryError::OutOfRange`] if
    /// nothing remains after clipping.
    pub fn pixel_rect_to_window(&self, rect: &PixelRect) -> Result<PointRect, GeometryError> {
        rect.validate()?;
        let clipped = rect
            .intersection(&self.content)
            .ok_or(GeometryError::OutOfRange)?;
        let (left, top, right, bottom) = clipped.float_edges();
        let (x0, y0) = self.image_to_window(left, top)?;
        let (x1, y1) = self.image_to_window(right, bottom)?;
        Ok(PointRect::new(x0, y0, x1 - x0, y1 - y0))
    }
}

/// Recommended capture size for a window: backing-scale pixels, limited so the
/// long edge does not exceed `max_long_edge`, aspect ratio preserved and never
/// upscaled beyond the window's native pixel size.
///
/// # Errors
///
/// [`GeometryError::NonFinite`] for a NaN or infinite input, and
/// [`GeometryError::InvalidDimension`] for an out-of-range size, scale or limit.
#[expect(
    clippy::cast_possible_truncation,
    clippy::cast_sign_loss,
    reason = "the result is whole numbers in 1..=MAX_DIMENSION"
)]
pub fn recommended_capture_size(
    window_width: f64,
    window_height: f64,
    scale: f64,
    max_long_edge: u32,
) -> Result<(u32, u32), GeometryError> {
    for value in [window_width, window_height, scale] {
        if !value.is_finite() {
            return Err(GeometryError::NonFinite);
        }
    }
    if window_width <= 0.0
        || window_height <= 0.0
        || window_width > MAX_WINDOW_POINTS
        || window_height > MAX_WINDOW_POINTS
        || scale <= 0.0
        || scale > 16.0
        || max_long_edge == 0
        || max_long_edge > MAX_DIMENSION
    {
        return Err(GeometryError::InvalidDimension);
    }
    let native_w = window_width * scale;
    let native_h = window_height * scale;
    let long_edge = native_w.max(native_h);
    let factor = (f64::from(max_long_edge) / long_edge).min(1.0);
    let width = (native_w * factor).round().max(1.0);
    let height = (native_h * factor).round().max(1.0);
    if width > f64::from(MAX_DIMENSION) || height > f64::from(MAX_DIMENSION) {
        return Err(GeometryError::InvalidDimension);
    }
    Ok((width as u32, height as u32))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn retina_transform() -> ObservationTransform {
        ObservationTransform {
            image_width: 1600,
            image_height: 1000,
            content: PixelRect::new(0, 0, 1600, 1000),
            window_width: 800.0,
            window_height: 500.0,
            window_origin_x: -1440.0,
            window_origin_y: 120.0,
        }
    }

    #[test]
    fn intersection_and_union_bounds() {
        let a = PixelRect::new(0, 0, 10, 10);
        let b = PixelRect::new(5, 5, 10, 10);
        assert_eq!(a.intersection(&b), Some(PixelRect::new(5, 5, 5, 5)));
        assert_eq!(a.bounding_union(&b), PixelRect::new(0, 0, 15, 15));
        let c = PixelRect::new(10, 0, 5, 5);
        assert_eq!(a.intersection(&c), None, "touching edges do not overlap");
    }

    #[test]
    fn validate_rejects_out_of_range_values() {
        assert!(
            PixelRect::new(0, 0, MAX_DIMENSION + 1, 1)
                .validate()
                .is_err()
        );
        assert!(PixelRect::new(i32::MIN, 0, 1, 1).validate().is_err());
        assert!(PixelRect::new(-MAX_COORDINATE, 0, 1, 1).validate().is_ok());
    }

    #[test]
    fn union_area_counts_overlap_once() {
        let rects = [
            PixelRect::new(0, 0, 10, 10),
            PixelRect::new(5, 5, 10, 10),
            PixelRect::new(100, 100, 0, 50),
        ];
        assert_eq!(union_area(&rects), 100 + 100 - 25);
        assert_eq!(union_area(&[]), 0);
    }

    #[test]
    fn retina_round_trip_with_negative_origin() {
        let t = retina_transform();
        t.validate().unwrap();
        let (x, y) = t.image_to_window(400.0, 200.0).unwrap();
        assert_eq!((x, y), (200.0, 100.0));
        let (px, py) = t.window_to_image(x, y).unwrap();
        assert_eq!((px, py), (400.0, 200.0));
        assert_eq!(t.window_to_global(x, y).unwrap(), (-1240.0, 220.0));
    }

    #[test]
    fn letterboxed_and_fractional_scale() {
        // 1.5x backing scale, downscaled and letterboxed by 40 px top/bottom.
        let t = ObservationTransform {
            image_width: 1200,
            image_height: 800,
            content: PixelRect::new(0, 40, 1200, 720),
            window_width: 1000.0,
            window_height: 600.0,
            window_origin_x: 0.0,
            window_origin_y: 0.0,
        };
        t.validate().unwrap();
        assert_eq!(t.pixels_per_point(), (1.2, 1.2));
        assert_eq!(t.image_to_window(0.0, 20.0), Err(GeometryError::OutOfRange));
        let r = t
            .pixel_rect_to_window(&PixelRect::new(120, 0, 120, 160))
            .unwrap();
        assert!((r.x - 100.0).abs() < 1e-9);
        assert!((r.y - 0.0).abs() < 1e-9);
        assert!((r.width - 100.0).abs() < 1e-9);
        assert!((r.height - 100.0).abs() < 1e-9, "clipped by the letterbox");
        let (nx, ny) = t.normalized_to_window(0.5, 0.5).unwrap();
        assert!((nx - 500.0).abs() < 1e-9 && (ny - 300.0).abs() < 1e-9);
        assert!(t.normalized_to_window(1.01, 0.5).is_err());
        assert!(t.normalized_to_window(f64::NAN, 0.5).is_err());
    }

    #[test]
    fn transform_validation() {
        let mut t = retina_transform();
        t.content = PixelRect::new(10, 0, 1600, 1000);
        assert_eq!(t.validate(), Err(GeometryError::ContentOutsideImage));
        let mut t = retina_transform();
        t.window_width = f64::INFINITY;
        assert_eq!(t.validate(), Err(GeometryError::NonFinite));
        let mut t = retina_transform();
        t.window_height = 0.0;
        assert_eq!(t.validate(), Err(GeometryError::InvalidDimension));
    }

    #[test]
    fn capture_size_preserves_aspect_and_never_upscales() {
        assert_eq!(
            recommended_capture_size(1440.0, 900.0, 2.0, 1600),
            Ok((1600, 1000))
        );
        assert_eq!(
            recommended_capture_size(400.0, 300.0, 2.0, 1600),
            Ok((800, 600))
        );
        assert_eq!(
            recommended_capture_size(500.0, 2000.0, 1.0, 1600),
            Ok((400, 1600))
        );
        assert!(recommended_capture_size(0.0, 10.0, 2.0, 1600).is_err());
        assert!(recommended_capture_size(10.0, 10.0, f64::NAN, 1600).is_err());
    }
}
