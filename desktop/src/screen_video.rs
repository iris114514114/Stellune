//! On-demand H.264 preview for a paired device over its existing TCP endpoint.
use std::io::Write;
use std::mem::{size_of, ManuallyDrop};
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
use windows::Win32::Foundation::{HANDLE, HWND};
use windows::Win32::Graphics::Gdi::*;
use windows::Win32::Media::MediaFoundation::*;
use windows::Win32::System::Com::*;
use windows::Win32::UI::WindowsAndMessaging::{GetSystemMetrics, SM_CXSCREEN, SM_CYSCREEN};

use crate::{app::App, protocol::{DeviceId, SessionKey}};

const FPS: u32 = 15;
const MAX_FRAME: usize = 512 * 1024;
const KEY_CONTEXT: &[u8] = b"stellune/preview/video/v1";
static PREVIEW: Semaphore = Semaphore::const_new(1);

pub(crate) fn stream(
    socket: &mut TcpStream,
    app: &App,
    device: DeviceId,
    pairing_key: &SessionKey,
    client: [u8; 32],
    server: [u8; 32],
) -> Result<()> {
    let _permit = PREVIEW.try_acquire().context("desktop preview is already in use")?;
    let mut key = [0; 32];
    Hkdf::<Sha256>::new(Some(&[client, server].concat()), pairing_key)
        .expand(KEY_CONTEXT, &mut key).expect("valid key length");
    let cipher = ChaCha20Poly1305::new((&key).into());
    socket.set_write_timeout(Some(Duration::from_secs(2)))?;
    let _platform = MediaFoundation::start()?;
    let capture = Screen::new()?;
    let encoder = Encoder::new(capture.width as u32, capture.height as u32)?;
    let mut pixels = vec![0; (capture.width * capture.height * 3 / 2) as usize];
    let interval = Duration::from_nanos(1_000_000_000 / u64::from(FPS));
    let mut frame = 0u64;
    let mut sequence = 0u64;
    loop {
        let start = Instant::now();
        if !app.lookup(&device).is_some_and(|(key, _)| &key == pairing_key) {
            break;
        }
        capture.read_nv12(&mut pixels)?;
        encoder.push(&pixels, frame)?;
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

struct Screen {
    source: HDC,
    target: HDC,
    bitmap: HBITMAP,
    original: HGDIOBJ,
    bits: *mut std::ffi::c_void,
    source_width: i32,
    source_height: i32,
    width: i32,
    height: i32,
}

impl Screen {
    fn new() -> Result<Self> {
        unsafe {
            let source_width = GetSystemMetrics(SM_CXSCREEN);
            let source_height = GetSystemMetrics(SM_CYSCREEN);
            ensure!(source_width > 0 && source_height > 0, "primary screen unavailable");
            let scale = (640.0 / f64::from(source_width)).min(360.0 / f64::from(source_height)).min(1.0);
            let mut screen = Self {
                source: GetDC(HWND::default()),
                target: HDC::default(),
                bitmap: HBITMAP::default(),
                original: HGDIOBJ::default(),
                bits: null_mut(),
                source_width,
                source_height,
                width: ((f64::from(source_width) * scale) as i32 & !1).max(16),
                height: ((f64::from(source_height) * scale) as i32 & !1).max(16),
            };
            ensure!(!screen.source.is_invalid(), "desktop capture unavailable");
            screen.target = CreateCompatibleDC(screen.source);
            ensure!(!screen.target.is_invalid(), "creating capture device context");
            let info = BITMAPINFO {
                bmiHeader: BITMAPINFOHEADER {
                    biSize: size_of::<BITMAPINFOHEADER>() as u32,
                    biWidth: screen.width,
                    biHeight: -screen.height,
                    biPlanes: 1,
                    biBitCount: 32,
                    biCompression: BI_RGB.0,
                    ..Default::default()
                },
                ..Default::default()
            };
            screen.bitmap = CreateDIBSection(screen.target, &info, DIB_RGB_COLORS,
                &mut screen.bits, HANDLE::default(), 0)?;
            screen.original = SelectObject(screen.target, HGDIOBJ(screen.bitmap.0));
            ensure!(!screen.original.is_invalid() && !screen.bits.is_null(), "selecting capture bitmap");
            SetStretchBltMode(screen.target, HALFTONE);
            Ok(screen)
        }
    }

    fn read_nv12(&self, output: &mut [u8]) -> Result<()> {
        let (width, height) = (self.width as usize, self.height as usize);
        let rgb = unsafe {
            ensure!(
                GetSystemMetrics(SM_CXSCREEN) == self.source_width &&
                GetSystemMetrics(SM_CYSCREEN) == self.source_height,
                "desktop size changed"
            );
            StretchBlt(self.target, 0, 0, self.width, self.height, self.source,
                0, 0, self.source_width, self.source_height, SRCCOPY | CAPTUREBLT).ok()?;
            GdiFlush().ok()?;
            std::slice::from_raw_parts(self.bits.cast::<u8>(), width * height * 4)
        };
        let (luma, chroma) = output.split_at_mut(width * height);
        for (y, row) in rgb.chunks_exact(width * 4).enumerate() {
            for (x, pixel) in row.chunks_exact(4).enumerate() {
                let (b, g, r) = (i32::from(pixel[0]), i32::from(pixel[1]), i32::from(pixel[2]));
                luma[y * width + x] = (((66 * r + 129 * g + 25 * b + 128) >> 8) + 16) as u8;
                if x % 2 == 0 && y % 2 == 0 {
                    let offset = (y / 2) * width + x;
                    chroma[offset] = (((-38 * r - 74 * g + 112 * b + 128) >> 8) + 128) as u8;
                    chroma[offset + 1] = (((112 * r - 94 * g - 18 * b + 128) >> 8) + 128) as u8;
                }
            }
        }
        Ok(())
    }
}

impl Drop for Screen {
    fn drop(&mut self) {
        unsafe {
            if !self.original.is_invalid() {
                SelectObject(self.target, self.original);
            }
            if !self.bitmap.is_invalid() {
                let _ = DeleteObject(HGDIOBJ(self.bitmap.0));
            }
            if !self.target.is_invalid() {
                let _ = DeleteDC(self.target);
            }
            if !self.source.is_invalid() {
                ReleaseDC(HWND::default(), self.source);
            }
        }
    }
}

struct Encoder {
    transform: IMFTransform,
    output: MFT_OUTPUT_STREAM_INFO,
}

impl Encoder {
    fn new(width: u32, height: u32) -> Result<Self> {
        unsafe {
            let transform: IMFTransform = CoCreateInstance(&CMSH264EncoderMFT, None, CLSCTX_INPROC_SERVER)?;
            if let Ok(codec) = transform.cast::<ICodecAPI>() {
                let _ = codec.SetValue(&CODECAPI_AVLowLatencyMode, &VARIANT::from(true));
                let _ = codec.SetValue(&CODECAPI_AVEncMPVGOPSize, &VARIANT::from(FPS));
            }
            let media_type = |format: &GUID| -> Result<IMFMediaType> {
                let media = MFCreateMediaType()?;
                media.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video)?;
                media.SetGUID(&MF_MT_SUBTYPE, format)?;
                media.SetUINT64(&MF_MT_FRAME_SIZE, (u64::from(width) << 32) | u64::from(height))?;
                media.SetUINT64(&MF_MT_FRAME_RATE, (u64::from(FPS) << 32) | 1)?;
                media.SetUINT64(&MF_MT_PIXEL_ASPECT_RATIO, (1u64 << 32) | 1)?;
                media.SetUINT32(&MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive.0 as u32)?;
                Ok(media)
            };
            let output = media_type(&MFVideoFormat_H264)?;
            output.SetUINT32(&MF_MT_AVG_BITRATE, 480_000)?;
            output.SetUINT32(&MF_MT_MPEG2_PROFILE, eAVEncH264VProfile_Base.0 as u32)?;
            transform.SetOutputType(0, &output, 0)?;
            let input = media_type(&MFVideoFormat_NV12)?;
            input.SetUINT32(&MF_MT_DEFAULT_STRIDE, width)?;
            transform.SetInputType(0, &input, 0)?;
            transform.ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0)?;
            transform.ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0)?;
            let output = transform.GetOutputStreamInfo(0)?;
            Ok(Self { transform, output })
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
            let duration = 10_000_000 / i64::from(FPS);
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
                let buffer = MFCreateMemoryBuffer(self.output.cbSize.max(MAX_FRAME as u32))?;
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
        let encoder = Encoder::new(640, 360).unwrap();
        let mut nv12 = vec![128; 640 * 360 * 3 / 2];
        nv12[..640 * 360].fill(40);
        let mut nals = Vec::new();
        for frame in 0..u64::from(FPS) {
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
