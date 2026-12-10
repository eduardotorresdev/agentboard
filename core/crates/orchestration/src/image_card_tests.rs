use super::*;
use image::{DynamicImage, ImageFormat, RgbImage};

fn encoded(width: u32, height: u32, format: ImageFormat) -> Vec<u8> {
    let mut out = std::io::Cursor::new(Vec::new());
    DynamicImage::ImageRgb8(RgbImage::from_pixel(width, height, image::Rgb([200, 30, 30]))).write_to(&mut out, format).unwrap();
    out.into_inner()
}

/// A JPEG with an EXIF APP1 segment holding only `orientation`.
fn jpeg_with_orientation(width: u32, height: u32, orientation: u8) -> Vec<u8> {
    let jpeg = encoded(width, height, ImageFormat::Jpeg);
    let mut exif = b"Exif\0\0II*\0\x08\0\0\0\x01\0\x12\x01\x03\0\x01\0\0\0".to_vec();
    exif.extend([orientation, 0, 0, 0, 0, 0, 0, 0]);
    let mut out = jpeg[..2].to_vec();
    out.extend([0xFF, 0xE1]);
    out.extend(((exif.len() + 2) as u16).to_be_bytes());
    out.extend(exif);
    out.extend(&jpeg[2..]);
    out
}

#[test]
fn header_reads_every_format() {
    for format in [ImageFormat::Gif, ImageFormat::WebP, ImageFormat::Bmp, ImageFormat::Tiff] {
        let (size, _) = ImageFiles::header(&encoded(40, 20, format)).unwrap_or_else(|| panic!("{format:?}"));
        assert_eq!((size.width, size.height), (40.0, 20.0), "{format:?}");
    }
}

#[test]
fn large_pictures_of_other_formats_are_scaled_for_reading_and_previews() {
    let dir = std::env::temp_dir().join(format!("image-card-test-{}", std::process::id()));
    for (format, extension) in [(ImageFormat::Bmp, "bmp"), (ImageFormat::Tiff, "tiff"), (ImageFormat::Gif, "gif"), (ImageFormat::WebP, "webp")] {
        let stored = ImageFiles::store(&encoded(1700, 20, format), &dir).unwrap();
        assert!(stored.file.ends_with(extension));
        let (data, mime_type) = ImageFiles::reading(&stored.file, &dir).unwrap();
        assert_eq!(mime_type, "image/png");
        assert_eq!(image::load_from_memory(&data).unwrap().width(), ImageFiles::READ_SIDE);
        assert!(ImageFiles::preview(&stored.file, &dir).is_some());
    }
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn exif_orientation_swaps_size_and_turns_pixels() {
    let data = jpeg_with_orientation(40, 20, 6);
    let (size, _) = ImageFiles::header(&data).unwrap();
    assert_eq!((size.width, size.height), (20.0, 40.0));
    let upright = ImageFiles::decode(&data).unwrap();
    assert_eq!((upright.width(), upright.height()), (20, 40));
    let (size, _) = ImageFiles::header(&jpeg_with_orientation(40, 20, 1)).unwrap();
    assert_eq!((size.width, size.height), (40.0, 20.0));
}
