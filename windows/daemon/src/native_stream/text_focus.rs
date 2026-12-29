use super::capture::CaptureRect;
use std::time::{Duration, Instant};
use tokio::sync::watch;

// Empty composers may place the caret well to the left of the tap.
pub fn caret_region(area: CaptureRect, x: f32, y: f32) -> Option<CaptureRect> {
    if !area.is_valid() || !(0.0..=1.0).contains(&x) || !(0.0..=1.0).contains(&y) {
        return None;
    }
    let x = ((x * area.width as f32) as i32).min(area.width - 1);
    let y = ((y * area.height as f32) as i32).min(area.height - 1);
    let left = (x - 600).max(0);
    let top = (y - 100).max(0);
    Some(CaptureRect {
        left: area.left + left,
        top: area.top + top,
        width: (x + 96).min(area.width) - left,
        height: (y + 60).min(area.height) - top,
    })
}

#[derive(Default)]
struct Blink {
    edge: Option<(usize, usize, usize, bool, u64)>,
}

impl Blink {
    fn observe(&mut self, before: &[u8], after: &[u8], stride: usize, ms: u64) -> bool {
        let (mut left, mut right, mut top, mut bottom) = (stride, 0, usize::MAX, 0);
        let (mut count, mut balance) = (0usize, 0i32);
        for (index, (old, new)) in before
            .chunks_exact(4)
            .zip(after.chunks_exact(4))
            .enumerate()
        {
            let luma = |p: &[u8]| p[0] as i32 + 2 * p[1] as i32 + p[2] as i32;
            let delta = luma(new) - luma(old);
            if delta.abs() < 4 * 24 {
                continue;
            }
            let (x, y) = (index % stride, index / stride);
            left = left.min(x);
            right = right.max(x);
            top = top.min(y);
            bottom = y;
            if right - left >= 5 || bottom - top >= 64 {
                self.edge = None;
                return false;
            }
            count += 1;
            balance += delta.signum();
        }
        if count == 0 {
            return false;
        }
        let (width, height) = (right - left + 1, bottom - top + 1);
        if height < 8
            || height < 4 * width
            || count * 2 < width * height
            || balance.unsigned_abs() as usize * 5 < count * 4
        {
            self.edge = None;
            return false;
        }
        let brighter = balance > 0;
        self.edge
            .replace((left, top, height, brighter, ms))
            .is_some_and(|(x, y, h, up, t)| {
                up != brighter
                    && (220..=850).contains(&(ms - t))
                    && x.abs_diff(left) <= 1
                    && y.abs_diff(top) <= 2
                    && h.abs_diff(height) <= 3
            })
    }
}

// None cancels the previous tap. A query without a region only checks Windows focus.
pub type Query = Option<(u32, Option<CaptureRect>)>;

pub fn start(
    view_only: bool,
    detect: fn() -> Option<bool>,
    sample: fn(CaptureRect) -> Option<Vec<u8>>,
    reply: impl Fn(u32, bool) + Send + 'static,
) -> Option<watch::Sender<Query>> {
    if view_only {
        return None;
    }
    let (tx, mut requests) = watch::channel::<Query>(None);
    tokio::spawn(async move {
        while requests.changed().await.is_ok() {
            let Some((id, region)) = *requests.borrow_and_update() else {
                continue;
            };
            let mut last = None::<Vec<u8>>;
            let mut blink = Blink::default();
            let start = Instant::now();
            let mut editable = false;
            // Leave headroom for the round trip within the viewer's two-second deadline.
            for attempt in 0..12 {
                let delay = Duration::from_millis(if attempt == 0 { 100 } else { 125 });
                if start.elapsed() + delay > Duration::from_millis(1550) {
                    break;
                }
                tokio::time::sleep(delay).await;
                if requests.has_changed().unwrap_or(true) {
                    break;
                }
                if attempt < 2 {
                    let focus = tokio::task::spawn_blocking(detect).await.unwrap_or(None);
                    if requests.has_changed().unwrap_or(true) {
                        break;
                    }
                    if focus == Some(true) {
                        editable = true;
                        break;
                    }
                    // A disabled or read-only control takes precedence over pixel changes.
                    if focus == Some(false) || region.is_none() {
                        if attempt == 0 {
                            continue;
                        }
                        break;
                    }
                }
                let Some(rect) = region else { break };
                let frame = tokio::task::spawn_blocking(move || sample(rect))
                    .await
                    .ok()
                    .flatten();
                let Some(frame) = frame else {
                    if attempt == 0 {
                        continue;
                    }
                    break;
                };
                if let Some(old) = last.as_ref() {
                    if blink.observe(
                        old,
                        &frame,
                        rect.width as usize,
                        start.elapsed().as_millis() as u64,
                    ) {
                        editable = true;
                        break;
                    }
                }
                last = Some(frame);
            }
            if !requests.has_changed().unwrap_or(true) {
                reply(id, editable);
            }
        }
    });
    Some(tx)
}

