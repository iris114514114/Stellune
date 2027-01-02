//! Read the primary monitor from the DXGI desktop compositor.
use anyhow::{bail, ensure, Context, Result};
use windows::core::Interface;
use windows::Win32::Devices::Display::*;
use windows::Win32::Foundation::{HMODULE, POINT};
use windows::Win32::Graphics::Direct3D::D3D_DRIVER_TYPE_UNKNOWN;
use windows::Win32::Graphics::Direct3D11::*;
use windows::Win32::Graphics::Dxgi::{Common::*, *};
use windows::Win32::Graphics::Gdi::{MonitorFromPoint, MONITOR_DEFAULTTOPRIMARY};

pub(crate) struct Screen {
    duplication: IDXGIOutputDuplication,
    context: ID3D11DeviceContext,
    staging: ID3D11Texture2D,
    hdr_to_srgb: Option<Vec<u8>>,
    source_width: usize,
    source_height: usize,
    rotation: DXGI_MODE_ROTATION,
    pointer: Option<POINT>,
    pointer_drawn: bool,
    mapped_stride: usize,
    columns: Vec<usize>,
    rows: Vec<usize>,
    ready: bool,
    pub width: usize,
    pub height: usize,
}

impl Screen {
    pub fn new(bounds: (u32, u32)) -> Result<Self> {
        unsafe {
            let factory: IDXGIFactory1 = CreateDXGIFactory1()?;
            let primary = MonitorFromPoint(POINT::default(), MONITOR_DEFAULTTOPRIMARY);
            for adapter_index in 0.. {
                let adapter = match factory.EnumAdapters1(adapter_index) {
                    Ok(adapter) => adapter,
                    Err(error) if error.code() == DXGI_ERROR_NOT_FOUND => break,
                    Err(error) => return Err(error.into()),
                };
                for output_index in 0.. {
                    let output = match adapter.EnumOutputs(output_index) {
                        Ok(output) => output,
                        Err(error) if error.code() == DXGI_ERROR_NOT_FOUND => break,
                        Err(error) => return Err(error.into()),
                    };
                    let desc = output.GetDesc()?;
                    if desc.AttachedToDesktop.as_bool() && desc.Monitor == primary {
                        return Self::open(&adapter, &output.cast()?, bounds);
                    }
                }
            }
        }
        bail!("primary screen unavailable")
    }

    unsafe fn open(adapter: &IDXGIAdapter1, output: &IDXGIOutput1, bounds: (u32, u32)) -> Result<Self> {
        let mut device = None;
        let mut context = None;
        D3D11CreateDevice(
            adapter, D3D_DRIVER_TYPE_UNKNOWN, HMODULE::default(),
            D3D11_CREATE_DEVICE_BGRA_SUPPORT, None, D3D11_SDK_VERSION,
            Some(&mut device), None, Some(&mut context),
        )?;
        let device = device.context("creating desktop capture device")?;
        let context = context.context("creating desktop capture context")?;
        let hdr = output.cast::<IDXGIOutput6>().ok()
            .and_then(|output| output.GetDesc1().ok())
            .is_some_and(|desc| desc.ColorSpace == DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020);
        let duplication = if hdr {
            output.cast::<IDXGIOutput5>()?.DuplicateOutput1(&device, 0,
                &[DXGI_FORMAT_R16G16B16A16_FLOAT, DXGI_FORMAT_B8G8R8A8_UNORM])?
        } else {
            output.DuplicateOutput(&device)?
        };
        let desc = duplication.GetDesc();
        let format = desc.ModeDesc.Format;
        let hdr_to_srgb = if format == DXGI_FORMAT_R16G16B16A16_FLOAT {
            let white = sdr_white_level(&output.GetDesc()?.DeviceName).unwrap_or(2.5);
            log::info!("Preview HDR scRGB to SDR, reference white {:.0} nits", white * 80.0);
            Some((0..=0x7fff).map(|bits| linear_to_srgb(positive_half(bits) / white)).collect())
        } else {
            ensure!(format == DXGI_FORMAT_B8G8R8A8_UNORM, "unsupported capture pixel format");
            if hdr {
                log::warn!("HDR output returned 8-bit desktop duplication");
            }
            None
        };
        let (width, height) = (desc.ModeDesc.Width, desc.ModeDesc.Height);
        ensure!(width > 0 && height > 0, "invalid desktop size");
        let mut staging = None;
        device.CreateTexture2D(
            &D3D11_TEXTURE2D_DESC {
                Width: width,
                Height: height,
                MipLevels: 1,
                ArraySize: 1,
                Format: format,
                SampleDesc: DXGI_SAMPLE_DESC { Count: 1, Quality: 0 },
                Usage: D3D11_USAGE_STAGING,
                CPUAccessFlags: D3D11_CPU_ACCESS_READ.0 as u32,
                ..Default::default()
            },
            None,
            Some(&mut staging),
        )?;
        let (display_width, display_height) = match desc.Rotation {
            DXGI_MODE_ROTATION_ROTATE90 | DXGI_MODE_ROTATION_ROTATE270 => (height, width),
            _ => (width, height),
        };
        let scale = (f64::from(bounds.0) / f64::from(display_width))
            .min(f64::from(bounds.1) / f64::from(display_height)).min(1.0);
        Ok(Self {
            duplication, context, staging: staging.context("creating desktop staging texture")?,
            hdr_to_srgb,
            source_width: width as usize,
            source_height: height as usize,
            rotation: desc.Rotation,
            pointer: None,
            pointer_drawn: false,
            mapped_stride: 0,
            columns: Vec::new(),
            rows: Vec::new(),
            ready: false,
            width: ((f64::from(display_width) * scale) as usize & !1).max(16),
            height: ((f64::from(display_height) * scale) as usize & !1).max(16),
        })
    }

