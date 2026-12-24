//! Windows window-level capturer.
//!
//! Captures one application window through Windows Graphics Capture and exposes
//! it through RustDesk's `TraitCapturer`. Which windows are allowed is defined
//! by a local config file in RustDesk's config directory:
//!
//! ```toml
//! [[apps]]
//! exe = "HBuilderX.exe"
//!
//! [[apps]]
//! exe = "chrome.exe"
//! title_contains = "Chrome"
//!
//! # optional: pick one window when several are available
//! selected_title = "小小计数器"
//! ```
//!
//! Only windows matching an `apps` entry are candidates. A process with
//! multiple windows produces multiple candidates, one per top-level window.

use std::{
    ffi::c_void,
    fs,
    io::{self, ErrorKind},
    path::PathBuf,
    sync::{
        atomic::{AtomicBool, AtomicU64, Ordering},
        Arc, Condvar, Mutex,
    },
    time::{Duration, Instant},
};

use hbb_common::config::Config;
use serde::Deserialize;
#[cfg(feature = "vram")]
use crate::AdapterDevice;
use crate::{Frame, PixelBuffer, TraitCapturer};
use windows_capture::{
    capture::{CaptureControl, Context, GraphicsCaptureApiHandler},
    frame::Frame as CaptureFrame,
    graphics_capture_api::InternalCaptureControl,
    settings::{
        ColorFormat, CursorCaptureSettings, DirtyRegionSettings, DrawBorderSettings,
        MinimumUpdateIntervalSettings, SecondaryWindowSettings, Settings,
    },
    window::Window,
};

type HandlerError = Box<dyn std::error::Error + Send + Sync>;
type Capture = CaptureControl<FrameHandler, HandlerError>;

const CONFIG_FILE: &str = "window_capture.toml";

#[derive(Debug, Default, Deserialize)]
struct CaptureConfig {
    #[serde(default)]
    apps: Vec<AppRule>,
    #[serde(default)]
    selected_title: String,
}

#[derive(Debug, Default, Deserialize, Clone)]
struct AppRule {
    /// Process name, e.g. `chrome.exe`. Case-insensitive.
    #[serde(default)]
    exe: String,
    /// Optional window-title substring.
    #[serde(default)]
    title_contains: String,
}

impl AppRule {
    fn matches(&self, window: &Window) -> bool {
        if self.exe.is_empty() && self.title_contains.is_empty() {
            return false;
        }
        if !self.exe.is_empty() {
            let name = window.process_name().unwrap_or_default();
            if !name.eq_ignore_ascii_case(&self.exe) {
                return false;
            }
        }
        if !self.title_contains.is_empty() {
            let title = window.title().unwrap_or_default();
            if !title.contains(&self.title_contains) {
                return false;
            }
        }
        true
    }
}

/// One selectable window from the configured allow-list.
#[derive(Debug, Clone)]
pub struct WindowInfo {
    pub hwnd: usize,
    pub title: String,
    pub exe: String,
    pub origin: (i32, i32),
    pub width: usize,
    pub height: usize,
}

fn config_path() -> PathBuf {
    Config::path(CONFIG_FILE)
}

fn load_config() -> io::Result<CaptureConfig> {
    let path = config_path();
    if !path.exists() {
        return Ok(CaptureConfig::default());
    }
    let text = fs::read_to_string(path)?;
    toml::from_str(&text).map_err(io_other)
}

/// Returns true when a non-empty allow-list exists.
pub fn is_configured() -> bool {
    matches!(load_config(), Ok(cfg) if !cfg.apps.is_empty())
}

static WINDOW_MODE_ENABLED: AtomicBool = AtomicBool::new(true);
static SELECTED_HWND: AtomicU64 = AtomicU64::new(0);

/// Whether the controlled side should capture a window instead of the whole
/// system. Controlled by `WindowSelect` from the controller.
pub fn is_window_mode_enabled() -> bool {
    WINDOW_MODE_ENABLED.load(Ordering::Relaxed)
}

