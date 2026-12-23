use crate::{
    ipc::{ConnectionPath, StatusPayload},
    model::Side,
};

pub(crate) fn format_attach_command(endpoint_id: &str, secret: &str, side: Side) -> String {
    format!("meow attach {endpoint_id} {secret} --side {side}")
}

pub(crate) fn print_host_ready(
    endpoint_id: &str,
    secret: &str,
    relay_url: Option<&str>,
    relay_auth_enabled: bool,
) {
    println!("Host endpoint id: {endpoint_id}");
    println!("Session secret: {secret}");
    if let Some(relay_url) = relay_url {
        if relay_auth_enabled {
            println!("Custom relay: {relay_url} (auth token configured)");
        } else {
            println!("Custom relay: {relay_url}");
        }
    }
    println!();
    println!("On remote machine, run:");
    println!(
        "  {}",
        format_attach_command(endpoint_id, secret, Side::Right)
    );
    if relay_url.is_some() {
        println!(
            "Note: configure the same relay in config.json (or via MEOW_RELAY_URL / MEOW_RELAY_TOKEN) on the remote machine."
        );
    }
    println!();
    println!("Use meow local/right/left/up/down to switch target.");
}

pub(crate) fn print_identity_reset_complete() {
    println!("identity reset complete");
    println!("next `meow host` run will generate a new host id");
}

pub(crate) fn print_rotate_secret_complete(endpoint_id: &str, secret: &str) {
    println!("attach secret rotated");
    println!("new attach command:");
    println!("  meow attach {endpoint_id} {secret} --side right");
}

pub(crate) fn print_status_response(message: &str, status: Option<&StatusPayload>) {
    println!("{message}");
    if let Some(status) = status {
        println!("endpoint: {}", status.endpoint_id);
        if let Some(relay_url) = status.relay_url.as_deref() {
            if status.relay_auth_enabled {
                println!("relay: {relay_url} (auth token configured)");
            } else {
                println!("relay: {relay_url}");
            }
        }
        println!("active: {}", status.active);
        println!("pointer_mode: {}", status.pointer_mode);
        println!("attached: {}", format_attached_sides(&status.attached));
        let paths = status
            .attached
            .iter()
            .map(|side| {
                let path = status.paths.get(side).unwrap_or(&ConnectionPath::Unknown);
                format!("{side}={path}")
            })
            .collect::<Vec<_>>();
        if paths.is_empty() {
            println!("paths: none");
        } else {
            println!("paths: {}", paths.join(", "));
        }
        println!(
            "drops: captured_mouse={} captured_non_mouse={} writer_dropped={} writer_forced_local={}",
            status.captured_queue_full_mouse_dropped,
            status.captured_queue_full_non_mouse_dropped,
            status.writer_queue_full_dropped,
            status.writer_queue_full_forced_local,
        );
        println!(
            "events: captured={} normalized={} replay_failures={} tap_user_disabled={} recoveries={}",
            status.captured_events,
            status.normalized_events,
            status.replay_failures,
            status.capture_tap_user_disabled,
            status.recovery_events,
        );
        println!(
            "pointer: lock_active={} tap_healthy={} tap_stopped={}",
            status.pointer_lock_active, status.pointer_tap_healthy, status.capture_tap_stopped,
        );
    }
}

fn format_attached_sides(attached: &[Side]) -> String {
    if attached.is_empty() {
        "none".to_string()
    } else {
        attached
            .iter()
            .map(|s| s.as_str())
            .collect::<Vec<_>>()
            .join(", ")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn format_attach_command_is_clean() {
        assert_eq!(
            format_attach_command("host-id", "secret-val", Side::Right),
            "meow attach host-id secret-val --side right"
        );
        assert_eq!(
            format_attach_command("host-id", "secret-val", Side::Left),
            "meow attach host-id secret-val --side left"
        );
    }
}
