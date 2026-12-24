use std::time::Duration;
use tokio::sync::watch;

pub fn start(
    view_only: bool,
    detect: fn() -> bool,
    reply: impl Fn(u32, bool) + Send + 'static,
) -> Option<watch::Sender<u32>> {
    if view_only {
        return None;
    }
    // Keep at most one probe in flight and only the latest pending tap.
    let (tx, mut requests) = watch::channel(0);
    tokio::spawn(async move {
        while requests.changed().await.is_ok() {
            let id = *requests.borrow_and_update();
            // Some applications expose the focused editor after processing the click.
            let mut editable = false;
            for delay in [100, 150] {
                tokio::time::sleep(Duration::from_millis(delay)).await;
                if requests.has_changed().unwrap_or(true) {
                    break;
                }
                editable = tokio::task::spawn_blocking(detect).await.unwrap_or(false);
                if editable || requests.has_changed().unwrap_or(true) {
                    break;
                }
            }
            if !requests.has_changed().unwrap_or(true) {
                reply(id, editable);
            }
        }
    });
    Some(tx)
}

fn editable(edit_control: bool, read_only: Option<bool>, caret: bool) -> bool {
    read_only.map_or(edit_control || caret, |read_only| !read_only)
}

#[cfg(windows)]
pub fn detect() -> bool {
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
    unsafe fn automation_focus(caret: bool) -> windows::core::Result<bool> {
        let automation: IUIAutomation2 =
            CoCreateInstance(&CUIAutomation8, None, CLSCTX_INPROC_SERVER)?;
        automation.SetConnectionTimeout(200)?;
        automation.SetTransactionTimeout(200)?;
        let field = automation.GetFocusedElement()?;
        if !field.CurrentIsEnabled()?.as_bool() {
            return Ok(false);
        }
        let role = field.CurrentControlType()?;
        let edit = role == UIA_EditControlTypeId;
        if !edit && role != UIA_DocumentControlTypeId {
            return Ok(caret);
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
            return caret;
        }
        let result = automation_focus(caret);
        CoUninitialize();
        result.unwrap_or(caret)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::sync::mpsc;

    #[test]
    fn read_only_wins_over_edit_role_and_native_caret() {
        assert!(!editable(true, Some(true), true));
        assert!(editable(false, Some(false), false));
        assert!(editable(true, None, false));
        assert!(editable(false, None, true));
        assert!(!editable(false, None, false));
    }

    #[test]
    fn view_only_session_cannot_request_focus() {
        assert!(start(true, || true, |_, _| {}).is_none());
    }

    #[tokio::test]
    async fn delayed_focus_opens_keyboard_for_the_same_tap() {
        use std::sync::atomic::{AtomicBool, Ordering};

        static FOCUSED: AtomicBool = AtomicBool::new(false);
        let (tx, mut rx) = mpsc::unbounded_channel();
        let queries = start(
            false,
            || FOCUSED.swap(true, Ordering::Relaxed),
            move |id, editable| tx.send((id, editable)).unwrap(),
        )
        .unwrap();
        queries.send(7).unwrap();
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
            || true,
            move |id, editable| {
                tx.send((id, editable)).unwrap();
            },
        )
        .unwrap();
        queries.send(1).unwrap();
        tokio::task::yield_now().await;
        queries.send(2).unwrap();
        let reply = tokio::time::timeout(std::time::Duration::from_secs(2), rx.recv())
            .await
            .unwrap();
        assert_eq!(reply, Some((2, true)));
    }
}