pub fn set_window_mode(enabled: bool) {
    WINDOW_MODE_ENABLED.store(enabled, Ordering::Relaxed);
    if !enabled {
        SELECTED_HWND.store(0, Ordering::Relaxed);
    }
}

pub fn set_selected_hwnd(hwnd: u64) {
    SELECTED_HWND.store(hwnd, Ordering::Relaxed);
    WINDOW_MODE_ENABLED.store(hwnd != 0, Ordering::Relaxed);
}

pub fn selected_hwnd() -> u64 {
    SELECTED_HWND.load(Ordering::Relaxed)
}

fn filter_windows(cfg: &CaptureConfig) -> io::Result<Vec<WindowInfo>> {
    let windows = Window::enumerate().map_err(io_other)?;
    let mut out = Vec::new();
    for window in windows {
        if !cfg.apps.iter().any(|rule| rule.matches(&window)) {
            continue;
        }
        let info = match window_info(&window) {
            Some(info) => info,
            None => continue,
        };
        out.push(info);
    }
    Ok(out)
}

/// Builds a `WindowInfo` from a window using its visible frame bounds.
///
/// `GetWindowRect` includes the invisible resize borders DWM adds around
/// top-level windows; Windows Graphics Capture only captures the visible
/// frame, so use `extended_frame_bounds` to keep origin and size in sync
/// with the frames that actually arrive.
fn window_info(window: &Window) -> Option<WindowInfo> {
    let rect = window
        .extended_frame_bounds()
        .or_else(|_| window.rect())
        .ok()?;
    let width = (rect.right - rect.left).max(0) as usize;
    let height = (rect.bottom - rect.top).max(0) as usize;
    if width == 0 || height == 0 {
        return None;
    }
    Some(WindowInfo {
        hwnd: window.as_raw_hwnd() as usize,
        title: window.title().unwrap_or_default(),
        exe: window.process_name().unwrap_or_default(),
        origin: (rect.left, rect.top),
        width,
        height,
    })
}

/// Lists all windows currently allowed by the local config.
/// If no allow-list is configured, every visible window is a candidate so the
/// feature works out of the box without any manual configuration.
pub fn list_candidates() -> io::Result<Vec<WindowInfo>> {
    let cfg = load_config()?;
    if cfg.apps.is_empty() {
        return list_all_windows();
    }
    filter_windows(&cfg)
}

/// Lists every visible top-level window, regardless of configuration.
fn list_all_windows() -> io::Result<Vec<WindowInfo>> {
    let windows = Window::enumerate().map_err(io_other)?;
    let mut out = Vec::new();
    for window in windows {
        // Minimized windows cannot be captured (Windows Graphics Capture yields
        // black frames for them), and untitled/system windows are noise in the picker.
        if window.is_minimized() {
            continue;
        }
        let info = match window_info(&window) {
            Some(info) => info,
            None => continue,
        };
        if info.title.is_empty() || info.exe.eq_ignore_ascii_case("rustdesk.exe") {
            continue;
        }
        out.push(info);
    }
    Ok(out)
}

/// Finds a window info by its hwnd among all visible windows.
fn find_window_by_hwnd(hwnd: u64) -> io::Result<WindowInfo> {
    list_all_windows()?
        .into_iter()
        .find(|c| c.hwnd as u64 == hwnd)
        .ok_or_else(|| {
            io::Error::new(
                ErrorKind::NotFound,
                format!("window hwnd={} is no longer available", hwnd),
            )
        })
}

#[derive(Default)]
struct FrameSlot {
    data: Vec<u8>,
    width: usize,
    height: usize,
    generation: u64,
}

struct Shared {
    slot: Mutex<FrameSlot>,
    cv: Condvar,
}

impl Shared {
    fn new() -> Self {
        Self {
            slot: Mutex::new(FrameSlot::default()),
            cv: Condvar::new(),
        }
    }
}

struct FrameHandler {
    shared: Arc<Shared>,
}

impl GraphicsCaptureApiHandler for FrameHandler {
    type Flags = Arc<Shared>;
    type Error = HandlerError;