fn editable(edit_control: bool, read_only: Option<bool>, caret: bool) -> Option<bool> {
    read_only
        .map(|v| !v)
        .or_else(|| (edit_control || caret).then_some(true))
}

#[cfg(windows)]
pub fn detect() -> Option<bool> {
    use windows::Win32::System::Com::{
        CoCreateInstance, CoInitializeEx, CoUninitialize, CLSCTX_INPROC_SERVER,
        COINIT_MULTITHREADED,
    };
    use windows::Win32::UI::Accessibility::{
        CUIAutomation8, IUIAutomation2, IUIAutomationValuePattern, UIA_DocumentControlTypeId,
        UIA_EditControlTypeId, UIA_ValuePatternId,
    };
    use windows::Win32::UI::WindowsAndMessaging::{GetGUIThreadInfo, GUITHREADINFO};

    // Browser editors may draw their own caret. Inspect only role and editability,
    // never the field's name, text, or current value.
    unsafe fn automation_focus(caret: bool) -> windows::core::Result<Option<bool>> {
        let automation: IUIAutomation2 =
            CoCreateInstance(&CUIAutomation8, None, CLSCTX_INPROC_SERVER)?;
        automation.SetConnectionTimeout(200)?;
        automation.SetTransactionTimeout(200)?;
        let field = automation.GetFocusedElement()?;
        if !field.CurrentIsEnabled()?.as_bool() {
            return Ok(Some(false));
        }
        let role = field.CurrentControlType()?;
        let edit = role == UIA_EditControlTypeId;
        if !edit && role != UIA_DocumentControlTypeId {
            return Ok(caret.then_some(true));
        }
        let read_only = field
            .GetCurrentPatternAs::<IUIAutomationValuePattern>(UIA_ValuePatternId)
            .and_then(|pattern| pattern.CurrentIsReadOnly())
            .ok()
            .map(|value| value.as_bool());
        Ok(editable(edit, read_only, caret))
    }

    unsafe {
        let mut gui = GUITHREADINFO {
            cbSize: std::mem::size_of::<GUITHREADINFO>() as u32,
            ..Default::default()
        };
        let caret = GetGUIThreadInfo(0, &mut gui).is_ok()
            && !gui.hwndCaret.is_invalid()
            && gui.hwndCaret == gui.hwndFocus;
        if CoInitializeEx(None, COINIT_MULTITHREADED).is_err() {
            return caret.then_some(true);
        }
        let result = automation_focus(caret);
        CoUninitialize();
        result.unwrap_or_else(|_| caret.then_some(true))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::sync::mpsc;

    fn frame(x: usize, width: usize, height: usize) -> Vec<u8> {
        let mut pixels = vec![200; 64 * 80 * 4];
        for y in 8..8 + height {
            for col in x..x + width {
                let i = (y * 64 + col) * 4;
                pixels[i..i + 3].fill(25);
            }
        }
        pixels
    }

    #[test]
    fn blink_requires_two_opposite_transitions_at_the_same_location() {
        let blank = frame(0, 0, 0);
        for (width, height, delay, expected) in [
            (1, 16, 500, true),
            (3, 32, 560, true),
            (1, 16, 80, false),
            (14, 16, 500, false),
            (1, 70, 500, false),
            (0, 0, 500, false),
        ] {
            let mut blink = Blink::default();
            let line = frame(18, width, height);
            assert!(!blink.observe(&blank, &line, 64, 100));
            assert!(!blink.observe(&line, &line, 64, 140));
            assert_eq!(blink.observe(&line, &blank, 64, 100 + delay), expected);
        }
        let mut blink = Blink::default();
        assert!(!blink.observe(&blank, &frame(18, 2, 20), 64, 100));
        assert!(!blink.observe(&frame(35, 2, 20), &blank, 64, 600));
    }

    #[test]
    fn tap_stays_inside_the_shared_monitor() {
        let area = CaptureRect {
            left: -1920,
            top: 120,
            width: 1920,
            height: 1080,
        };
        let crop = caret_region(area, 0.0, 0.0).unwrap();
        assert_eq!((crop.left, crop.top), (-1920, 120));
        let crop = caret_region(area, 1.0, 1.0).unwrap();
        assert_eq!((crop.left + crop.width, crop.top + crop.height), (0, 1200));
        assert!(caret_region(area, f32::NAN, 0.0).is_none());
    }

    #[test]
    fn read_only_wins_over_edit_role_and_native_caret() {
        assert_eq!(editable(true, Some(true), true), Some(false));
        assert_eq!(editable(false, Some(false), false), Some(true));
        assert_eq!(editable(true, None, false), Some(true));
        assert_eq!(editable(false, None, true), Some(true));
        assert_eq!(editable(false, None, false), None);
    }

    #[test]
    fn view_only_session_cannot_request_focus() {
        assert!(start(true, || Some(true), |_| None, |_, _| {}).is_none());
    }

    #[tokio::test]
    async fn custom_editor_blink_replies_before_viewer_timeout() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        static SAMPLES: AtomicUsize = AtomicUsize::new(0);
        let (tx, mut rx) = mpsc::unbounded_channel();
        let queries = start(
            false,
            || None,
            |_| {
                let i = SAMPLES.fetch_add(1, Ordering::Relaxed);
                Some(frame(10, if (2..6).contains(&i) { 0 } else { 2 }, 19))
            },
            move |id, editable| tx.send((id, editable)).unwrap(),
        )
        .unwrap();
        let region = CaptureRect {
            width: 64,
            height: 80,
            ..Default::default()
        };
        queries.send(Some((42, Some(region)))).unwrap();
        let reply = tokio::time::timeout(Duration::from_millis(1800), rx.recv())
            .await
            .unwrap();
        assert_eq!(reply, Some((42, true)));
    }

    #[tokio::test]
    async fn read_only_and_missing_taps_skip_pixel_sampling() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        static SAMPLES: AtomicUsize = AtomicUsize::new(0);
        let region = CaptureRect {
            width: 64,
            height: 80,
            ..Default::default()
        };
        for (detect, tap) in [
            ((|| Some(false)) as fn() -> Option<bool>, Some(region)),
            (|| None, None),
        ] {
            let (tx, mut rx) = mpsc::unbounded_channel();
            let queries = start(
                false,
                detect,
                |_| {
                    SAMPLES.fetch_add(1, Ordering::Relaxed);
                    None
                },
                move |id, editable| tx.send((id, editable)).unwrap(),
            )
            .unwrap();
            queries.send(Some((8, tap))).unwrap();
            assert_eq!(
                tokio::time::timeout(Duration::from_secs(2), rx.recv())
                    .await
                    .unwrap(),
                Some((8, false))
            );
        }
        assert_eq!(SAMPLES.load(Ordering::Relaxed), 0);
    }

    #[tokio::test]
    async fn delayed_focus_opens_keyboard_for_the_same_tap() {
        use std::sync::atomic::{AtomicBool, Ordering};

        static FOCUSED: AtomicBool = AtomicBool::new(false);
        let (tx, mut rx) = mpsc::unbounded_channel();
        let queries = start(
            false,
            || FOCUSED.swap(true, Ordering::Relaxed).then_some(true),
            |_| None,
            move |id, editable| tx.send((id, editable)).unwrap(),
        )
        .unwrap();
        queries.send(Some((7, None))).unwrap();
        let reply = tokio::time::timeout(Duration::from_secs(2), rx.recv())
            .await
            .unwrap();
        assert_eq!(reply, Some((7, true)));
    }

    #[tokio::test]
    async fn rapid_taps_reply_only_to_the_latest_request() {
        let (tx, mut rx) = mpsc::unbounded_channel();
        let queries = start(
            false,
            || Some(true),
            |_| None,
            move |id, editable| {
                tx.send((id, editable)).unwrap();
            },
        )
        .unwrap();
        queries.send(Some((1, None))).unwrap();
        tokio::task::yield_now().await;
        queries.send(Some((2, None))).unwrap();
        let reply = tokio::time::timeout(std::time::Duration::from_secs(2), rx.recv())
            .await
            .unwrap();
        assert_eq!(reply, Some((2, true)));
    }
}
