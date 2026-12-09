//! Videos on a Mac, read with AVFoundation as the Swift core does (`VideoFiles.swift`): the
//! synchronous APIs, each call bounded by a deadline on its own thread.

use std::ffi::c_void;
use std::path::Path;
use std::sync::mpsc;
use std::time::Duration;

use objc2::rc::Retained;
use objc2::AnyThread;
use objc2_av_foundation::{AVAssetImageGenerator, AVMediaTypeVideo, AVURLAsset};
use objc2_core_foundation::{CGPoint, CGRect, CGSize};
use objc2_core_graphics::{CGBitmapContextCreate, CGColorSpace, CGContext, CGImage, CGImageAlphaInfo};
use objc2_core_media::{kCMTimeZero, CMTime};
use objc2_foundation::{NSString, NSURL};

/// Quality of the JPEG frames; what the ffmpeg path's `-q:v 4` comes to.
const JPEG_QUALITY: u8 = 85;

/// The timescale of asked times, as Swift's `CMTime(seconds:preferredTimescale: 600)`.
const TIMESCALE: i32 = 600;

/// Runs `work` on its own thread and gives its result, or none after `limit`: the thread is left
/// to end on its own, as Swift goes on at the deadline when AVFoundation ignores cancellation.
pub(crate) fn bounded<T: Send + 'static>(limit: Duration, work: impl FnOnce() -> Option<T> + Send + 'static) -> Option<T> {
    let (sender, received) = mpsc::channel();
    std::thread::spawn(move || {
        // A thread of our own has no autorelease pool: without one, AVFoundation's autoreleased objects leak.
        let _ = sender.send(objc2::rc::autoreleasepool(|_| work()));
    });
    received.recv_timeout(limit).ok().flatten()
}

fn asset(path: &Path) -> Option<Retained<AVURLAsset>> {
    let url = NSURL::fileURLWithPath(&NSString::from_str(path.to_str()?));
    // SAFETY: a plain `initWithURL:options:` with no options.
    Some(unsafe { AVURLAsset::initWithURL_options(AVURLAsset::alloc(), &url, None) })
}

/// A generator that returns the frame at the asked time, not the keyframe before it (the default
/// tolerance is infinite, which on a screen recording's long GOP is the first frame).
fn exact_generator(asset: &AVURLAsset, side: u32) -> Retained<AVAssetImageGenerator> {
    // SAFETY: setters on a generator this call owns.
    unsafe {
        let generator = AVAssetImageGenerator::initWithAsset(AVAssetImageGenerator::alloc(), asset);
        generator.setAppliesPreferredTrackTransform(true);
        generator.setMaximumSize(CGSize::new(side as f64, side as f64));
        generator.setRequestedTimeToleranceBefore(kCMTimeZero);
        generator.setRequestedTimeToleranceAfter(kCMTimeZero);
        generator
    }
}

/// The upright size and the length in seconds of a playable video; none otherwise.
pub(crate) fn size_and_duration(path: &Path) -> Option<((f64, f64), f64)> {
    let asset = asset(path)?;
    // SAFETY: reads on an asset this call owns; `tracksWithMediaType:` blocks until the tracks load.
    #[allow(deprecated)]
    unsafe {
        if !asset.isPlayable() {
            return None;
        }
        let track = asset.tracksWithMediaType(AVMediaTypeVideo?).firstObject()?;
        let (natural, transform) = (track.naturalSize(), track.preferredTransform());
        // `CGSize.applying(transform)`, then absolute and rounded as Swift does.
        let width = (transform.a * natural.width + transform.c * natural.height).abs().round();
        let height = (transform.b * natural.width + transform.d * natural.height).abs().round();
        Some(((width, height), asset.duration().seconds()))
    }
}

/// The length in seconds of the video.
pub(crate) fn duration(path: &Path) -> Option<f64> {
    // SAFETY: a read on an asset this call owns.
    Some(unsafe { asset(path)?.duration().seconds() }).filter(|seconds| seconds.is_finite())
}

/// The frame at `second` exactly, as a JPEG at most `side` on its longer side.
pub(crate) fn frame(path: &Path, second: f64, side: u32) -> Option<Vec<u8>> {
    let asset = asset(path)?;
    let generator = exact_generator(&asset, side);
    // SAFETY: a null `actualTime` is allowed; the synchronous copy blocks until the frame decodes.
    #[allow(deprecated)]
    let image = unsafe { generator.copyCGImageAtTime_actualTime_error(CMTime::with_seconds(second, TIMESCALE), std::ptr::null_mut()) }.ok()?;
    jpeg(&image)
}

/// `image` as a JPEG: drawn into an RGBA bitmap, whose pixels the `image` crate encodes.
fn jpeg(image: &CGImage) -> Option<Vec<u8>> {
    let (width, height) = (CGImage::width(Some(image)), CGImage::height(Some(image)));
    let mut pixels = vec![0u8; width * height * 4];
    let space = CGColorSpace::new_device_rgb()?;
    // SAFETY: `pixels` outlives the context and is `width * height * 4` bytes, as the call says.
    let context = unsafe { CGBitmapContextCreate(pixels.as_mut_ptr() as *mut c_void, width, height, 8, width * 4, Some(&space), CGImageAlphaInfo::PremultipliedLast.0) }?;
    CGContext::draw_image(Some(&context), CGRect::new(CGPoint::ZERO, CGSize::new(width as f64, height as f64)), Some(image));
    drop(context);
    let rgb: Vec<u8> = pixels.chunks_exact(4).flat_map(|pixel| [pixel[0], pixel[1], pixel[2]]).collect();
    let mut jpeg = Vec::new();
    image::codecs::jpeg::JpegEncoder::new_with_quality(&mut jpeg, JPEG_QUALITY).encode(&rgb, width as u32, height as u32, image::ExtendedColorType::Rgb8).ok()?;
    Some(jpeg)
}