    fn new(ctx: Context<Self::Flags>) -> Result<Self, Self::Error> {
        Ok(Self {
            shared: ctx.flags,
        })
    }

    fn on_frame_arrived(
        &mut self,
        frame: &mut CaptureFrame,
        _capture_control: InternalCaptureControl,
    ) -> Result<(), Self::Error> {
        let width = frame.width() as usize;
        let height = frame.height() as usize;

        let buffer = frame.buffer().map_err(|e| Box::new(e) as HandlerError)?;
        let mut scratch = Vec::new();
        let data = buffer.as_nopadding_buffer(&mut scratch).to_vec();

        let mut slot = self.shared.slot.lock().unwrap();
        slot.data = data;
        slot.width = width;
        slot.height = height;
        slot.generation = slot.generation.wrapping_add(1);
        drop(slot);
        self.shared.cv.notify_all();

        Ok(())
    }
}

/// Captures one allowed application window instead of a whole monitor.
pub struct CapturerWindow {
    shared: Arc<Shared>,
    _capture: Option<Capture>,
    data: Vec<u8>,
    width: usize,
    height: usize,
    origin: (i32, i32),
    last_generation: u64,
}

impl CapturerWindow {
    /// Captures the configured window whose title contains `title`.
    /// The window must still be in the local allow-list.
    pub fn new(title: &str) -> io::Result<Self> {
        let info = list_candidates()?
            .into_iter()
            .find(|c| c.title.contains(title))
            .ok_or_else(|| {
                io::Error::new(
                    ErrorKind::NotFound,
                    format!("window '{}' is not in window_capture.toml allow-list", title),
                )
            })?;
        Self::from_info(info)
    }

    /// Chooses a configured window automatically:
    /// 1. `selected_title` from config
    /// 2. `RUSTDESK_WINDOW_TITLE` environment variable (development override)
    /// 3. the only candidate if exactly one window is available
    pub fn new_auto() -> io::Result<Self> {
        // If the user picked a specific window, capture exactly that one.
        let hwnd = selected_hwnd();
        if hwnd != 0 {
            return Self::from_info(find_window_by_hwnd(hwnd)?);
        }

        let cfg = load_config()?;
        // No allow-list: fall back to the only visible window, if there is one.
        let mut candidates = if cfg.apps.is_empty() {
            list_all_windows()?
        } else {
            filter_windows(&cfg)?
        };
        if candidates.is_empty() {
            return Err(io::Error::new(
                ErrorKind::NotFound,
                "no window is currently open",
            ));
        }

        let preferred = if !cfg.selected_title.is_empty() {
            Some(cfg.selected_title.clone())
        } else {
            std::env::var("RUSTDESK_WINDOW_TITLE").ok().filter(|s| !s.is_empty())
        };

        let info = if let Some(title) = preferred {
            candidates
                .into_iter()
                .find(|c| c.title.contains(&title))
                .ok_or_else(|| {
                    io::Error::new(
                        ErrorKind::NotFound,
                        format!("configured window '{}' is not open", title),
                    )
                })?
        } else if candidates.len() == 1 {
            candidates.remove(0)
        } else {
            return Err(io::Error::new(
                ErrorKind::InvalidData,
                format!(
                    "{} allowed windows are open; set selected_title in window_capture.toml",
                    candidates.len()
                ),
            ));
        };

        Self::from_info(info)
    }

    fn from_info(info: WindowInfo) -> io::Result<Self> {
        let window = Window::from_raw_hwnd(info.hwnd as *mut c_void);
        Self::start_capture(window, info.origin, info.width, info.height)
    }

