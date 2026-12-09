use crate::{Codec, FrameSize, MediaError, PixelFrame, VideoColorSpace, annex_b::Format};

pub(crate) use crate::macos_decode::Decoder;
pub(crate) const WORKER_NAME: &str = "nexdesk-vt-decode";

pub(crate) fn open(
    codec: Codec,
    size: FrameSize,
    color: VideoColorSpace,
    chroma_444: bool,
    prefer_hardware: bool,
) -> Result<Decoder, MediaError> {
    let format = match (codec, chroma_444) {
        (Codec::H264, false) => Format::H264,
        (Codec::Hevc, false) => Format::Hevc,
        _ => return Err(MediaError::CodecUnavailable),
    };
    Ok(Decoder::new(format, size, color, prefer_hardware))
}

pub(crate) fn decoded_format(frame: &PixelFrame) -> (bool, bool) {
    (frame.videotoolbox_hardware(), false)
}

pub(crate) fn implementation(hardware: bool, _chroma_444: bool) -> &'static str {
    if hardware {
        "VideoToolbox"
    } else {
        "VideoToolbox Software"
    }
}
