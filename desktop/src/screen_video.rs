//! On-demand H.264 preview for a paired device over its existing TCP endpoint.
use std::io::Write;
use std::mem::ManuallyDrop;
use std::net::TcpStream;
use std::ptr::null_mut;
use std::time::{Duration, Instant};

use anyhow::{ensure, Context, Result};
use chacha20poly1305::aead::{Aead, KeyInit};
use chacha20poly1305::ChaCha20Poly1305;
use hkdf::Hkdf;
use sha2::Sha256;
use tokio::sync::Semaphore;
use windows::core::{GUID, Interface, VARIANT};
use windows::Win32::Media::MediaFoundation::*;
use windows::Win32::System::Com::*;

use crate::{app::App, protocol::{DeviceId, SessionKey}, screen_capture::Screen};

const MAX_FRAME: usize = 2 * 1024 * 1024;
const KEY_CONTEXT: &[u8] = b"stellune/preview/video/v1";
static PREVIEW: Semaphore = Semaphore::const_new(1);

pub(crate) struct Profile {
    bounds: (u32, u32),
    fps: u32,
}

impl Profile {
    pub(crate) fn from_request(request: &serde_json::Value) -> Self {
        match (request["width"].as_u64(), request["height"].as_u64(), request["fps"].as_u64()) {
            (Some(width), Some(height), Some(60)) => Self {
                bounds: (width.clamp(64, 1920) as u32, height.clamp(64, 1920) as u32),
                fps: 60,
            },
            _ => Self { bounds: (640, 360), fps: 15 },
        }
    }
}

pub(crate) fn stream(
    socket: &mut TcpStream,
    app: &App,
    device: DeviceId,
    pairing_key: &SessionKey,
    client: [u8; 32],
    server: [u8; 32],
    profile: Profile,
) -> Result<()> {
    // Rotation can reconnect before the previous TCP stream notices closure.
    let deadline = Instant::now() + Duration::from_secs(2);
    let _permit = loop {
        match PREVIEW.try_acquire() {
            Ok(permit) => break permit,
            Err(_) if Instant::now() < deadline => std::thread::sleep(Duration::from_millis(25)),
            Err(error) => return Err(error).context("desktop preview is already in use"),
        }
    };
    let mut key = [0; 32];
    Hkdf::<Sha256>::new(Some(&[client, server].concat()), pairing_key)
        .expand(KEY_CONTEXT, &mut key).expect("valid key length");
    let cipher = ChaCha20Poly1305::new((&key).into());
    socket.set_write_timeout(Some(Duration::from_secs(2)))?;
    let _platform = MediaFoundation::start()?;
    let mut capture = Screen::new(profile.bounds)?;
    let encoder = Encoder::new(capture.width as u32, capture.height as u32, profile.fps)?;
    let mut pixels = vec![0; capture.width * capture.height * 3 / 2];
    let mut with_pointer = vec![0; pixels.len()];
    let interval = Duration::from_nanos(1_000_000_000 / u64::from(profile.fps));
    let mut frame = 0u64;
    let mut sequence = 0u64;
    let mut first_frame_deadline = Some(Instant::now() + Duration::from_secs(2));
    loop {
        let start = Instant::now();
        if !app.lookup(&device).is_some_and(|(key, _)| &key == pairing_key) {
            break;
        }
        if !capture.read_nv12(&mut pixels)? {
            ensure!(first_frame_deadline.is_some_and(|deadline| start < deadline), "desktop frame unavailable");
            std::thread::sleep(interval.saturating_sub(start.elapsed()));
            continue;
        }
        first_frame_deadline = None;
        encoder.push(capture.with_pointer(&pixels, &mut with_pointer), frame)?;
        frame += 1;
        while let Some(access_unit) = encoder.next()? {
            let mut nonce = [0; 12];
            nonce[4..].copy_from_slice(&sequence.to_be_bytes());
            sequence += 1;
            let payload = cipher.encrypt((&nonce).into(), access_unit.as_slice())
                .ok().context("encrypting preview frame")?;
            ensure!(payload.len() <= MAX_FRAME, "preview frame too large");
            if socket.write_all(&(payload.len() as u32).to_be_bytes()).is_err()
                || socket.write_all(&payload).is_err() {
                return Ok(());
            }
        }
        std::thread::sleep(interval.saturating_sub(start.elapsed()));
    }
    Ok(())
}

struct MediaFoundation;

impl MediaFoundation {
    fn start() -> Result<Self> {
        unsafe {
            CoInitializeEx(None, COINIT_MULTITHREADED).ok()?;
            if let Err(error) = MFStartup(MF_VERSION, MFSTARTUP_LITE) {
                CoUninitialize();
                return Err(error.into());
            }
        }
        Ok(Self)
    }
}

impl Drop for MediaFoundation {
    fn drop(&mut self) {
        unsafe {
            let _ = MFShutdown();
            CoUninitialize();
        }
    }
}

struct Encoder {
    transform: IMFTransform,
    output: MFT_OUTPUT_STREAM_INFO,
    sample_duration: i64,
}

