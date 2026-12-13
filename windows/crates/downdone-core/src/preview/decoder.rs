use super::{PreviewError, PreviewFormat, PreviewMediaKind, MAX_SOURCE_IMAGE_PIXELS};
use image::{
    codecs::jpeg::JpegEncoder, codecs::png::PngEncoder, DynamicImage, ImageDecoder, ImageEncoder,
    ImageFormat, ImageReader, Limits,
};
use std::io::Cursor;

#[derive(Debug, Clone)]
pub struct DecodedPreviewImage {
    pub encoded_data: Vec<u8>,
    pub mime_type: String,
    pub original_width: u32,
    pub original_height: u32,
    pub display_width: u32,
    pub display_height: u32,
}

pub struct EmbeddedThumbnailExtractor;

impl EmbeddedThumbnailExtractor {
    const MIN_JPEG_BYTES: usize = 1024;

    pub fn extract_jpeg(data: &[u8]) -> Option<Vec<u8>> {
        if data.len() < Self::MIN_JPEG_BYTES {
            return None;
        }
        let mut candidates: Vec<Vec<u8>> = Vec::new();
        let mut idx = 0usize;
        while idx + 3 < data.len() {
            if data[idx] == 0xFF && data[idx + 1] == 0xD8 && data[idx + 2] == 0xFF {
                if let Some(end) = find_jpeg_end(data, idx) {
                    if end - idx >= Self::MIN_JPEG_BYTES {
                        let slice = &data[idx..end];
                        if is_valid_jpeg_candidate(slice) {
                            candidates.push(slice.to_vec());
                        }
                    }
                    idx = end;
                    continue;
                }
            }
            idx += 1;
        }
        candidates.into_iter().max_by_key(|c| c.len())
    }
}

fn find_jpeg_end(bytes: &[u8], start: usize) -> Option<usize> {
    let mut i = start + 2;
    while i + 1 < bytes.len() {
        if bytes[i] == 0xFF && bytes[i + 1] == 0xD9 {
            return Some(i + 2);
        }
        i += 1;
    }
    None
}

fn is_valid_jpeg_candidate(slice: &[u8]) -> bool {
    let mut reader = ImageReader::new(Cursor::new(slice));
    reader.set_format(ImageFormat::Jpeg);
    reader.limits(safe_limits());
    let Ok(dims) = reader.into_dimensions() else {
        return false;
    };
    dims.0 >= 64
        && dims.1 >= 64
        && u64::from(dims.0).saturating_mul(u64::from(dims.1)) <= MAX_SOURCE_IMAGE_PIXELS
}

fn safe_limits() -> Limits {
    let mut limits = Limits::no_limits();
    limits.max_image_width = Some(32_768);
    limits.max_image_height = Some(32_768);
    limits.max_alloc = Some(512 * 1024 * 1024);
    limits
}

pub struct ImagePreviewDecoder;

impl ImagePreviewDecoder {
    pub async fn decode_async(
        data: Vec<u8>,
        expected: PreviewMediaKind,
        max_dimension: u32,
    ) -> Result<DecodedPreviewImage, PreviewError> {
        tokio::task::spawn_blocking(move || Self::decode(&data, expected, max_dimension))
            .await
            .map_err(|e| PreviewError::CorruptedFile(e.to_string()))?
    }