    fn start_capture(
        window: Window,
        origin: (i32, i32),
        width: usize,
        height: usize,
    ) -> io::Result<Self> {
        if width == 0 || height == 0 {
            return Err(io::Error::new(
                ErrorKind::InvalidData,
                "target window has zero size",
            ));
        }

        // Focus the target window: remote keyboard input follows the foreground
        // window, and clicks must land on this window rather than on whatever
        // happens to cover it.
        window.bring_to_front();

        let shared = Arc::new(Shared::new());
        // Exclude secondary windows so the captured picture shows ONLY the target
        // window's own content (no overlapping apps, no desktop behind it), and
        // don't draw the yellow capture border. Fall back to defaults on systems
        // that don't support these session options.
        let attempt = |secondary: SecondaryWindowSettings, border: DrawBorderSettings| {
            let settings = Settings::new(
                window,
                CursorCaptureSettings::WithoutCursor,
                border,
                secondary,
                MinimumUpdateIntervalSettings::Default,
                DirtyRegionSettings::Default,
                ColorFormat::Bgra8,
                shared.clone(),
            );
            FrameHandler::start_free_threaded(settings).map_err(io_other)
        };
        let capture = match attempt(SecondaryWindowSettings::Exclude, DrawBorderSettings::WithoutBorder) {
            Ok(c) => c,
            Err(err) => {
                log::warn!("window capture options unsupported, fallback to defaults: {err}");
                attempt(SecondaryWindowSettings::Default, DrawBorderSettings::Default)?
            }
        };

        let deadline = Instant::now() + Duration::from_secs(5);
        let mut slot = shared.slot.lock().unwrap();
        while slot.generation == 0 {
            let now = Instant::now();
            if now >= deadline {
                drop(slot);
                let _ = capture.stop();
                return Err(io::Error::new(
                    ErrorKind::TimedOut,
                    "timed out waiting for first window frame",
                ));
            }
            let (guard, _) = shared.cv.wait_timeout(slot, deadline - now).unwrap();
            slot = guard;
        }
        // The first frame reports the exact capture surface size. Use it instead
        // of the requested window rect so the encoder is created with the same
        // dimensions as the frames that will actually be delivered.
        let frame_width = if slot.width > 0 { slot.width } else { width };
        let frame_height = if slot.height > 0 { slot.height } else { height };
        drop(slot);

        Ok(Self {
            shared,
            _capture: Some(capture),
            data: Vec::new(),
            width: frame_width,
            height: frame_height,
            origin,
            last_generation: 0,
        })
    }

    /// Screen coordinates of the window's top-left corner.
    pub fn origin(&self) -> (i32, i32) {
        self.origin
    }

    pub fn width(&self) -> usize {
        self.width
    }

    pub fn height(&self) -> usize {
        self.height
    }
}

impl TraitCapturer for CapturerWindow {
    fn frame<'a>(&'a mut self, timeout: Duration) -> io::Result<Frame<'a>> {
        let deadline = Instant::now() + timeout;
        let mut slot = self.shared.slot.lock().unwrap();

        while slot.generation == self.last_generation {
            let now = Instant::now();
            if now >= deadline {
                return Err(ErrorKind::WouldBlock.into());
            }
            let (guard, _) = shared_wait(&self.shared.cv, slot, deadline - now);
            slot = guard;
        }

        self.data.clone_from(&slot.data);
        self.width = slot.width;
        self.height = slot.height;
        self.last_generation = slot.generation;
        drop(slot);

        Ok(Frame::PixelBuffer(PixelBuffer::with_BGRA(
            &self.data, self.width, self.height,
        )))
    }

    fn is_gdi(&self) -> bool {
        false
    }

    fn set_gdi(&mut self) -> bool {
        false
    }

    #[cfg(feature = "vram")]
    fn device(&self) -> AdapterDevice {
        AdapterDevice::default()
    }

    #[cfg(feature = "vram")]
    fn set_output_texture(&mut self, _texture: bool) {}
}

impl Drop for CapturerWindow {
    fn drop(&mut self) {
        if let Some(capture) = self._capture.take() {
            let _ = capture.stop();
        }
    }
}

fn shared_wait<'a>(
    cv: &Condvar,
    guard: std::sync::MutexGuard<'a, FrameSlot>,
    timeout: Duration,
) -> (std::sync::MutexGuard<'a, FrameSlot>, std::sync::WaitTimeoutResult) {
    cv.wait_timeout(guard, timeout).unwrap()
}

fn io_other<E: std::fmt::Display>(e: E) -> io::Error {
    io::Error::new(ErrorKind::Other, e.to_string())
}
