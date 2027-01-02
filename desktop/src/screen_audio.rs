//! Loopback captures the default Windows playback endpoint while preview runs.
use anyhow::{ensure, Result};
use std::{ptr::null_mut, slice};
use windows::Win32::{Media::Audio::*, System::Com::*};

const SAMPLE_RATE: u32 = 24_000;
const CHANNELS: u16 = 2;
const FRAME_BYTES: u16 = CHANNELS * 2;

pub(crate) struct ScreenAudio {
    capture: IAudioCaptureClient,
    client: IAudioClient,
}

impl ScreenAudio {
    // The preview thread already initialized COM.
    pub(crate) fn start() -> Result<Self> {
        unsafe {
            let enumerator: IMMDeviceEnumerator =
                CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL)?;
            let device = enumerator.GetDefaultAudioEndpoint(eRender, eMultimedia)?;
            let client: IAudioClient = device.Activate(CLSCTX_ALL, None)?;
            let format = WAVEFORMATEX {
                wFormatTag: 1, // WAVE_FORMAT_PCM
                nChannels: CHANNELS,
                nSamplesPerSec: SAMPLE_RATE,
                nAvgBytesPerSec: SAMPLE_RATE * u32::from(FRAME_BYTES),
                nBlockAlign: FRAME_BYTES,
                wBitsPerSample: 16,
                cbSize: 0,
            };
            client.Initialize(
                AUDCLNT_SHAREMODE_SHARED,
                AUDCLNT_STREAMFLAGS_LOOPBACK | AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM
                    | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY,
                1_000_000, 0, &format, None,
            )?;
            let capture = client.GetService()?;
            client.Start()?;
            Ok(Self { capture, client })
        }
    }

    pub(crate) fn drain(&self, packet: &mut Vec<u8>) -> Result<()> {
        unsafe {
            while self.capture.GetNextPacketSize()? > 0 {
                let mut data = null_mut();
                let mut frames = 0;
                let mut flags = 0;
                self.capture.GetBuffer(&mut data, &mut frames, &mut flags, None, None)?;
                let len = frames as usize * usize::from(FRAME_BYTES);
                let silent = flags & AUDCLNT_BUFFERFLAGS_SILENT.0 as u32 != 0;
                if silent {
                    packet.resize(packet.len() + len, 0);
                } else if len > 0 && !data.is_null() {
                    packet.extend_from_slice(slice::from_raw_parts(data, len));
                }
                self.capture.ReleaseBuffer(frames)?;
                ensure!(silent || len == 0 || !data.is_null(), "missing audio samples");
                // Keep at most 100 ms of recent audio after a slow video write.
                let max_bytes = SAMPLE_RATE as usize / 10 * usize::from(FRAME_BYTES);
                if packet.len() > max_bytes + 1 {
                    let discard = packet.len() - max_bytes;
                    packet.drain(1..discard);
                }
            }
        }
        Ok(())
    }
}

impl Drop for ScreenAudio {
    fn drop(&mut self) {
        unsafe { let _ = self.client.Stop(); }
    }
}