    pub fn decode(
        data: &[u8],
        expected: PreviewMediaKind,
        max_dimension: u32,
    ) -> Result<DecodedPreviewImage, PreviewError> {
        if data.is_empty() {
            return Err(PreviewError::CorruptedFile("empty image".into()));
        }
        if !PreviewFormat::is_actual_format_safe(data, expected) {
            return Err(PreviewError::CorruptedFile(
                "file does not contain a valid supported image".into(),
            ));
        }

        let sniffed = PreviewFormat::sniff(data).ok_or_else(|| {
            PreviewError::CorruptedFile("unrecognized image signature".into())
        })?;
        let image_format = match sniffed {
            PreviewFormat::Jpeg => ImageFormat::Jpeg,
            PreviewFormat::Png => ImageFormat::Png,
            PreviewFormat::Webp => ImageFormat::WebP,
            PreviewFormat::Gif => ImageFormat::Gif,
            PreviewFormat::Tiff => ImageFormat::Tiff,
            PreviewFormat::Heic | PreviewFormat::Heif => {
                return Err(PreviewError::UnsupportedFormat(
                    "HEIC/HEIF system decoder unavailable".into(),
                ));
            }
            PreviewFormat::Raw => {
                return Err(PreviewError::UnsupportedFormat(
                    "RAW image has no embedded preview".into(),
                ));
            }
            PreviewFormat::Pdf => {
                return Err(PreviewError::CorruptedFile("expected image, got PDF".into()));
            }
        };

        let orientation = parse_exif_orientation(data, sniffed).unwrap_or(1);

        let mut reader = ImageReader::new(Cursor::new(data));
        reader.set_format(image_format);
        reader.limits(safe_limits());
        let decoder = reader
            .into_decoder()
            .map_err(|e| PreviewError::CorruptedFile(e.to_string()))?;
        let (raw_w, raw_h) = decoder.dimensions();
        if raw_w == 0
            || raw_h == 0
            || raw_w > 32_768
            || raw_h > 32_768
            || u64::from(raw_w).saturating_mul(u64::from(raw_h)) > MAX_SOURCE_IMAGE_PIXELS
        {
            return Err(PreviewError::CorruptedFile(
                "image dimensions exceed safety limits".into(),
            ));
        }

        let mut img = DynamicImage::from_decoder(decoder)
            .map_err(|e| PreviewError::CorruptedFile(e.to_string()))?;

        img = apply_exif_orientation(img, orientation);
        let original_width = img.width();
        let original_height = img.height();

        let cap = max_dimension.max(64);
        if original_width > cap || original_height > cap {
            img = img.resize(cap, cap, image::imageops::FilterType::Triangle);
        }

        let display_width = img.width();
        let display_height = img.height();
        let has_alpha = img.color().has_alpha();
        let mut encoded_data = Vec::new();
        let mime_type = if has_alpha {
            let rgba = img.to_rgba8();
            let encoder = PngEncoder::new(&mut encoded_data);
            encoder
                .write_image(
                    rgba.as_raw(),
                    display_width,
                    display_height,
                    image::ExtendedColorType::Rgba8,
                )
                .map_err(|e| PreviewError::CorruptedFile(e.to_string()))?;
            "image/png".to_string()
        } else {
            let rgb = img.to_rgb8();
            let encoder = JpegEncoder::new_with_quality(&mut encoded_data, 88);
            encoder
                .write_image(
                    rgb.as_raw(),
                    display_width,
                    display_height,
                    image::ExtendedColorType::Rgb8,
                )
                .map_err(|e| PreviewError::CorruptedFile(e.to_string()))?;
            "image/jpeg".to_string()
        };

        Ok(DecodedPreviewImage {
            encoded_data,
            mime_type,
            original_width,
            original_height,
            display_width,
            display_height,
        })
    }
}

fn apply_exif_orientation(img: DynamicImage, orientation: u16) -> DynamicImage {
    match orientation {
        2 => img.fliph(),
        3 => img.rotate180(),
        4 => img.flipv(),
        5 => img.rotate90().fliph(),
        6 => img.rotate90(),
        7 => img.rotate270().fliph(),
        8 => img.rotate270(),
        _ => img,
    }
}

pub fn parse_exif_orientation(data: &[u8], format: PreviewFormat) -> Option<u16> {
    match format {
        PreviewFormat::Tiff => parse_tiff_orientation(data),
        PreviewFormat::Jpeg => {
            // Walk JPEG APP segments to find APP1 Exif\0\0
            let mut pos = 2usize;
            while pos + 4 <= data.len() {
                if data[pos] != 0xFF {
                    break;
                }
                let marker = data[pos + 1];
                if marker == 0xDA || marker == 0xD9 {
                    break;
                }
                let seg_len = u16::from_be_bytes([data[pos + 2], data[pos + 3]]) as usize;
                if seg_len < 2 || pos + 2 + seg_len > data.len() {
                    break;
                }
                if marker == 0xE1 && seg_len >= 8 && &data[pos + 4..pos + 10] == b"Exif\0\0" {
                    return parse_tiff_orientation(&data[pos + 10..pos + 2 + seg_len]);
                }
                pos += 2 + seg_len;
            }
            None
        }
        _ => None,
    }
}

fn parse_tiff_orientation(tiff: &[u8]) -> Option<u16> {
    if tiff.len() < 8 {
        return None;
    }
    let little = match &tiff[0..4] {
        [0x49, 0x49, 0x2A, 0x00] => true,
        [0x4D, 0x4D, 0x00, 0x2A] => false,
        _ => return None,
    };
    let read_u16 = |off: usize| -> Option<u16> {
        let bytes = tiff.get(off..off + 2)?;
        Some(if little {
            u16::from_le_bytes([bytes[0], bytes[1]])
        } else {
            u16::from_be_bytes([bytes[0], bytes[1]])
        })
    };
    let read_u32 = |off: usize| -> Option<u32> {
        let bytes = tiff.get(off..off + 4)?;
        Some(if little {
            u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]])
        } else {
            u32::from_be_bytes([bytes[0], bytes[1], bytes[2], bytes[3]])
        })
    };

    let ifd_offset = usize::try_from(read_u32(4)?).ok()?;
    let count = usize::from(read_u16(ifd_offset)?);
    let max_entries = count.min(128);
    for idx in 0..max_entries {
        let entry = ifd_offset + 2 + idx * 12;
        if entry + 12 > tiff.len() {
            break;
        }
        let tag = read_u16(entry)?;
        if tag == 0x0112 {
            let value = read_u16(entry + 8)?;
            if (1..=8).contains(&value) {
                return Some(value);
            }
            return None;
        }
    }
    None
}
