use std::collections::{HashMap, HashSet};
use std::io::Write;
use std::process::{Child, ChildStdin, Command, Stdio};

use anyhow::Result;
use rdev::Button;

use crate::cli::{OverlayPosition, OverlayUiArgs};
use crate::protocol::{KeyAction, ModifierFlags, WireEvent};

const MAX_VISIBLE_KEYS: usize = 6;

pub(crate) struct InputOverlay {
    enabled: bool,
    state: OverlayState,
    child: Option<Child>,
    stdin: Option<ChildStdin>,
}

impl InputOverlay {
    pub(crate) fn start(enabled: bool, position: OverlayPosition, idle_ms: u64) -> Self {
        if !enabled {
            return Self::disabled();
        }

        let mut command = match std::env::current_exe() {
            Ok(path) => Command::new(path),
            Err(err) => {
                tracing::warn!("input overlay disabled: unable to locate executable: {err}");
                return Self::disabled();
            }
        };

        command
            .arg("overlay-ui")
            .arg("--position")
            .arg(position.as_str())
            .arg("--idle-ms")
            .arg(idle_ms.to_string())
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::null());

        match command.spawn() {
            Ok(mut child) => {
                let stdin = child.stdin.take();
                if stdin.is_none() {
                    tracing::warn!("input overlay disabled: helper stdin unavailable");
                    let _ = child.kill();
                    let _ = child.wait();
                    return Self::disabled();
                }
                Self {
                    enabled: true,
                    state: OverlayState::default(),
                    child: Some(child),
                    stdin,
                }
            }
            Err(err) => {
                tracing::warn!("input overlay disabled: failed to start helper: {err}");
                Self::disabled()
            }
        }
    }

    pub(crate) fn on_wire_event(&mut self, event: &WireEvent) {
        if !self.enabled {
            return;
        }
        if self.state.apply_wire_event(event) {
            self.send_line(&self.state.render_text(MAX_VISIBLE_KEYS));
        }
    }

    pub(crate) fn clear(&mut self) {
        if !self.enabled {
            return;
        }
        if self.state.clear() {
            self.send_line("HIDE");
        }
    }

    fn send_line(&mut self, line: &str) {
        let Some(stdin) = self.stdin.as_mut() else {
            self.enabled = false;
            return;
        };
        if writeln!(stdin, "{line}").is_err() || stdin.flush().is_err() {
            tracing::warn!("input overlay helper disconnected; disabling overlay");
            self.enabled = false;
            self.stdin = None;
            if let Some(mut child) = self.child.take() {
                let _ = child.kill();
                let _ = child.wait();
            }
        }
    }

    fn disabled() -> Self {
        Self {
            enabled: false,
            state: OverlayState::default(),
            child: None,
            stdin: None,
        }
    }
}

