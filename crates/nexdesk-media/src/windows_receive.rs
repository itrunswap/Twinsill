use crate::{
    Codec, FrameSize, MediaError, PixelFrame, VideoColorSpace, WindowsCodec, WindowsDecoder,
};

pub(crate) type Decoder = WindowsDecoder;
pub(crate) const WORKER_NAME: &str = "nexdesk-mf-decode";

pub(crate) fn open(
    codec: Codec,
    size: FrameSize,
    color: VideoColorSpace,
    chroma_444: bool,
    prefer_hardware: bool,
) -> Result<Decoder, MediaError> {
    let codec = match codec {
        Codec::H264 => WindowsCodec::H264,
        Codec::Hevc => WindowsCodec::Hevc,
        Codec::Av1 => WindowsCodec::Av1,
        Codec::Vp8 => return Err(MediaError::CodecUnavailable),
    };
    WindowsDecoder::open_native(codec, size, color, chroma_444, prefer_hardware)
}

pub(crate) fn decoded_format(frame: &PixelFrame) -> (bool, bool) {
    let chroma_444 = frame.windows_texture_444().is_some();
    (chroma_444 || frame.windows_texture().is_some(), chroma_444)
}

pub(crate) fn implementation(hardware: bool, chroma_444: bool) -> &'static str {
    if chroma_444 {
        "NVIDIA NVDEC"
    } else if hardware {
        "Media Foundation D3D11VA"
    } else {
        "Media Foundation Software"
    }
}