    /// A timeout on a static desktop reuses the last image. Pointer-only
    /// updates need no GPU readback once we have a desktop image.
    pub fn read_nv12(&mut self, output: &mut [u8], with_pointer: Option<&mut [u8]>) -> Result<bool> {
        unsafe {
            let mut info = DXGI_OUTDUPL_FRAME_INFO::default();
            let mut resource = None;
            let timeout = if self.ready { 0 } else { 60 };
            match self.duplication.AcquireNextFrame(timeout, &mut info, &mut resource) {
                Ok(()) => {}
                Err(error) if error.code() == DXGI_ERROR_WAIT_TIMEOUT => return Ok(self.ready),
                Err(error) => return Err(error.into()),
            }
            let old_pointer = self.pointer;
            if info.LastMouseUpdateTime != 0 {
                self.pointer = info.PointerPosition.Visible.as_bool().then_some(info.PointerPosition.Position);
            }
            let changed = !self.ready || info.LastPresentTime != 0;
            let copy = if changed {
                resource.as_ref().context("desktop frame unavailable")
                    .and_then(|resource| Ok(resource.cast::<ID3D11Texture2D>()?))
                    .map(|texture| self.context.CopyResource(&self.staging, &texture))
            } else {
                Ok(())
            };
            let release = self.duplication.ReleaseFrame();
            copy?;
            release?;
            if changed {
                let mut mapping = D3D11_MAPPED_SUBRESOURCE::default();
                self.context.Map(&self.staging, 0, D3D11_MAP_READ, 0, Some(&mut mapping))?;
                let stride = mapping.RowPitch as usize;
                let source = std::slice::from_raw_parts(mapping.pData.cast::<u8>(), stride * self.source_height);
                self.prepare_offsets(stride);
                self.convert(source, output);
                self.context.Unmap(&self.staging, 0);
                self.ready = true;
            }
            if changed || old_pointer != self.pointer {
                self.pointer_drawn = with_pointer.is_some_and(|scratch| {
                    let Some((x, y)) = self.pointer_position() else { return false };
                    scratch.copy_from_slice(output);
                    draw_pointer(scratch, self.width, self.height, x, y);
                    true
                });
            }
            Ok(self.ready)
        }
    }

    pub fn with_pointer<'a>(&self, desktop: &'a [u8], overlay: &'a [u8]) -> &'a [u8] {
        if self.pointer_drawn { overlay } else { desktop }
    }

