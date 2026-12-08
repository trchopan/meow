use std::sync::{
    Arc,
    atomic::{AtomicU64, Ordering},
};

use anyhow::{Result, anyhow};

use crate::cli::ProbePointerLockArgs;

#[cfg(target_os = "macos")]
mod macos {
    use super::*;
    use core_foundation::runloop::{CFRunLoop, kCFRunLoopCommonModes};
    use core_graphics::event::{
        CGEvent, CGEventTap, CGEventTapLocation, CGEventTapOptions, CGEventTapPlacement,
        CGEventType, EventField,
    };

    use crate::{
        display::pointer_location,
        host_mouse::{set_pointer_dissociation, warp_pointer},
    };

    pub(crate) async fn run(args: ProbePointerLockArgs) -> Result<()> {
        if args.duration_secs == 0 {
            return Err(anyhow!("duration must be > 0"));
        }

        let start_cursor = pointer_location()?;
        println!(
            "probe start: duration={}s start_cursor=({:.2},{:.2})",
            args.duration_secs, start_cursor.0, start_cursor.1
        );
        println!("pointer lock: ON");

        let guard = PointerLockGuard::enable()?;

        let total_dx = Arc::new(AtomicU64::new(0));
        let total_dy = Arc::new(AtomicU64::new(0));
        let event_count = Arc::new(AtomicU64::new(0));
        let pinned_cursor = start_cursor;

        let total_dx_cb = total_dx.clone();
        let total_dy_cb = total_dy.clone();
        let event_count_cb = event_count.clone();

        let tap = CGEventTap::new(
            CGEventTapLocation::HID,
            CGEventTapPlacement::HeadInsertEventTap,
            CGEventTapOptions::Default,
            vec![
                CGEventType::MouseMoved,
                CGEventType::LeftMouseDragged,
                CGEventType::RightMouseDragged,
                CGEventType::OtherMouseDragged,
            ],
            move |_proxy, event_type, event: &CGEvent| {
                let location = event.location();
                let dx = event.get_integer_value_field(EventField::MOUSE_EVENT_DELTA_X);
                let dy = event.get_integer_value_field(EventField::MOUSE_EVENT_DELTA_Y);
                let sample = event_count_cb.fetch_add(1, Ordering::Relaxed) + 1;

                let pin_dx = location.x - pinned_cursor.0;
                let pin_dy = location.y - pinned_cursor.1;
                if let Err(err) = warp_pointer(pinned_cursor.0, pinned_cursor.1) {
                    println!("sample={} warp_back_failed={}", sample, err);
                }

                total_dx_cb.fetch_add(dx.unsigned_abs(), Ordering::Relaxed);
                total_dy_cb.fetch_add(dy.unsigned_abs(), Ordering::Relaxed);

                let cursor = pointer_location().unwrap_or((location.x, location.y));
                println!(
                    "sample={} type={:?} location=({:.2},{:.2}) delta=({},{}) pin_delta=({:.2},{:.2}) cursor_now=({:.2},{:.2})",
                    sample,
                    event_type,
                    location.x,
                    location.y,
                    dx,
                    dy,
                    pin_dx,
                    pin_dy,
                    cursor.0,
                    cursor.1
                );
                None
            },
        )
        .map_err(|_| anyhow!("failed to create CGEventTap (check Input Monitoring permission)"))?;

        let run_loop = CFRunLoop::get_current();
        let loop_source = tap
            .mach_port
            .create_runloop_source(0)
            .map_err(|_| anyhow!("failed to create runloop source for CGEventTap"))?;
        unsafe {
            run_loop.add_source(&loop_source, kCFRunLoopCommonModes);
        }
        tap.enable();

        let stop_loop = run_loop.clone();
        let duration = std::time::Duration::from_secs(args.duration_secs);
        std::thread::spawn(move || {
            std::thread::sleep(duration);
            stop_loop.stop();
        });

        CFRunLoop::run_current();

        let end_cursor = pointer_location()?;
        let total_samples = event_count.load(Ordering::Relaxed);
        let sum_abs_dx = total_dx.load(Ordering::Relaxed);
        let sum_abs_dy = total_dy.load(Ordering::Relaxed);
        println!(
            "probe end: samples={} sum_abs_dx={} sum_abs_dy={} end_cursor=({:.2},{:.2})",
            total_samples, sum_abs_dx, sum_abs_dy, end_cursor.0, end_cursor.1
        );

        drop(guard);
        println!("pointer lock: OFF");
        Ok(())
    }

    struct PointerLockGuard;

    impl PointerLockGuard {
        fn enable() -> Result<Self> {
            set_pointer_dissociation(true)?;
            Ok(Self)
        }
    }

    impl Drop for PointerLockGuard {
        fn drop(&mut self) {
            let _ = set_pointer_dissociation(false);
        }
    }
}

#[cfg(not(target_os = "macos"))]
mod macos {
    use super::*;

    pub(crate) async fn run(_args: ProbePointerLockArgs) -> Result<()> {
        Err(anyhow!(
            "probe-pointer-lock is currently supported on macOS only"
        ))
    }
}

pub(crate) async fn run_probe_pointer_lock(args: ProbePointerLockArgs) -> Result<()> {
    macos::run(args).await
}
