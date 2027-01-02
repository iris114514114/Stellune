//! On-demand H.264 preview for a paired device over its existing TCP endpoint.
use std::io::Write;
use std::mem::ManuallyDrop;
use std::net::TcpStream;
use std::os::windows::io::AsRawSocket;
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
use windows::Win32::Networking::WinSock::{WSAIoctl, SIO_TCP_INFO, SOCKET, TCP_INFO_v0};
use windows::Win32::System::Com::*;

use crate::{app::App, protocol::{DeviceId, SessionKey}, screen_capture::Screen};
use crate::screen_audio::ScreenAudio;

const MAX_FRAME: usize = 2 * 1024 * 1024;
const KEY_CONTEXT: &[u8] = b"stellune/preview/video/v1";
static PREVIEW: Semaphore = Semaphore::const_new(1);

pub(crate) struct Profile {
    bounds: (u32, u32),
    fps: u32,
    audio: bool,
    separate_pointer: bool,
}

impl Profile {
    pub(crate) fn from_request(request: &serde_json::Value) -> Self {
        let audio = request["audio"] == true;
        match (request["width"].as_u64(), request["height"].as_u64(), request["fps"].as_u64()) {
            (Some(width), Some(height), Some(60)) => {
                let magnified = request["magnified"] == true;
                let (limit, fps) = if magnified { (2560, 30) } else { (1920, 60) };
                Self {
                    bounds: (width.clamp(64, limit) as u32, height.clamp(64, limit) as u32),
                    fps,
                    audio,
                    separate_pointer: request["separatePointer"] == true,
                }
            }
            _ => Self { bounds: (640, 360), fps: 15, audio, separate_pointer: false },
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
    let mut audio = if profile.audio {
        match ScreenAudio::start() {
            Ok(audio) => Some(audio),
            Err(error) => {
                log::warn!("Preview audio unavailable: {error:#}");
                None
            }
        }
    } else {
        None
    };
    let mut audio_packet = Vec::with_capacity(9601);
    let mut pixels = vec![0; capture.width * capture.height * 3 / 2];
    let mut with_pointer = (!profile.separate_pointer).then(|| vec![0; pixels.len()]);
    let mut video_packet = Vec::new();
    let mut pointers = std::collections::VecDeque::new();
    let mut pacing = PreviewPacing::new(profile.fps);
    let mut blocked = Duration::ZERO;
    let mut frame = 0u64;
    let mut sequence = 0u64;
    let mut first_frame_deadline = Some(Instant::now() + Duration::from_secs(2));
    loop {
        let start = Instant::now();
        let interval = pacing.interval();
        if !app.lookup(&device).is_some_and(|(key, _)| &key == pairing_key) {
            break;
        }
        if !capture.read_nv12(&mut pixels, with_pointer.as_deref_mut())? {
            ensure!(first_frame_deadline.is_some_and(|deadline| start < deadline), "desktop frame unavailable");
            std::thread::sleep(interval.saturating_sub(start.elapsed()));
            continue;
        }
        first_frame_deadline = None;
        if let Some(source) = &audio {
            audio_packet.clear();
            // Annex B video starts with zero. Type 1 is little-endian PCM.
            audio_packet.push(1);
            match source.drain(&mut audio_packet) {
                Ok(()) if audio_packet.len() > 1 => {
                    if !send_sample(socket, &cipher, &mut sequence, &audio_packet)? {
                        return Ok(());
                    }
                }
                Ok(()) => {}
                Err(error) => {
                    log::warn!("Preview audio stopped: {error:#}");
                    audio = None;
                }
            }
        }
        let image = with_pointer.as_deref()
            .map_or(pixels.as_slice(), |overlay| capture.with_pointer(&pixels, overlay));
        if profile.separate_pointer {
            let pointer = capture.pointer_position().map(|(x, y)| {
                let normalize = |value: isize, span| (value as usize * 65_534 / span) as u16;
                (normalize(x, capture.width), normalize(y, capture.height))
            }).unwrap_or((u16::MAX, u16::MAX));
            pointers.push_back(pointer);
        }
        encoder.push(image, frame)?;
        frame += 1 << pacing.level;
        while let Some(access_unit) = encoder.next()? {
            let write = Instant::now();
            let sample = if profile.separate_pointer {
                let (x, y) = pointers.pop_front().context("preview frame missing pointer metadata")?;
                // Type 2 adds a pointer position to a pointer-free Annex B frame.
                video_packet.clear();
                video_packet.push(2);
                video_packet.extend_from_slice(&x.to_be_bytes());
                video_packet.extend_from_slice(&y.to_be_bytes());
                video_packet.extend_from_slice(&access_unit);
                video_packet.as_slice()
            } else {
                access_unit.as_slice()
            };
            if !send_sample(socket, &cipher, &mut sequence, sample)? {
                return Ok(());
            }
            blocked += write.elapsed();
        }
        if start.duration_since(pacing.sampled) >= Duration::from_millis(500) {
            let congested = blocked >= Duration::from_millis(80)
                || tcp_has_queue_delay(socket);
            blocked = Duration::ZERO;
            if pacing.sample(start, congested) {
                let bitrate = (encoder.bitrate >> pacing.level).max(240_000);
                let updated = encoder.set_bitrate(bitrate);
                log::info!("Preview pacing: {} fps, encoder bitrate change to {} bps accepted: {updated}",
                    pacing.fps(), bitrate);
            }
        }
        std::thread::sleep(interval.saturating_sub(start.elapsed()));
    }
    Ok(())
}

fn send_sample(socket: &mut TcpStream, cipher: &ChaCha20Poly1305, sequence: &mut u64, sample: &[u8]) -> Result<bool> {
    let mut nonce = [0; 12];
    nonce[4..].copy_from_slice(&sequence.to_be_bytes());
    *sequence += 1;
    let payload = cipher.encrypt((&nonce).into(), sample).ok().context("encrypting preview frame")?;
    ensure!(payload.len() <= MAX_FRAME, "preview frame too large");
    Ok(socket.write_all(&(payload.len() as u32).to_be_bytes()).is_ok()
        && socket.write_all(&payload).is_ok())
}

fn tcp_has_queue_delay(socket: &TcpStream) -> bool {
    let version = 0u32;
    let mut info = TCP_INFO_v0::default();
    let mut bytes = 0;
    let size = std::mem::size_of::<TCP_INFO_v0>() as u32;
    let status = unsafe {
        WSAIoctl(
            SOCKET(socket.as_raw_socket() as usize), SIO_TCP_INFO,
            Some((&version as *const u32).cast()), 4,
            Some((&mut info as *mut TCP_INFO_v0).cast()), size, &mut bytes,
            None, None,
        )
    };
    status == 0 && bytes == size
        && info.MinRttUs != 0
        && info.RttUs.saturating_sub(info.MinRttUs) >= 40_000
        && info.BytesInFlight >= info.Mss.saturating_mul(4)
}

struct PreviewPacing {
    max_fps: u32,
    level: u32,
    sampled: Instant,
    congested_samples: u8,
    clear_samples: u8,
}

impl PreviewPacing {
    fn new(max_fps: u32) -> Self {
        Self {
            max_fps, level: 0, sampled: Instant::now(),
            congested_samples: 0, clear_samples: 0,
        }
    }

    fn fps(&self) -> u32 {
        self.max_fps >> self.level
    }

    fn interval(&self) -> Duration {
        Duration::from_nanos(1_000_000_000 / u64::from(self.fps()))
    }

    fn sample(&mut self, now: Instant, congested: bool) -> bool {
        self.sampled = now;
        let previous = self.level;
        if congested {
            self.clear_samples = 0;
            self.congested_samples += 1;
            if self.congested_samples == 2 {
                let minimum_fps = 15.min(self.max_fps / 2);
                if self.fps() > minimum_fps {
                    self.level += 1;
                }
                self.congested_samples = 0;
            }
        } else {
            self.congested_samples = 0;
            self.clear_samples += 1;
            if self.clear_samples == 8 {
                self.level = self.level.saturating_sub(1);
                self.clear_samples = 0;
            }
        }
        previous != self.level
    }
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
    bitrate: u32,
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
            Ok(Self { transform, output, bitrate, sample_duration: 10_000_000 / i64::from(fps) })
        }
    }