    pub fn pointer_position(&self) -> Option<(isize, isize)> {
        let pointer = self.pointer?;
        let rotated = matches!(self.rotation, DXGI_MODE_ROTATION_ROTATE90 | DXGI_MODE_ROTATION_ROTATE270);
        let (display_width, display_height) = if rotated {
            (self.source_height, self.source_width)
        } else {
            (self.source_width, self.source_height)
        };
        let x = pointer.x as isize * self.width as isize / display_width as isize;
        let y = pointer.y as isize * self.height as isize / display_height as isize;
        // DXGI reports positions relative to the captured output.
        (x >= 0 && y >= 0 && x < self.width as isize && y < self.height as isize)
            .then_some((x, y))
    }

    fn prepare_offsets(&mut self, stride: usize) {
        if self.mapped_stride == stride { return; }
        self.mapped_stride = stride;
        let (width, height) = (self.width, self.height);
        let (source_width, source_height) = (self.source_width, self.source_height);
        let pixel_bytes = if self.hdr_to_srgb.is_some() { 8 } else { 4 };
        self.columns = (0..width).map(|x| match self.rotation {
            DXGI_MODE_ROTATION_ROTATE90 => (source_height - 1 - x * source_height / width) * stride,
            DXGI_MODE_ROTATION_ROTATE180 => (source_width - 1 - x * source_width / width) * pixel_bytes,
            DXGI_MODE_ROTATION_ROTATE270 => (x * source_height / width) * stride,
            _ => (x * source_width / width) * pixel_bytes,
        }).collect();
        self.rows = (0..height).map(|y| match self.rotation {
            DXGI_MODE_ROTATION_ROTATE90 => (y * source_width / height) * pixel_bytes,
            DXGI_MODE_ROTATION_ROTATE180 => (source_height - 1 - y * source_height / height) * stride,
            DXGI_MODE_ROTATION_ROTATE270 => (source_width - 1 - y * source_width / height) * pixel_bytes,
            _ => (y * source_height / height) * stride,
        }).collect();
    }

    fn convert(&self, bgra: &[u8], output: &mut [u8]) {
        let width = self.width;
        let (luma, chroma) = output.split_at_mut(width * self.height);
        for (y, row) in self.rows.iter().enumerate() {
            for (x, column) in self.columns.iter().enumerate() {
                let pixel = row + column;
                let (r, g, b) = if let Some(table) = &self.hdr_to_srgb {
                    let sample = |offset| {
                        let bits = u16::from_le_bytes([bgra[pixel + offset], bgra[pixel + offset + 1]]);
                        if bits & 0x8000 == 0 { i32::from(table[bits as usize]) } else { 0 }
                    };
                    (sample(0), sample(2), sample(4))
                } else {
                    (i32::from(bgra[pixel + 2]), i32::from(bgra[pixel + 1]), i32::from(bgra[pixel]))
                };
                luma[y * width + x] = bt709_luma(r, g, b);
                if x % 2 == 0 && y % 2 == 0 {
                    let offset = (y / 2) * width + x;
                    chroma[offset] = (((-103 * r - 347 * g + 450 * b + 512) >> 10) + 128) as u8;
                    chroma[offset + 1] = (((450 * r - 409 * g - 41 * b + 512) >> 10) + 128) as u8;
                }
            }
        }
    }
}

fn positive_half(bits: u16) -> f32 {
    let exponent = i32::from(bits >> 10);
    let fraction = f32::from(bits & 1023) / 1024.0;
    match exponent {
        0 => fraction * 2f32.powi(-14),
        31 => if fraction == 0.0 { f32::INFINITY } else { 0.0 },
        _ => (1.0 + fraction) * 2f32.powi(exponent - 15),
    }
}

fn linear_to_srgb(value: f32) -> u8 {
    let v = value.clamp(0.0, 1.0);
    let encoded = if v <= 0.0031308 { 12.92 * v } else { 1.055 * v.powf(1.0 / 2.4) - 0.055 };
    (encoded * 255.0).round() as u8
}

