use super::model::*;
use crate::engine::error::CommandError;
use image::{ImageEncoder, Rgba, RgbaImage};
/// A JPEG whose longer side is at most `side`, in the picture's own shape and never enlarged, as the Mac's
/// `AnnotateFrames.scaled` makes it. (`imageops::thumbnail` resizes to exactly the size given, which made every
/// frame a square.)
pub fn jpeg(image: &RgbaImage, side: u32) -> Vec<u8> {
    let (width, height) = image.dimensions();
    let longest = width.max(height).max(1);
    let image = if longest > side {
        let scale = f64::from(side) / f64::from(longest);
        let fit = |value: u32| ((f64::from(value) * scale).round() as u32).max(1);
        image::imageops::thumbnail(image, fit(width), fit(height))
    } else {
        image.clone()
    };
    let rgb = image::DynamicImage::ImageRgba8(image).to_rgb8();
    let mut out = vec![];
    let _ = image::codecs::jpeg::JpegEncoder::new_with_quality(&mut out, 80).write_image(
        rgb.as_raw(),
        rgb.width(),
        rgb.height(),
        image::ExtendedColorType::Rgb8,
    );
    out
}
pub fn decode(bytes: &[u8]) -> Result<RgbaImage, CommandError> {
    image::load_from_memory(bytes)
        .map(|i| i.to_rgba8())
        .map_err(|_| CommandError::invalid("The annotation picture could not be read."))
}
pub fn signature(image: &RgbaImage) -> Vec<u8> {
    image::DynamicImage::ImageRgba8(image::imageops::resize(
        image,
        16,
        9,
        image::imageops::FilterType::Triangle,
    ))
    .to_luma8()
    .into_raw()
}
pub fn contact_sheet(frames: &[super::Frame]) -> Result<Option<Vec<u8>>, CommandError> {
    if frames.is_empty() {
        return Ok(None);
    }
    let images = frames
        .iter()
        .map(|f| decode(&f.jpeg))
        .collect::<Result<Vec<_>, _>>()?;
    let columns = if images.len() == 1 {
        1
    } else if images.len() <= 4 {
        2
    } else {
        3
    };
    let rows = images.len().div_ceil(columns);
    let cell = 720u32;
    let height = images
        .iter()
        .map(|i| cell * i.height() / i.width().max(1))
        .max()
        .unwrap_or(450);
    let mut sheet = RgbaImage::from_pixel(
        columns as u32 * (cell + 16) + 16,
        rows as u32 * (height + 50) + 16,
        Rgba([255, 255, 255, 255]),
    );
    const DIGITS: [[u8; 5]; 11] = [
        [7, 5, 5, 5, 7],
        [2, 6, 2, 2, 7],
        [7, 1, 7, 4, 7],
        [7, 1, 7, 1, 7],
        [5, 5, 7, 1, 1],
        [7, 4, 7, 1, 7],
        [7, 4, 7, 5, 7],
        [7, 1, 1, 1, 1],
        [7, 5, 7, 5, 7],
        [7, 5, 7, 1, 7],
        [0, 2, 0, 2, 0],
    ];
    for (index, (image, frame)) in images.iter().zip(frames).enumerate() {
        let x = 16 + index as u32 % columns as u32 * (cell + 16);
        let y = 16 + index as u32 / columns as u32 * (height + 50);
        let label = format!("{}  {}", index + 1, super::model::clock(frame.time));
        for (n, c) in label.chars().enumerate() {
            let glyph = if c == ':' {
                Some(10)
            } else {
                c.to_digit(10).map(|d| d as usize)
            };
            if let Some(glyph) = glyph {
                for (row, bits) in DIGITS[glyph].iter().enumerate() {
                    for col in 0..3 {
                        if bits & (1 << (2 - col)) != 0 {
                            for dy in 0..3 {
                                for dx in 0..3 {
                                    sheet.put_pixel(
                                        x + n as u32 * 13 + col * 3 + dx,
                                        y + row as u32 * 3 + dy,
                                        Rgba([35, 35, 35, 255]),
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }
        let fitted = image::imageops::thumbnail(image, cell, height);
        image::imageops::overlay(&mut sheet, &fitted, x as i64, (y + 34) as i64);
    }
    let mut out = vec![];
    image::codecs::png::PngEncoder::new(&mut out)
        .write_image(
            sheet.as_raw(),
            sheet.width(),
            sheet.height(),
            image::ExtendedColorType::Rgba8,
        )
        .map_err(|_| CommandError::invalid("Could not copy frames."))?;
    Ok(Some(out))
}
pub fn composite(image: &mut RgbaImage, strokes: &[Stroke], color: [u8; 3], display_width: f64) {
    let width = (5. * image.width() as f64 / display_width).max(2.);
    for (radius, c) in [
        (width / 2. + 1., Rgba([0, 0, 0, 90])),
        (width / 2., Rgba([color[0], color[1], color[2], 255])),
    ] {
        for stroke in strokes {
            for (i, p) in stroke.points.iter().enumerate() {
                let a = if i == 0 { p } else { &stroke.points[i - 1] };
                let ax = a.x * image.width() as f64;
                let ay = a.y * image.height() as f64;
                let bx = p.x * image.width() as f64;
                let by = p.y * image.height() as f64;
                let steps = ((bx - ax).hypot(by - ay)).ceil().max(1.) as usize;
                for n in 0..=steps {
                    let x = ax + (bx - ax) * n as f64 / steps as f64;
                    let y = ay + (by - ay) * n as f64 / steps as f64;
                    for dy in -(radius.ceil() as i32)..=radius.ceil() as i32 {
                        for dx in -(radius.ceil() as i32)..=radius.ceil() as i32 {
                            let px = x as i32 + dx;
                            let py = y as i32 + dy;
                            if (dx * dx + dy * dy) as f64 <= radius * radius
                                && px >= 0
                                && py >= 0
                                && (px as u32) < image.width()
                                && (py as u32) < image.height()
                            {
                                let old = image.get_pixel(px as u32, py as u32);
                                let alpha = c[3] as f64 / 255.;
                                let old_alpha = old[3] as f64 / 255.;
                                let combined = alpha + old_alpha * (1. - alpha);
                                let mut mixed = c;
                                for k in 0..3 {
                                    mixed[k] = ((c[k] as f64 * alpha
                                        + old[k] as f64 * old_alpha * (1. - alpha))
                                        / combined.max(0.001))
                                        as u8;
                                }
                                mixed[3] = (combined * 255.).round() as u8;
                                image.put_pixel(px as u32, py as u32, mixed)
                            }
                        }
                    }
                }
            }
        }
    }
}