impl Drop for InputOverlay {
    fn drop(&mut self) {
        self.stdin.take();
        if let Some(mut child) = self.child.take() {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

#[derive(Default)]
struct OverlayState {
    pressed_buttons: HashSet<Button>,
    semantic_keys: HashMap<String, String>,
    semantic_modifiers: ModifierFlags,
}

impl OverlayState {
    fn apply_wire_event(&mut self, event: &WireEvent) -> bool {
        match event {
            WireEvent::Key {
                action,
                key,
                modifiers,
            } => {
                let modifiers_changed = &self.semantic_modifiers != modifiers;
                self.semantic_modifiers = modifiers.clone();
                if is_modifier_logical_label(&key.logical) {
                    return modifiers_changed;
                }
                let identity = wire_key_identity(key.physical_code, &key.logical);
                match action {
                    KeyAction::Down | KeyAction::Repeat => {
                        self.semantic_keys
                            .insert(identity, display_key_label(&key.logical));
                        true
                    }
                    KeyAction::Up => {
                        self.semantic_keys.remove(&identity).is_some() || modifiers_changed
                    }
                }
            }
            WireEvent::MouseButton { button, pressed } => {
                let button = match *button {
                    1 => Button::Left,
                    2 => Button::Middle,
                    3 => Button::Right,
                    value => Button::Unknown(value),
                };
                if *pressed {
                    self.pressed_buttons.insert(button)
                } else {
                    self.pressed_buttons.remove(&button)
                }
            }
            WireEvent::Wheel { .. } => false,
        }
    }

    fn clear(&mut self) -> bool {
        let changed = !(self.pressed_buttons.is_empty()
            && self.semantic_keys.is_empty()
            && self.semantic_modifiers == ModifierFlags::default());
        self.pressed_buttons.clear();
        self.semantic_keys.clear();
        self.semantic_modifiers = ModifierFlags::default();
        changed
    }

    fn render_text(&self, max_visible_keys: usize) -> String {
        let mouse = format!(
            "Mouse  {} {} {}",
            chip(self.pressed_buttons.contains(&Button::Left), "LMB"),
            chip(self.pressed_buttons.contains(&Button::Right), "RMB"),
            chip(self.pressed_buttons.contains(&Button::Middle), "MMB")
        );
        let modifiers = format!(
            "Mods   {} {} {} {}",
            chip(self.meta_down(), "CMD"),
            chip(self.ctrl_down(), "CTRL"),
            chip(self.alt_down(), "ALT"),
            chip(self.shift_down(), "SHIFT")
        );

        let mut labels = self.semantic_keys.values().cloned().collect::<Vec<_>>();
        labels.sort_unstable();

        let keys = if labels.is_empty() {
            "Keys   (none)".to_string()
        } else {
            let visible = labels
                .iter()
                .take(max_visible_keys)
                .map(|label| format!("[{}]", label))
                .collect::<Vec<_>>()
                .join(" ");
            let overflow = labels.len().saturating_sub(max_visible_keys);
            if overflow == 0 {
                format!("Keys   {}", visible)
            } else {
                format!("Keys   {} [+{}]", visible, overflow)
            }
        };

        format!("{mouse} | {modifiers} | {keys}")
    }

    fn shift_down(&self) -> bool {
        self.semantic_modifiers.left_shift || self.semantic_modifiers.right_shift
    }

    fn ctrl_down(&self) -> bool {
        self.semantic_modifiers.left_control || self.semantic_modifiers.right_control
    }

    fn alt_down(&self) -> bool {
        self.semantic_modifiers.left_alt || self.semantic_modifiers.right_alt
    }

    fn meta_down(&self) -> bool {
        self.semantic_modifiers.left_meta || self.semantic_modifiers.right_meta
    }
}

fn wire_key_identity(physical_code: Option<u16>, logical: &str) -> String {
    physical_code
        .map(|code| format!("physical:{code}"))
        .unwrap_or_else(|| format!("logical:{logical}"))
}

fn is_modifier_logical_label(logical: &str) -> bool {
    let logical = logical.strip_prefix("Key::").unwrap_or(logical);
    matches!(
        logical,
        "ShiftLeft"
            | "ShiftRight"
            | "ControlLeft"
            | "ControlRight"
            | "Alt"
            | "AltGr"
            | "MetaLeft"
            | "MetaRight"
    )
}

fn display_key_label(logical: &str) -> String {
    let logical = logical.strip_prefix("Key::").unwrap_or(logical);
    if let Some(letter) = logical.strip_prefix("Key")
        && letter.len() == 1
    {
        return letter.to_ascii_uppercase();
    }
    if let Some(number) = logical.strip_prefix("Num")
        && number.len() == 1
    {
        return number.to_string();
    }
    match logical {
        "Return" => "ENTER".to_string(),
        "Space" => "SPACE".to_string(),
        "Tab" => "TAB".to_string(),
        "Escape" => "ESC".to_string(),
        "Backspace" => "BACKSPACE".to_string(),
        "Delete" => "DELETE".to_string(),
        "UpArrow" => "UP".to_string(),
        "DownArrow" => "DOWN".to_string(),
        "LeftArrow" => "LEFT".to_string(),
        "RightArrow" => "RIGHT".to_string(),
        _ => logical.to_ascii_uppercase(),
    }
}

fn chip(active: bool, label: &str) -> String {
    if active {
        format!("[{label}]")
    } else {
        format!(" {label} ")
    }
}

#[cfg(target_os = "macos")]
mod ui {
    use anyhow::{Context, Result};
    use cocoa::appkit::{NSApp, NSApplication, NSApplicationActivationPolicyAccessory};
    use cocoa::base::{NO, YES, id, nil};
    use cocoa::foundation::{
        NSAutoreleasePool, NSDate, NSDefaultRunLoopMode, NSPoint, NSRect, NSSize, NSString,
    };
    use objc::{class, msg_send, sel, sel_impl};
    use std::io::{self, BufRead};
    use std::sync::mpsc::{self, RecvTimeoutError};
    use std::thread;
    use std::time::{Duration, Instant};

    use crate::cli::{OverlayPosition, OverlayUiArgs};

    struct AutoreleasePoolGuard(id);

    impl AutoreleasePoolGuard {
        unsafe fn new() -> Self {
            Self(unsafe { NSAutoreleasePool::new(nil) })
        }
    }

    impl Drop for AutoreleasePoolGuard {
        fn drop(&mut self) {
            unsafe {
                self.0.drain();
            }
        }
    }

    pub(crate) fn run(args: OverlayUiArgs) -> Result<()> {
        unsafe {
            let _outer_pool = AutoreleasePoolGuard::new();
            let app = NSApp();
            app.setActivationPolicy_(NSApplicationActivationPolicyAccessory);

            let backend = {
                let _setup_pool = AutoreleasePoolGuard::new();
                OverlayBackend::new(args.position)
                    .context("failed to create overlay window on main thread")?
            };
            let idle = Duration::from_millis(args.idle_ms.max(1));
            let mut visible = false;
            let mut last_activity = Instant::now();

            let (line_tx, line_rx) = mpsc::channel::<String>();
            thread::spawn(move || {
                let stdin = io::stdin();
                for line in stdin.lock().lines() {
                    let Ok(line) = line else {
                        break;
                    };
                    if line_tx.send(line).is_err() {
                        break;
                    }
                }
            });

            loop {
                let received = line_rx.recv_timeout(Duration::from_millis(50));
                let _iter_pool = AutoreleasePoolGuard::new();
                match received {
                    Ok(line) => {
                        if line == "HIDE" {
                            backend.hide();
                            visible = false;
                        } else if !line.trim().is_empty() {
                            backend.set_text(&line);
                            backend.show();
                            visible = true;
                            last_activity = Instant::now();
                        }
                    }
                    Err(RecvTimeoutError::Timeout) => {}
                    Err(RecvTimeoutError::Disconnected) => break,
                }

                if visible && last_activity.elapsed() >= idle {
                    backend.hide();
                    visible = false;
                }

                pump_app_events(app);
            }

            backend.close();
            Ok(())
        }
    }

    unsafe fn pump_app_events(app: id) {
        let date = unsafe { NSDate::distantPast(nil) };
        let mode = unsafe { NSDefaultRunLoopMode };
        let event: id = msg_send![
            app,
            nextEventMatchingMask:u64::MAX
            untilDate:date
            inMode:mode
            dequeue:YES
        ];
        if event != nil {
            let _: () = msg_send![app, sendEvent:event];
        }
        let _: () = msg_send![app, updateWindows];
    }

    struct OverlayBackend {
        window: id,
        label: id,
    }

    impl OverlayBackend {
        unsafe fn new(position: OverlayPosition) -> Option<Self> {
            let screen: id = msg_send![class!(NSScreen), mainScreen];
            if screen == nil {
                return None;
            }
            let frame: NSRect = msg_send![screen, visibleFrame];
            let width = 760.0;
            let height = 40.0;
            let margin = 24.0;

            let origin_x = match position {
                OverlayPosition::TopRight | OverlayPosition::BottomRight => {
                    frame.origin.x + frame.size.width - width - margin
                }
                OverlayPosition::TopLeft | OverlayPosition::BottomLeft => frame.origin.x + margin,
            };
            let origin_y = match position {
                OverlayPosition::TopRight | OverlayPosition::TopLeft => {
                    frame.origin.y + frame.size.height - height - margin
                }
                OverlayPosition::BottomRight | OverlayPosition::BottomLeft => {
                    frame.origin.y + margin
                }
            };

            let rect = NSRect::new(NSPoint::new(origin_x, origin_y), NSSize::new(width, height));
            let window: id = msg_send![class!(NSWindow), alloc];
            let window: id = msg_send![
                window,
                initWithContentRect:rect
                styleMask:0u64
                backing:2u64
                defer:NO
            ];
            if window == nil {
                return None;
            }
            let _: () = msg_send![window, setReleasedWhenClosed:NO];
            let _: () = msg_send![window, setOpaque:NO];
            let clear_color: id =
                msg_send![class!(NSColor), colorWithCalibratedWhite:0.0f64 alpha:0.68f64];
            let _: () = msg_send![window, setBackgroundColor:clear_color];
            let _: () = msg_send![window, setHasShadow:YES];
            let _: () = msg_send![window, setIgnoresMouseEvents:YES];
            let _: () = msg_send![window, setCollectionBehavior:1u64];
            let _: () = msg_send![window, setLevel:3i64];

            let content_view: id = msg_send![window, contentView];
            let label: id = msg_send![class!(NSTextField), alloc];
            let label: id = msg_send![
                label,
                initWithFrame:NSRect::new(
                    NSPoint::new(12.0, 8.0),
                    NSSize::new(width - 24.0, height - 16.0),
                )
            ];
            if label == nil {
                let _: () = msg_send![window, release];
                return None;
            }
            let _: () = msg_send![label, setEditable:NO];
            let _: () = msg_send![label, setSelectable:NO];
            let _: () = msg_send![label, setBezeled:NO];
            let _: () = msg_send![label, setBordered:NO];
            let _: () = msg_send![label, setDrawsBackground:NO];
            let white: id =
                msg_send![class!(NSColor), colorWithCalibratedWhite:0.96f64 alpha:0.99f64];
            let _: () = msg_send![label, setTextColor:white];
            let font: id =
                msg_send![class!(NSFont), monospacedSystemFontOfSize:12.5f64 weight:0.42f64];
            let _: () = msg_send![label, setFont:font];
            let _: () = msg_send![label, setLineBreakMode:4u64];
            let _: () = msg_send![content_view, addSubview:label];

            let _: () = msg_send![window, setAlphaValue:0.0f64];
            let _: () = msg_send![window, orderFrontRegardless];

            Some(Self { window, label })
        }

        unsafe fn set_text(&self, text: &str) {
            let ns_text = unsafe { NSString::alloc(nil).init_str(text) };
            let _: () = msg_send![self.label, setStringValue: ns_text];
            let _: () = msg_send![ns_text, release];
        }

        unsafe fn show(&self) {
            let _: () = msg_send![self.window, setAlphaValue:1.0f64];
            let _: () = msg_send![self.window, orderFrontRegardless];
        }

        unsafe fn hide(&self) {
            let _: () = msg_send![self.window, setAlphaValue:0.0f64];
        }

        unsafe fn close(self) {
            let _: () = msg_send![self.window, orderOut:nil];
            let _: () = msg_send![self.window, close];
            let _: () = msg_send![self.label, release];
            let _: () = msg_send![self.window, release];
        }
    }
}

#[cfg(not(target_os = "macos"))]
mod ui {
    use anyhow::{Result, bail};

    use crate::cli::OverlayUiArgs;

    pub(crate) fn run(_args: OverlayUiArgs) -> Result<()> {
        bail!("overlay-ui is supported on macOS only")
    }
}

pub(crate) fn run_overlay_ui(args: OverlayUiArgs) -> Result<()> {
    ui::run(args)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::protocol::WireKey;

    #[test]
    fn overlay_state_render_shows_pressed_inputs() {
        let mut state = OverlayState::default();
        assert!(state.apply_wire_event(&WireEvent::MouseButton {
            button: 1,
            pressed: true,
        }));
        assert!(state.apply_wire_event(&WireEvent::Key {
            action: KeyAction::Down,
            key: WireKey {
                physical_code: Some(9),
                logical: "KeyV".to_string(),
            },
            modifiers: ModifierFlags {
                left_meta: true,
                ..ModifierFlags::default()
            },
        }));

        let rendered = state.render_text(6);
        assert!(rendered.contains("[LMB]"));
        assert!(rendered.contains("[CMD]"));
        assert!(rendered.contains("[V]"));
    }

    #[test]
    fn overlay_state_render_caps_visible_keys() {
        let mut state = OverlayState::default();
        for (code, logical) in [
            (0, "KeyA"),
            (11, "KeyB"),
            (8, "KeyC"),
            (2, "KeyD"),
            (14, "KeyE"),
            (3, "KeyF"),
            (5, "KeyG"),
        ] {
            assert!(state.apply_wire_event(&WireEvent::Key {
                action: KeyAction::Down,
                key: WireKey {
                    physical_code: Some(code),
                    logical: logical.to_string(),
                },
                modifiers: ModifierFlags::default(),
            }));
        }
        let rendered = state.render_text(3);
        assert!(rendered.contains("[+4]"));
    }

    #[test]
    fn overlay_state_clear_resets_all_inputs() {
        let mut state = OverlayState::default();
        assert!(state.apply_wire_event(&WireEvent::MouseButton {
            button: 3,
            pressed: true,
        }));
        assert!(state.apply_wire_event(&WireEvent::Key {
            action: KeyAction::Down,
            key: WireKey {
                physical_code: Some(7),
                logical: "KeyX".to_string(),
            },
            modifiers: ModifierFlags {
                left_control: true,
                ..ModifierFlags::default()
            },
        }));

        assert!(state.clear());
        assert!(!state.clear());

        let rendered = state.render_text(6);
        assert!(rendered.contains("Keys   (none)"));
        assert!(!rendered.contains("[CTRL]"));
        assert!(!rendered.contains("[RMB]"));
    }

    #[test]
    fn overlay_state_renders_semantic_keys_and_modifiers() {
        let mut state = OverlayState::default();
        let modifiers = ModifierFlags {
            left_shift: true,
            ..ModifierFlags::default()
        };
        assert!(state.apply_wire_event(&WireEvent::Key {
            action: KeyAction::Down,
            key: WireKey {
                physical_code: Some(0),
                logical: "a".to_string(),
            },
            modifiers,
        }));

        let rendered = state.render_text(6);
        assert!(rendered.contains("[SHIFT]"));
        assert!(rendered.contains("[A]"));

        assert!(state.apply_wire_event(&WireEvent::Key {
            action: KeyAction::Up,
            key: WireKey {
                physical_code: Some(0),
                logical: "KeyA".to_string(),
            },
            modifiers: ModifierFlags::default(),
        }));
        assert!(!state.render_text(6).contains("[A]"));
    }
}