impl Encoder {
    fn new(width: u32, height: u32, fps: u32) -> Result<Self> {
        unsafe {
            let transform: IMFTransform = CoCreateInstance(&CMSH264EncoderMFT, None, CLSCTX_INPROC_SERVER)?;
            if let Ok(codec) = transform.cast::<ICodecAPI>() {
                let _ = codec.SetValue(&CODECAPI_AVLowLatencyMode, &VARIANT::from(true));
                let _ = codec.SetValue(&CODECAPI_AVEncMPVGOPSize, &VARIANT::from(fps));
            }
            let media_type = |format: &GUID| -> Result<IMFMediaType> {
                let media = MFCreateMediaType()?;
                media.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video)?;
                media.SetGUID(&MF_MT_SUBTYPE, format)?;
                media.SetUINT64(&MF_MT_FRAME_SIZE, (u64::from(width) << 32) | u64::from(height))?;
                media.SetUINT64(&MF_MT_FRAME_RATE, (u64::from(fps) << 32) | 1)?;
                media.SetUINT64(&MF_MT_PIXEL_ASPECT_RATIO, (1u64 << 32) | 1)?;
                media.SetUINT32(&MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive.0 as u32)?;
                media.SetUINT32(&MF_MT_VIDEO_NOMINAL_RANGE, MFNominalRange_16_235.0 as u32)?;
                media.SetUINT32(&MF_MT_YUV_MATRIX, MFVideoTransferMatrix_BT709.0 as u32)?;
                media.SetUINT32(&MF_MT_VIDEO_PRIMARIES, MFVideoPrimaries_BT709.0 as u32)?;
                media.SetUINT32(&MF_MT_TRANSFER_FUNCTION, MFVideoTransFunc_sRGB.0 as u32)?;
                Ok(media)
            };
            let output = media_type(&MFVideoFormat_H264)?;
            let bitrate = (width * height * fps / 12).clamp(480_000, 12_000_000);
            output.SetUINT32(&MF_MT_AVG_BITRATE, bitrate)?;
            output.SetUINT32(&MF_MT_MPEG2_PROFILE, eAVEncH264VProfile_Base.0 as u32)?;
            transform.SetOutputType(0, &output, 0)?;
            let input = media_type(&MFVideoFormat_NV12)?;
            input.SetUINT32(&MF_MT_DEFAULT_STRIDE, width)?;
            transform.SetInputType(0, &input, 0)?;
            transform.ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0)?;
            transform.ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0)?;
            let output = transform.GetOutputStreamInfo(0)?;
            Ok(Self { transform, output, sample_duration: 10_000_000 / i64::from(fps) })
        }
    }

    fn push(&self, pixels: &[u8], index: u64) -> Result<()> {
        unsafe {
            let buffer = MFCreateMemoryBuffer(pixels.len() as u32)?;
            let mut destination = null_mut();
            buffer.Lock(&mut destination, None, None)?;
            std::ptr::copy_nonoverlapping(pixels.as_ptr(), destination, pixels.len());
            buffer.Unlock()?;
            buffer.SetCurrentLength(pixels.len() as u32)?;
            let sample = MFCreateSample()?;
            sample.AddBuffer(&buffer)?;
            let duration = self.sample_duration;
            sample.SetSampleTime(index as i64 * duration)?;
            sample.SetSampleDuration(duration)?;
            self.transform.ProcessInput(0, &sample, 0)?;
            Ok(())
        }
    }

    fn next(&self) -> Result<Option<Vec<u8>>> {
        unsafe {
            let sample = if self.output.dwFlags & MFT_OUTPUT_STREAM_PROVIDES_SAMPLES.0 as u32 != 0 {
                None
            } else {
                let sample = MFCreateSample()?;
                let buffer = MFCreateMemoryBuffer(self.output.cbSize.max(512 * 1024))?;
                sample.AddBuffer(&buffer)?;
                Some(sample)
            };
            let mut output = MFT_OUTPUT_DATA_BUFFER {
                pSample: ManuallyDrop::new(sample),
                ..Default::default()
            };
            let result = self.transform.ProcessOutput(0, std::slice::from_mut(&mut output), &mut 0);
            let sample = ManuallyDrop::take(&mut output.pSample);
            ManuallyDrop::drop(&mut output.pEvents);
            match result {
                Err(error) if error.code() == MF_E_TRANSFORM_NEED_MORE_INPUT => return Ok(None),
                result => result?,
            }
            let buffer = sample.context("H.264 encoder returned no sample")?.ConvertToContiguousBuffer()?;
            let mut data = null_mut();
            let mut length = 0;
            buffer.Lock(&mut data, None, Some(&mut length))?;
            let bytes = if length == 0 { Vec::new() } else {
                std::slice::from_raw_parts(data, length as usize).to_vec()
            };
            buffer.Unlock()?;
            ensure!(!bytes.is_empty(), "empty H.264 sample");
            Ok(Some(bytes))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn preview_encoder_produces_annex_b_parameter_sets_and_idr() {
        let _platform = MediaFoundation::start().unwrap();
        for (width, height, fps) in [(640, 360, 15), (1600, 1000, 60)] {
            let encoder = Encoder::new(width, height, fps).unwrap();
            let plane = (width * height) as usize;
            let mut nv12 = vec![128; plane * 3 / 2];
            let mut nals = Vec::new();
            for frame in 0..15 {
                nv12[..plane].fill(40 + frame as u8);
                encoder.push(&nv12, frame).unwrap();
                while let Some(unit) = encoder.next().unwrap() {
                    nals.extend(unit.windows(4).filter_map(|part| {
                        (part[..3] == [0, 0, 1]).then_some(part[3] & 31)
                    }));
                }
            }
            assert!(nals.contains(&7), "missing SPS");
            assert!(nals.contains(&8), "missing PPS");
            assert!(nals.contains(&5), "missing IDR");
            assert!(nals.contains(&1), "missing inter frame");
        }
    }
}
