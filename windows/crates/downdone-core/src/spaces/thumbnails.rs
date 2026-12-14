use crate::spaces::limits::SPACE_LIMITS;
use image::codecs::jpeg::JpegEncoder;
use image::ImageReader;
use sha2::{Digest, Sha256};
use std::io::Cursor;
use std::path::Path;
use thiserror::Error;

#[derive(Debug, Error)]
pub enum SharedSpaceThumbnailError {
    #[error("unable to read image: {0}")]
    Io(#[from] std::io::Error),
    #[error("unable to decode image: {0}")]
    Decode(String),
    #[error("thumbnail ({0} bytes) exceeds limit ({1} bytes)")]
    ExceedsMaxBytes(usize, usize),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SharedSpaceThumbnailResult {
    pub jpeg_bytes: Vec<u8>,
    pub width: u32,
    pub height: u32,
    pub sha256_hex: String,
}

const QUALITY_LADDER: [u8; 5] = [82, 70, 55, 40, 28];

pub fn generate_stripped_thumbnail_from_path(
    path: &Path,
    max_side_px: u32,
    max_bytes: usize,
) -> Result<SharedSpaceThumbnailResult, SharedSpaceThumbnailError> {
    let raw = std::fs::read(path)?;
    generate_stripped_thumbnail_from_bytes(&raw, max_side_px, max_bytes)
}

pub fn generate_stripped_thumbnail_from_bytes(
    raw: &[u8],
    max_side_px: u32,
    max_bytes: usize,
) -> Result<SharedSpaceThumbnailResult, SharedSpaceThumbnailError> {
    let reader = ImageReader::new(Cursor::new(raw))
        .with_guessed_format()
        .map_err(|e| SharedSpaceThumbnailError::Decode(e.to_string()))?;
    let decoded = reader
        .decode()
        .map_err(|e| SharedSpaceThumbnailError::Decode(e.to_string()))?;

    let clamped_side = max_side_px.clamp(16, SPACE_LIMITS.max_thumbnail_side_px);
    let clamped_max_bytes = max_bytes.clamp(1_024, SPACE_LIMITS.max_thumbnail_bytes);
    let mut side_steps = vec![
        clamped_side,
        clamped_side.min(224),
        clamped_side.min(160),
        clamped_side.min(96),
    ];
    side_steps.sort_unstable_by(|a, b| b.cmp(a));
    side_steps.dedup();

    let mut last_size = 0usize;
    for side in side_steps {
        let thumb = decoded.thumbnail(side, side);
        let rgb = thumb.to_rgb8();
        let (width, height) = (rgb.width(), rgb.height());

        for quality in QUALITY_LADDER {
            let mut out = Vec::new();
            let mut encoder = JpegEncoder::new_with_quality(&mut out, quality);
            encoder
                .encode(&rgb, width, height, image::ExtendedColorType::Rgb8)
                .map_err(|e| SharedSpaceThumbnailError::Decode(e.to_string()))?;

            last_size = out.len();
            if out.len() <= clamped_max_bytes {
                let mut hasher = Sha256::new();
                hasher.update(&out);
                let sha256_hex = hex::encode(hasher.finalize());
                return Ok(SharedSpaceThumbnailResult {
                    jpeg_bytes: out,
                    width,
                    height,
                    sha256_hex,
                });
            }
        }
    }

    Err(SharedSpaceThumbnailError::ExceedsMaxBytes(
        last_size,
        clamped_max_bytes,
    ))
}

mod hex {
    pub fn encode(bytes: impl AsRef<[u8]>) -> String {
        bytes
            .as_ref()
            .iter()
            .map(|b| format!("{:02x}", b))
            .collect()
    }
}