    fn set_bitrate(&self, bitrate: u32) -> bool {
        self.transform.cast::<ICodecAPI>().and_then(|codec| unsafe {
            codec.SetValue(&CODECAPI_AVEncCommonMeanBitRate, &VARIANT::from(bitrate))
        }).is_ok()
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
    fn magnified_preview_preserves_more_source_pixels_at_thirty_fps() {
        let request = serde_json::json!({
            "width": 2560, "height": 1600, "fps": 60, "magnified": true, "audio": true
        });
        let profile = Profile::from_request(&request);
        assert_eq!(profile.bounds, (2560, 1600));
        assert_eq!(profile.fps, 30);
        assert!(profile.audio);
        assert!(!profile.separate_pointer);

        let mut request = request;
        request["separatePointer"] = true.into();
        assert!(Profile::from_request(&request).separate_pointer);
        request["magnified"] = false.into();
        let profile = Profile::from_request(&request);
        assert_eq!(profile.bounds, (1920, 1600));
        assert_eq!(profile.fps, 60);
        assert!(profile.separate_pointer);
        request["separatePointer"] = false.into();
        assert!(!Profile::from_request(&request).separate_pointer);
    }

    #[test]
    fn preview_pacing_drops_quickly_and_recovers_gradually() {
        for (max_fps, slowest_fps) in [(60, 15), (15, 7)] {
            let mut pacing = PreviewPacing::new(max_fps);
            let start = pacing.sampled;
            assert!(!pacing.sample(start, true));
            assert_eq!(pacing.fps(), max_fps);
            for step in 1..12 {
                pacing.sample(start + Duration::from_millis(step * 500), true);
            }
            assert_eq!(pacing.fps(), slowest_fps);
            for step in 12..19 {
                assert!(!pacing.sample(start + Duration::from_millis(step * 500), false));
            }
            assert!(pacing.sample(start + Duration::from_millis(19 * 500), false));
            assert!(pacing.fps() > slowest_fps);
        }
    }

    #[test]
    fn preview_encoder_produces_annex_b_parameter_sets_and_idr() {
        let _platform = MediaFoundation::start().unwrap();
        for (width, height, fps) in [(640, 360, 15), (1600, 1000, 60), (2560, 1600, 30)] {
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