unsafe fn sdr_white_level(device: &[u16; 32]) -> Option<f32> {
    let (mut path_count, mut mode_count) = (0, 0);
    GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &mut path_count, &mut mode_count).ok().ok()?;
    let mut paths = vec![DISPLAYCONFIG_PATH_INFO::default(); path_count as usize];
    let mut modes = vec![DISPLAYCONFIG_MODE_INFO::default(); mode_count as usize];
    QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, &mut path_count, paths.as_mut_ptr(),
        &mut mode_count, modes.as_mut_ptr(), None).ok().ok()?;
    for path in &paths[..path_count as usize] {
        let mut source = DISPLAYCONFIG_SOURCE_DEVICE_NAME {
            header: DISPLAYCONFIG_DEVICE_INFO_HEADER {
                r#type: DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME,
                size: std::mem::size_of::<DISPLAYCONFIG_SOURCE_DEVICE_NAME>() as u32,
                adapterId: path.sourceInfo.adapterId,
                id: path.sourceInfo.id,
            },
            ..Default::default()
        };
        if DisplayConfigGetDeviceInfo(&mut source.header) != 0 || &source.viewGdiDeviceName != device {
            continue;
        }
        let mut white = DISPLAYCONFIG_SDR_WHITE_LEVEL {
            header: DISPLAYCONFIG_DEVICE_INFO_HEADER {
                r#type: DISPLAYCONFIG_DEVICE_INFO_GET_SDR_WHITE_LEVEL,
                size: std::mem::size_of::<DISPLAYCONFIG_SDR_WHITE_LEVEL>() as u32,
                adapterId: path.targetInfo.adapterId,
                id: path.targetInfo.id,
            },
            ..Default::default()
        };
        if DisplayConfigGetDeviceInfo(&mut white.header) == 0 && white.SDRWhiteLevel != 0 {
            return Some(white.SDRWhiteLevel as f32 / 1000.0);
        }
    }
    None
}

// DXGI supplies sRGB BGRA. Keep its transfer curve and use limited-range
// BT.709 coefficients matching the H.264 stream metadata.
fn bt709_luma(r: i32, g: i32, b: i32) -> u8 {
    (16 + ((187 * r + 629 * g + 63 * b + 512) >> 10)) as u8
}

fn draw_pointer(frame: &mut [u8], width: usize, height: usize, x: isize, y: isize) {
    // A high-contrast arrow keeps the pointer visible in the thumbnail too.
    const ARROW: [&[u8]; 12] = [
        b"B", b"BB", b"BWB", b"BWWB", b"BWWWB", b"BWWWWB",
        b"BWWWWWB", b"BWWBBBBB", b"BWBWB", b"BB BWB", b"B  BWB", b"    B",
    ];
    let scale = if width >= 1000 { 2 } else { 1 };
    let (luma, chroma) = frame.split_at_mut(width * height);
    for (row, line) in ARROW.iter().enumerate() {
        for (column, &pixel) in line.iter().enumerate() {
            let level = match pixel { b'B' => 16, b'W' => 235, _ => continue };
            for dy in 0..scale {
                for dx in 0..scale {
                    let px = x + (column * scale + dx) as isize;
                    let py = y + (row * scale + dy) as isize;
                    if px < 0 || py < 0 || px as usize >= width || py as usize >= height { continue; }
                    let (px, py) = (px as usize, py as usize);
                    luma[py * width + px] = level;
                    let uv = (py / 2) * width + (px & !1);
                    chroma[uv..uv + 2].fill(128);
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hdr_reference_white_normalizes_sdr_shades() {
        assert_eq!(linear_to_srgb(positive_half(0)), 0);
        assert_eq!(linear_to_srgb(positive_half(0x3c00) / 4.0), 137);
        assert_eq!(linear_to_srgb(positive_half(0x4400) / 4.0), 255);
    }

    #[test]
    fn preview_color_preserves_sdr_black_midgray_and_white() {
        for (channel, luma) in [(0, 16), (128, 126), (255, 235)] {
            assert_eq!(bt709_luma(channel, channel, channel), luma);
        }
        assert_eq!(bt709_luma(255, 0, 0), 63);
        assert_eq!(bt709_luma(0, 255, 0), 173);
        assert_eq!(bt709_luma(0, 0, 255), 32);
    }

    #[test]
    fn pointer_has_contrast_and_clips_at_display_edges() {
        let mut pixels = vec![90; 16 * 16 * 3 / 2];
        draw_pointer(&mut pixels, 16, 16, 14, 13);
        assert_eq!(pixels[13 * 16 + 14], 16);
        assert_eq!(pixels[15 * 16 + 15], 235);
        assert_eq!(pixels[13 * 16 + 13], 90);
        assert_eq!(&pixels[256 + 6 * 16 + 14..256 + 6 * 16 + 16], &[128, 128]);
    }
}
