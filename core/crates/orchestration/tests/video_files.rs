//! Reading a video: AVFoundation on a Mac (always there), ffmpeg elsewhere (skipped without it).

use std::path::PathBuf;

use orchestration::{ImageFiles, VideoTools};

/// A 320x240, 10 fps, one second H.264 test pattern.
fn fixture() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/clip.mp4")
}

#[test]
fn reads_size_length_and_frames() {
    let Some(tools) = VideoTools::locate("/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin") else {
        return eprintln!("no ffmpeg on this host: skipped");
    };
    #[cfg(target_os = "macos")]
    assert!(VideoTools::locate("").is_some(), "a Mac always has AVFoundation");

    let (size, seconds) = ImageFiles::video_info(&fixture(), &tools).expect("the fixture plays");
    assert_eq!((size.width, size.height), (320.0, 240.0));
    assert!((seconds - 1.0).abs() < 0.2, "{seconds}");
    assert!(ImageFiles::video_info(&PathBuf::from("/nonexistent.mp4"), &tools).is_none());

    let data = std::env::temp_dir().join(format!("abvideo-{}", std::process::id()));
    std::fs::create_dir_all(ImageFiles::folder(&data)).unwrap();
    std::fs::copy(fixture(), ImageFiles::url("clip.mp4", &data)).unwrap();

    let frames = ImageFiles::reading_video("clip.mp4", &data, &tools).expect("frames");
    assert_eq!(frames.len(), ImageFiles::READ_FRAMES);
    for ((second, jpeg), expected) in frames.iter().zip(ImageFiles::sample_times(seconds)) {
        assert!((second - expected).abs() < 0.2, "{second} vs {expected}");
        assert_eq!(&jpeg[..3], &[0xFF, 0xD8, 0xFF], "a JPEG");
        let decoded = image::load_from_memory(jpeg).unwrap();
        assert_eq!((decoded.width(), decoded.height()), (320, 240));
    }
    let (preview, blur) = ImageFiles::video_preview("clip.mp4", &data, &tools).expect("preview");
    assert_eq!(&preview[..3], &[0xFF, 0xD8, 0xFF]);
    assert!(blur.is_some());
    let _ = std::fs::remove_dir_all(&data);
}
