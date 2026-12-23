use std::{
    collections::{HashMap, HashSet},
    sync::{Arc, Mutex, atomic::Ordering},
    time::Duration,
};

use anyhow::{Context, Result, bail};
use iroh::{
    Endpoint,
    endpoint::{Connection, presets},
    protocol::{ProtocolHandler, Router},
};
use rdev::{EventType, Key};
use tokio::sync::mpsc;
use tokio::sync::mpsc::error::TrySendError;
use tokio::time;
use tracing::{debug, error, info, warn};

use crate::{
    cli::HostArgs,
    clipboard,
    input::{HostEdgeConfig, normalize_non_motion_event, run_input_grab},
    ipc::{
        IpcCommand, apply_target_change, cleanup_stale_socket, ensure_pointer_restored,
        run_control_socket, send_ipc, switch_target_if_attached,
    },
    macos_keyboard::LayoutTranslator,
    macos_mouse_delta::run_macos_mouse_delta_capture,
    macos_permissions::ensure_host_permissions_on_startup,
    model::{
        ActiveTarget, CapturedEvent, CapturedInput, HostState, PeerMessage,
        PendingClipboardRequest, RemotePeer, RemotePointerMode, ScreenEdge, Side,
    },
    presentation::print_host_ready,
    protocol::{
        ALPN, AuthRequest, AuthResponse, ClientToHostMessage, HostToClientMessage, KeyAction,
        MAX_AUTH_MSG_SIZE, MAX_CLIPBOARD_MSG_SIZE, MAX_FEEDBACK_MSG_SIZE, ModifierFlags, WireEvent,
        WireKey, quic_transport_config, read_framed_with_limit, write_framed,
    },
    state::{config_path, load_config, load_or_create_host_secret_key, load_or_create_host_state},
};

const MAX_REPLAY_FAILURE_REPORT_COUNT: u64 = 1_000_000;

pub(crate) async fn run_host(args: HostArgs) -> Result<()> {
    if !skip_permissions_for_synthetic_mode() {
        ensure_host_permissions_on_startup()?;
    } else {
        info!("running host in synthetic input mode");
    }

    if crate::ipc::is_daemon_running().await {
        println!("meow host daemon already running");
        send_ipc(IpcCommand::Status).await?;
        return Ok(());
    }

    cleanup_stale_socket().await?;

    let host_secret_key = load_or_create_host_secret_key()?;
    let transport_config = quic_transport_config()?;
    let config_file = config_path()?;
    let config = load_config()?;
    let chords = config
        .host
        .parse_chords()
        .with_context(|| format!("in {}", config_file.display()))?;
    let relay = crate::relay::load_relay_config(&config.relay)?;
    let relay_url_display = relay.url.as_ref().map(crate::relay::format_relay_url);
    let relay_auth_enabled = relay.token.is_some();
    if let Some(relay_url) = relay_url_display.as_deref() {
        if relay_auth_enabled {
            info!("using custom iroh relay with auth token: {relay_url}");
        } else {
            info!("using custom iroh relay: {relay_url}");
        }
    }
    let endpoint = crate::relay::apply_relay_mode(
        Endpoint::builder(presets::N0)
            .transport_config(transport_config)
            .secret_key(host_secret_key)
            .alpns(vec![ALPN.to_vec(), crate::transfer::TRANSFER_ALPN.to_vec()]),
        relay.url.as_ref(),
        relay.token.as_deref(),
    )
    .bind()
    .await
    .context("failed to create iroh endpoint")?;

    let endpoint_id = endpoint.id();
    let persisted_state = load_or_create_host_state(endpoint_id)?;
    let secret = persisted_state.attach_secret;

    let transfer_registry = Arc::new(Mutex::new(HashMap::new()));
    let blob_runtime =
        crate::blob::BlobRuntime::start(endpoint.clone(), "host", Some(transfer_registry.clone()))
            .await?;

    print_host_ready(
        &endpoint_id.to_string(),
        &secret,
        relay_url_display.as_deref(),
        relay_auth_enabled,
    );

    let state = HostState::new(
        endpoint_id,
        relay_url_display,
        relay_auth_enabled,
        config.host.pointer_mode,
        blob_runtime.clone(),
        transfer_registry.clone(),
    );

    let (input_tx, input_rx) = mpsc::channel::<CapturedInput>(captured_input_channel_capacity());
    let (directional_switch_tx, directional_switch_rx) = mpsc::unbounded_channel();
    if bench_flush_enabled() {
        tokio::spawn(run_bench_synthetic_input(input_tx.clone(), state.clone()));
    } else if dev_smoke_enabled() {
        tokio::spawn(run_dev_synthetic_input(input_tx.clone(), state.clone()));
    } else {
        let mouse_delta_tx = input_tx.clone();
        let grab_state = state.clone();
        let edge_zone_px = args.edge_zone_px.unwrap_or(config.host.edge_zone_px);
        let edge_dwell_ms = args.edge_dwell_ms.unwrap_or(config.host.edge_dwell_ms);
        let edge_config = HostEdgeConfig::new(edge_zone_px, edge_dwell_ms);
        std::thread::spawn(move || {
            if let Err(err) = run_input_grab(
                input_tx,
                directional_switch_tx,
                grab_state,
                chords,
                edge_config,
            ) {
                error!("input grab stopped: {err:#}");
            }
        });

        let mouse_delta_state = state.clone();
        std::thread::spawn(move || {
            #[cfg(target_os = "macos")]
            loop {
                let result = run_macos_mouse_delta_capture(
                    mouse_delta_tx.clone(),
                    mouse_delta_state.clone(),
                );
                mouse_delta_state
                    .pointer_tap_healthy
                    .store(false, Ordering::Release);
                if let Err(err) = result {
                    error!("macOS mouse delta capture stopped: {err:#}");
                } else {
                    warn!("macOS mouse delta capture run loop exited; restarting");
                }
                if mouse_delta_state.shutdown_requested.load(Ordering::Acquire) {
                    break;
                }
                std::thread::sleep(Duration::from_millis(100));
            }

            #[cfg(not(target_os = "macos"))]
            {
                if let Err(err) = run_macos_mouse_delta_capture(mouse_delta_tx, mouse_delta_state) {
                    error!("macOS mouse delta capture stopped: {err:#}");
                }
            }
        });
    }

    let forward_task = tokio::spawn(run_forward_loop(
        input_rx,
        directional_switch_rx,
        state.clone(),
    ));

    let control_state = state.clone();
    tokio::spawn(async move {
        if let Err(err) = run_control_socket(control_state).await {
            error!("control socket failed: {err:#}");
        }
    });

    let router = Router::builder(endpoint.clone())
        .accept(
            ALPN,
            HostProtocol {
                state: state.clone(),
                secret: secret.clone(),
            },
        )
        .accept(
            crate::transfer::TRANSFER_ALPN,
            blob_runtime.transfer_protocol(transfer_registry.clone())?,
        )
        .spawn();

    let shutdown_signal = wait_for_shutdown_signal();
    tokio::pin!(shutdown_signal);
    if !state.shutdown_requested.load(Ordering::Relaxed) {
        tokio::select! {
            _ = endpoint.online() => {
                info!("host iroh endpoint is online");
            }
            signal = &mut shutdown_signal => {
                match signal {
                    Ok(name) => info!("{name} received while waiting for relay, shutting down host"),
                    Err(err) => warn!("failed waiting for shutdown signal; shutting down host: {err:#}"),
                }
                state.shutdown_requested.store(true, Ordering::Relaxed);
                state.shutdown_notify.notify_waiters();
            }
            _ = state.shutdown_notify.notified() => {}
        }
    }
    if !state.shutdown_requested.load(Ordering::Relaxed) {
        tokio::select! {
            signal = &mut shutdown_signal => {
                match signal {
                    Ok(name) => info!("{name} received, shutting down host"),
                    Err(err) => warn!("failed waiting for shutdown signal; shutting down host: {err:#}"),
                }
                state.shutdown_requested.store(true, Ordering::Relaxed);
                state.shutdown_notify.notify_waiters();
            }
            _ = state.shutdown_notify.notified() => {}
        }
    }

    let forward_completed = forward_task.await.is_ok();
    apply_target_change(&state, ActiveTarget::Local, "daemon shutdown");
    if !forward_completed {
        release_all_remote_inputs(&state).await;
    }
    ensure_pointer_restored(&state);
    if let Err(err) = blob_runtime.shutdown().await {
        warn!("blob store shutdown failed: {err:#}");
    }
    router.shutdown().await?;
    let _ = std::fs::remove_file(crate::state::socket_path()?);
    Ok(())
}

async fn wait_for_shutdown_signal() -> Result<&'static str> {
    #[cfg(unix)]
    {
        use tokio::signal::unix::{SignalKind, signal};

        let mut sigterm =
            signal(SignalKind::terminate()).context("failed to install SIGTERM handler")?;
        tokio::select! {
            result = tokio::signal::ctrl_c() => {
                result.context("failed waiting for Ctrl+C")?;
                Ok("Ctrl+C")
            }
            _ = sigterm.recv() => Ok("SIGTERM"),
        }
    }

    #[cfg(not(unix))]
    {
        tokio::signal::ctrl_c()
            .await
            .context("failed waiting for Ctrl+C")?;
        Ok("Ctrl+C")
    }
}

struct HostProtocol {
    state: HostState,
    secret: String,
}

impl std::fmt::Debug for HostProtocol {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_struct("HostProtocol")
            .finish_non_exhaustive()
    }
}

impl ProtocolHandler for HostProtocol {
    async fn accept(&self, connection: Connection) -> Result<(), iroh::protocol::AcceptError> {
        if let Err(err) = handle_incoming(connection, self.state.clone(), &self.secret).await {
            warn!("incoming peer rejected/failed: {err:#}");
        }
        Ok(())
    }
}

async fn handle_incoming(connection: Connection, state: HostState, secret: &str) -> Result<()> {
    let remote_id = connection.remote_id();
    let (mut send, mut recv) = connection.accept_bi().await?;

    let auth: AuthRequest = match time::timeout(
        Duration::from_secs(5),
        read_framed_with_limit(&mut recv, MAX_AUTH_MSG_SIZE),
    )
    .await
    {
        Ok(result) => result?,
        Err(_) => bail!("timed out waiting for auth request"),
    };
    if auth.secret != secret {
        let res = AuthResponse {
            ok: false,
            message: "invalid secret".to_string(),
        };
        let result = write_framed(&mut send, &res).await;
        connection.close(1u32.into(), b"invalid attach secret");
        result?;
        bail!("invalid secret from {remote_id}")
    }

    if state.shutdown_requested.load(Ordering::Acquire) {
        connection.close(1u32.into(), b"host is shutting down");
        bail!("host is shutting down");
    }

    let (input_tx, mut input_rx) = mpsc::channel::<PeerMessage>(peer_writer_channel_capacity());
    let (stale_generation, duplicate, generation) = {
        let mut remotes = state.remotes.write().await;
        let stale_generation = remove_closed_remote_if(&mut remotes, auth.side).map(|remote| {
            clear_pending_clipboard_request(&state, auth.side, remote.generation);
            info!(
                "pruned closed remote: {:?} ({}) name={}",
                auth.side, remote.remote_id, remote.name
            );
            remote.generation
        });
        if !insert_remote_if_vacant(
            &mut remotes,
            auth.side,
            RemotePeer {
                input_tx: input_tx.clone(),
                next_seq: Arc::new(std::sync::atomic::AtomicU64::new(1)),
                connection: Some(connection.clone()),
                remote_id,
                generation: state.next_remote_generation.fetch_add(1, Ordering::Relaxed),
                name: auth.name.clone(),
            },
        ) {
            (stale_generation, true, 0)
        } else {
            let generation = remotes
                .get(&auth.side)
                .expect("inserted remote must exist")
                .generation;
            (stale_generation, false, generation)
        }
    };
    if stale_generation.is_some()
        && ActiveTarget::from_u8(state.active_target.load(Ordering::Relaxed)).to_side()
            == Some(auth.side)
    {
        apply_target_change(&state, ActiveTarget::Local, "closed remote pruned");
    }
    if duplicate {
        let response = AuthResponse {
            ok: false,
            message: format!("side {:?} is already attached", auth.side),
        };
        let result = write_framed(&mut send, &response).await;
        connection.close(1u32.into(), b"side already attached");
        result?;
        bail!(
            "duplicate attach rejected for {:?} client_id={}",
            auth.side,
            auth.client_id
        );
    }

    if let Err(err) = write_framed(
        &mut send,
        &AuthResponse {
            ok: true,
            message: format!("attached as {:?}", auth.side),
        },
    )
    .await
    {
        connection.close(1u32.into(), b"auth response failed");
        let mut remotes = state.remotes.write().await;
        if is_current_remote(remotes.get(&auth.side), remote_id, generation) {
            remotes.remove(&auth.side);
        }
        return Err(err);
    }

    tokio::spawn(async move {
        while let Some(message) = input_rx.recv().await {
            let written = write_framed(&mut send, &message.message).await.is_ok();
            if let Some(complete) = message.complete {
                let _ = complete.send(written);
            }
            if !written {
                debug!("host->client writer stream ended");
                break;
            }
        }
    });

    info!(
        "remote attached: {:?} ({remote_id}) client_id={} name={}",
        auth.side, auth.client_id, auth.name
    );

    let feedback_state = state.clone();
    let feedback_connection = connection.clone();
    let feedback_side = auth.side;
    let feedback_generation = generation;
    let feedback_name = auth.name.clone();
    tokio::spawn(async move {
        if let Err(err) = run_client_feedback_loop(
            feedback_state,
            feedback_connection,
            feedback_side,
            feedback_generation,
            &feedback_name,
        )
        .await
        {
            debug!(
                "client feedback loop exited for {:?} ({}): {err:#}",
                feedback_side, feedback_name
            );
        }
    });

    let remotes = state.remotes.clone();
    tokio::spawn(async move {
        connection.closed().await;
        let mut remotes = remotes.write().await;
        let removed_current =
            is_current_remote(remotes.get(&auth.side), remote_id, feedback_generation);
        if removed_current {
            remotes.remove(&auth.side);
            clear_pending_clipboard_request(&state, auth.side, feedback_generation);
        }

        if removed_current
            && ActiveTarget::from_u8(state.active_target.load(Ordering::Relaxed)).to_side()
                == Some(auth.side)
        {
            apply_target_change(&state, ActiveTarget::Local, "remote disconnect");
        }
        info!("remote disconnected: {:?} ({remote_id})", auth.side);
    });

    Ok(())
}

fn insert_remote_if_vacant(
    remotes: &mut HashMap<Side, RemotePeer>,
    side: Side,
    remote: RemotePeer,
) -> bool {
    match remotes.entry(side) {
        std::collections::hash_map::Entry::Vacant(entry) => {
            entry.insert(remote);
            true
        }
        std::collections::hash_map::Entry::Occupied(_) => false,
    }
}

fn remove_closed_remote_if(
    remotes: &mut HashMap<Side, RemotePeer>,
    side: Side,
) -> Option<RemotePeer> {
    remove_remote_if(remotes, side, |remote| {
        remote
            .connection
            .as_ref()
            .is_some_and(|connection| connection.close_reason().is_some())
    })
}

fn remove_remote_if(
    remotes: &mut HashMap<Side, RemotePeer>,
    side: Side,
    should_remove: impl FnOnce(&RemotePeer) -> bool,
) -> Option<RemotePeer> {
    if remotes.get(&side).is_some_and(should_remove) {
        remotes.remove(&side)
    } else {
        None
    }
}

fn is_current_remote(
    existing: Option<&RemotePeer>,
    remote_id: iroh::EndpointId,
    generation: u64,
) -> bool {
    existing.is_some_and(|existing| {
        existing.remote_id == remote_id && existing.generation == generation
    })
}

async fn run_client_feedback_loop(
    state: HostState,
    connection: iroh::endpoint::Connection,
    side: Side,
    generation: u64,
    peer_name: &str,
) -> Result<()> {
    loop {
        let mut recv = connection.accept_uni().await?;
        let bytes = recv
            .read_to_end(MAX_CLIPBOARD_MSG_SIZE.max(MAX_FEEDBACK_MSG_SIZE))
            .await?;
        let message: ClientToHostMessage = bincode::deserialize(&bytes)?;
        let is_current = {
            let remotes = state.remotes.read().await;
            remotes
                .get(&side)
                .is_some_and(|remote| remote.generation == generation)
        };
        if !is_current {
            return Ok(());
        }
        match message {
            ClientToHostMessage::ClientEdgeReached { edge } => {
                maybe_switch_to_local_on_edge(&state, side, generation, edge, peer_name).await;
            }
            ClientToHostMessage::ReplayFailure { kind, count } => {
                let count = count.min(MAX_REPLAY_FAILURE_REPORT_COUNT);
                state
                    .runtime_stats
                    .replay_failures
                    .fetch_add(count, Ordering::Relaxed);
                warn!(
                    "remote replay failure on {:?} ({}): kind={kind:?} count={count}",
                    side, peer_name
                );
            }
            ClientToHostMessage::ClipboardData { request_id, text } => {
                let mut pending_guard = state
                    .pending_clipboard_request
                    .lock()
                    .expect("clipboard request mutex poisoned");
                let valid = pending_guard.as_ref().is_some_and(|pending| {
                    clipboard_response_matches(
                        *pending,
                        request_id,
                        side,
                        generation,
                        state.target_epoch.load(Ordering::Acquire),
                        ActiveTarget::from_u8(state.active_target.load(Ordering::Acquire)),
                    )
                });
                if !valid {
                    debug!("ignoring stale clipboard response {request_id}");
                    continue;
                }
                pending_guard.take();
                drop(pending_guard);
                tokio::spawn(async move {
                    let result = tokio::task::spawn_blocking(move || {
                        clipboard::write_text(&text)
                            .and_then(|_| crate::macos_inject::inject_paste())
                    })
                    .await;
                    match result {
                        Ok(Ok(())) => {}
                        Ok(Err(err)) => {
                            warn!("failed to paste clipboard response {request_id}: {err:#}");
                        }
                        Err(err) => {
                            warn!("clipboard paste task failed {request_id}: {err:#}");
                        }
                    }
                });
            }
        }
    }
}

async fn maybe_switch_to_local_on_edge(
    state: &HostState,
    side: Side,
    generation: u64,
    edge: ScreenEdge,
    peer_name: &str,
) {
    let remotes = state.remotes.read().await;
    if remotes
        .get(&side)
        .is_none_or(|remote| remote.generation != generation)
    {
        return;
    }
    let mode = RemotePointerMode::from_u8(state.remote_pointer_mode.load(Ordering::Relaxed));
    if mode != RemotePointerMode::EdgeToEdge {
        return;
    }

    let active = ActiveTarget::from_u8(state.active_target.load(Ordering::Relaxed));
    if active.to_side() != Some(side) {
        return;
    }

    if !edge.is_host_facing_for(side) {
        return;
    }

    apply_target_change(state, ActiveTarget::Local, "client edge reached");
    info!(
        "switched to local after host-facing edge {:?} from {:?} ({})",
        edge, side, peer_name
    );
}

async fn run_forward_loop(
    mut rx: mpsc::Receiver<CapturedInput>,
    mut directional_switch_rx: mpsc::UnboundedReceiver<ActiveTarget>,
    state: HostState,
) {
    use tokio::time::{self, MissedTickBehavior};

    let mut pending_relative: HashMap<Side, (i32, i32)> = HashMap::new();
    let mut modifier_flags = ModifierFlags::default();
    let mut pressed_keys = HashSet::new();
    let mut layout = LayoutTranslator::new();
    let flush_tick_ms = configured_flush_tick_ms();
    let mut flush_tick = time::interval(Duration::from_millis(flush_tick_ms));
    flush_tick.set_missed_tick_behavior(MissedTickBehavior::Delay);
    debug!("relative flush tick configured to {}ms", flush_tick_ms);

    loop {
        reconcile_target_transition(
            &state,
            &mut pending_relative,
            &mut modifier_flags,
            &mut pressed_keys,
        )
        .await;

        tokio::select! {
            _ = state.shutdown_notify.notified() => {
                flush_pending_relative(&state, &mut pending_relative).await;
                release_all_remote_inputs(&state).await;
                break;
            }
            _ = flush_tick.tick() => {
                flush_pending_relative(&state, &mut pending_relative).await;
            }
            Some(target) = directional_switch_rx.recv() => {
                let active = ActiveTarget::from_u8(state.active_target.load(Ordering::Acquire));
                let target = active.resolve_directional(target);
                let response = crate::ipc::switch_target(&state, target).await;
                if !response.ok {
                    warn!("directional shortcut failed: {}", response.message);
                }
            }
            maybe_captured = rx.recv() => {
                let Some(captured) = maybe_captured else {
                    flush_pending_relative(&state, &mut pending_relative).await;
                    release_all_remote_inputs(&state).await;
                    break;
                };

                let current_target = reconcile_target_transition(
                    &state,
                    &mut pending_relative,
                    &mut modifier_flags,
                    &mut pressed_keys,
                )
                .await;
                if is_stale_captured_target(captured.target, current_target) {
                    debug!(
                        "discarding input captured for stale target {} (current target {})",
                        captured.target, current_target
                    );
                    continue;
                }

                if let Some(side) = side_requiring_ordered_flush(&captured) {
                    flush_relative_for_side(&state, &mut pending_relative, side).await;
                }

                match captured.event {
                    CapturedEvent::HostEdgeReached { edge } => {
                        maybe_switch_to_remote_on_host_edge(&state, edge).await;
                    }
                    CapturedEvent::ClipboardPaste => {
                        handle_clipboard_paste(&state, captured.target).await;
                    }
                    CapturedEvent::CopyFileCommand => {
                        handle_copy_file_command(&state).await;
                    }
                    CapturedEvent::Raw(event) => {
                        let Some(side) = captured.target.to_side() else {
                            continue;
                        };
                        let Some(wire_event) = wire_event_from_rdev(
                            event,
                            &mut modifier_flags,
                            &mut pressed_keys,
                            &mut layout,
                        ) else {
                            continue;
                        };
                        let message = HostToClientMessage::Event {
                            seq: 0,
                            event: wire_event,
                        };
                        if !send_to_side(&state, side, message, false).await {
                            continue;
                        }
                    }
                    CapturedEvent::MouseButton { button, pressed } => {
                        let Some(side) = captured.target.to_side() else {
                            continue;
                        };
                        let message = HostToClientMessage::Event {
                            seq: 0,
                            event: WireEvent::MouseButton {
                                button: button_to_wire(button),
                                pressed,
                            },
                        };
                        let _ = send_to_side(&state, side, message, false).await;
                    }
                    CapturedEvent::MouseWheel { delta_x, delta_y } => {
                        let Some(side) = captured.target.to_side() else {
                            continue;
                        };
                        let message = HostToClientMessage::Event {
                            seq: 0,
                            event: WireEvent::Wheel { delta_x, delta_y },
                        };
                        let _ = send_to_side(&state, side, message, false).await;
                    }
                    CapturedEvent::MouseMoveRelative { dx, dy } => {
                        let Some(side) = captured.target.to_side() else {
                            continue;
                        };
                        if dx == 0 && dy == 0 {
                            continue;
                        }
                        let entry = pending_relative.entry(side).or_insert((0, 0));
                        entry.0 = saturating_add_i32(entry.0, dx);
                        entry.1 = saturating_add_i32(entry.1, dy);
                    }
                }
            }
        }
    }
}

async fn handle_clipboard_paste(state: &HostState, target: ActiveTarget) {
    let request_id = state.next_clipboard_request.fetch_add(1, Ordering::Relaxed);
    let side = match target.to_side() {
        Some(side) => side,
        None => match connected_clipboard_source(state).await {
            Some((side, _)) => side,
            None => {
                warn!("clipboard paste requested locally without a connected remote source");
                return;
            }
        },
    };

    if target.to_side().is_some() {
        let target_epoch = state.target_epoch.load(Ordering::Acquire);
        let text = match tokio::task::spawn_blocking(clipboard::read_text).await {
            Ok(Ok(text)) => text,
            Ok(Err(err)) => {
                warn!("failed to read host clipboard: {err:#}");
                return;
            }
            Err(err) => {
                warn!("host clipboard read task failed: {err:#}");
                return;
            }
        };
        if ActiveTarget::from_u8(state.active_target.load(Ordering::Acquire)) != target
            || state.target_epoch.load(Ordering::Acquire) != target_epoch
        {
            debug!("discarding clipboard paste after target changed");
            return;
        }
        let _ = send_to_side(
            state,
            side,
            HostToClientMessage::ClipboardPaste { request_id, text },
            false,
        )
        .await;
    } else {
        let Some((_, peer)) = connected_clipboard_source(state).await else {
            return;
        };
        let pending = PendingClipboardRequest {
            request_id,
            side,
            generation: peer.generation,
            target_epoch: state.target_epoch.load(Ordering::Acquire),
        };
        *state
            .pending_clipboard_request
            .lock()
            .expect("clipboard request mutex poisoned") = Some(pending);
        if !send_to_side(
            state,
            side,
            HostToClientMessage::ClipboardRequest { request_id },
            false,
        )
        .await
        {
            state
                .pending_clipboard_request
                .lock()
                .expect("clipboard request mutex poisoned")
                .take();
        }
    }
}

async fn handle_copy_file_command(state: &HostState) {
    let file = match tokio::task::spawn_blocking(clipboard::read_file).await {
        Ok(Ok(Some(file))) => file,
        Ok(Ok(None)) => {
            warn!("copy file requested but the local clipboard has no file");
            return;
        }
        Ok(Err(err)) => {
            warn!("failed to inspect host clipboard file: {err:#}");
            return;
        }
        Err(err) => {
            warn!("clipboard file inspection task failed: {err:#}");
            return;
        }
    };
    let blob = match state.blob_runtime.add_path(&file.path).await {
        Ok(blob) => blob,
        Err(err) => {
            warn!("failed to index clipboard file: {err:#}");
            return;
        }
    };
    let ticket = match state.blob_runtime.ticket_for(&blob) {
        Ok(ticket) => ticket,
        Err(err) => {
            warn!("failed to create blob ticket: {err:#}");
            return;
        }
    };
    let size = match std::fs::metadata(&file.path) {
        Ok(metadata) => metadata.len(),
        Err(err) => {
            warn!("failed to stat clipboard file: {err:#}");
            return;
        }
    };
    let digest = match crate::transfer::digest_path(&file.path) {
        Ok(digest) => digest,
        Err(err) => {
            warn!("failed to digest clipboard file: {err:#}");
            return;
        }
    };
    let (reference, capability) =
        match crate::transfer::create_reference(&ticket, &file.name, size, digest) {
            Ok(value) => value,
            Err(err) => {
                warn!("failed to create transfer reference: {err:#}");
                return;
            }
        };
    let expires_at = crate::transfer::reference_expiry().unwrap_or(0);
    crate::transfer::retain_grant(
        &mut state
            .transfer_registry
            .lock()
            .expect("transfer registry poisoned"),
        capability,
        crate::transfer::TransferGrant {
            hash: ticket.hash(),
            size,
            digest,
            expires_at,
            attempts: 0,
            in_flight: false,
            retry_until: 0,
        },
    );

    let command = match crate::transfer::receive_command(&reference) {
        Ok(command) => command,
        Err(err) => {
            warn!("failed to create receive command: {err:#}");
            return;
        }
    };
    match tokio::task::spawn_blocking(move || clipboard::write_text(&command)).await {
        Ok(Ok(())) => info!(
            "copied receive command for {} to local clipboard",
            file.name
        ),
        Ok(Err(err)) => warn!("failed to copy receive command to clipboard: {err:#}"),
        Err(err) => warn!("clipboard write task failed: {err:#}"),
    }
}

fn clear_pending_clipboard_request(state: &HostState, side: Side, generation: u64) {
    let mut pending = state
        .pending_clipboard_request
        .lock()
        .expect("clipboard request mutex poisoned");
    if pending.is_some_and(|request| request.side == side && request.generation == generation) {
        pending.take();
    }
}

async fn connected_clipboard_source(state: &HostState) -> Option<(Side, RemotePeer)> {
    let preferred =
        ActiveTarget::from_u8(state.last_remote_target.load(Ordering::Acquire)).to_side();
    let remotes = state.remotes.read().await;
    let generations = remotes
        .iter()
        .map(|(side, peer)| (*side, peer.generation))
        .collect::<HashMap<_, _>>();
    let side = choose_clipboard_side(ActiveTarget::Local, preferred, &generations)?;
    remotes.get(&side).cloned().map(|peer| (side, peer))
}

fn choose_clipboard_side(
    target: ActiveTarget,
    last_remote_target: Option<Side>,
    remote_generations: &HashMap<Side, u64>,
) -> Option<Side> {
    target
        .to_side()
        .filter(|side| remote_generations.contains_key(side))
        .or_else(|| last_remote_target.filter(|side| remote_generations.contains_key(side)))
        .or_else(|| {
            remote_generations
                .iter()
                .max_by_key(|(_, generation)| *generation)
                .map(|(side, _)| *side)
        })
}

fn clipboard_response_matches(
    pending: PendingClipboardRequest,
    request_id: u64,
    side: Side,
    generation: u64,
    target_epoch: u64,
    active_target: ActiveTarget,
) -> bool {
    pending.request_id == request_id
        && pending.side == side
        && pending.generation == generation
        && pending.target_epoch == target_epoch
        && active_target == ActiveTarget::Local
}

fn is_stale_captured_target(captured_target: ActiveTarget, current_target: ActiveTarget) -> bool {
    captured_target != current_target
}

async fn reconcile_target_transition(
    state: &HostState,
    pending_relative: &mut HashMap<Side, (i32, i32)>,
    modifier_flags: &mut ModifierFlags,
    pressed_keys: &mut HashSet<Key>,
) -> ActiveTarget {
    let current_target = ActiveTarget::from_u8(state.active_target.load(Ordering::Relaxed));
    let pending = state.pending_release_sides.swap(0, Ordering::AcqRel);
    for side in Side::ALL {
        if pending & side.release_bit() != 0 {
            flush_relative_for_side(state, pending_relative, side).await;
            send_release_all_to_side(state, side).await;
        }
    }
    if pending != 0 {
        *modifier_flags = ModifierFlags::default();
        pressed_keys.clear();
    }
    current_target
}

fn side_requiring_ordered_flush(captured: &CapturedInput) -> Option<Side> {
    match &captured.event {
        CapturedEvent::Raw(_)
        | CapturedEvent::MouseButton { .. }
        | CapturedEvent::MouseWheel { .. } => captured.target.to_side(),
        CapturedEvent::MouseMoveRelative { .. }
        | CapturedEvent::HostEdgeReached { .. }
        | CapturedEvent::ClipboardPaste
        | CapturedEvent::CopyFileCommand => None,
    }
}

async fn flush_pending_relative(
    state: &HostState,
    pending_relative: &mut HashMap<Side, (i32, i32)>,
) {
    let sides = pending_relative.keys().copied().collect::<Vec<_>>();
    for side in sides {
        flush_relative_for_side(state, pending_relative, side).await;
    }
}

async fn flush_relative_for_side(
    state: &HostState,
    pending_relative: &mut HashMap<Side, (i32, i32)>,
    side: Side,
) {
    let Some((dx, dy)) = pending_relative.remove(&side) else {
        return;
    };
    if dx == 0 && dy == 0 {
        return;
    }
    let message = HostToClientMessage::RelativeMotion { seq: 0, dx, dy };
    let _ = send_to_side(state, side, message, true).await;
}

async fn send_to_side(
    state: &HostState,
    side: Side,
    message: HostToClientMessage,
    drop_if_full: bool,
) -> bool {
    let peer = {
        let remotes = state.remotes.read().await;
        remotes.get(&side).cloned()
    };

    let Some(peer) = peer else {
        warn!(
            "no remote attached for target {:?}; falling back to local control",
            side
        );
        apply_target_change(state, ActiveTarget::Local, "missing remote peer");
        return false;
    };

    let seq = peer.next_seq.fetch_add(1, Ordering::Relaxed);
    let with_seq = assign_sequence(message, seq);

    debug!("forwarding input event to {:?} ({})", side, peer.name);
    match peer.input_tx.try_send(PeerMessage {
        message: with_seq,
        complete: None,
    }) {
        Ok(()) => {}
        Err(TrySendError::Full(_)) => {
            if drop_if_full {
                debug!(
                    "dropping forwarded event for {:?} ({}) due to saturated writer queue",
                    side, peer.name
                );
            } else {
                warn!(
                    "writer queue saturated for {:?} ({}); falling back to local control",
                    side, peer.name
                );
                state
                    .runtime_stats
                    .writer_queue_full_forced_local
                    .fetch_add(1, Ordering::Relaxed);
                state
                    .runtime_stats
                    .recovery_events
                    .fetch_add(1, Ordering::Relaxed);
                apply_target_change(state, ActiveTarget::Local, "writer queue saturated");
            }
            state
                .runtime_stats
                .writer_queue_full_dropped
                .fetch_add(1, Ordering::Relaxed);
            return false;
        }
        Err(TrySendError::Closed(_)) => {
            warn!(
                "failed forwarding to {:?} ({}): writer channel closed",
                side, peer.name
            );
            apply_target_change(state, ActiveTarget::Local, "forwarding failure");
            state
                .runtime_stats
                .recovery_events
                .fetch_add(1, Ordering::Relaxed);
            return false;
        }
    }

    true
}

fn assign_sequence(message: HostToClientMessage, seq: u64) -> HostToClientMessage {
    match message {
        HostToClientMessage::Event { event, .. } => HostToClientMessage::Event { seq, event },
        HostToClientMessage::RelativeMotion { dx, dy, .. } => {
            HostToClientMessage::RelativeMotion { seq, dx, dy }
        }
        HostToClientMessage::ReleaseAll { .. } => HostToClientMessage::ReleaseAll { seq },
        message @ HostToClientMessage::ClipboardPaste { .. }
        | message @ HostToClientMessage::ClipboardRequest { .. } => message,
    }
}

fn wire_event_from_rdev(
    event: EventType,
    modifiers: &mut ModifierFlags,
    pressed_keys: &mut HashSet<Key>,
    layout: &mut LayoutTranslator,
) -> Option<WireEvent> {
    Some(match event {
        EventType::KeyPress(key) => {
            let action = if pressed_keys.insert(key) {
                KeyAction::Down
            } else {
                KeyAction::Repeat
            };
            update_modifier_flags(modifiers, key, true);
            WireEvent::Key {
                action,
                key: wire_key(key, layout, modifiers, true),
                modifiers: modifiers.clone(),
            }
        }
        EventType::KeyRelease(key) => {
            pressed_keys.remove(&key);
            update_modifier_flags(modifiers, key, false);
            WireEvent::Key {
                action: KeyAction::Up,
                key: wire_key(key, layout, modifiers, false),
                modifiers: modifiers.clone(),
            }
        }
        EventType::Wheel { delta_x, delta_y } => WireEvent::Wheel { delta_x, delta_y },
        EventType::ButtonPress(button) => WireEvent::MouseButton {
            button: button_to_wire(button),
            pressed: true,
        },
        EventType::ButtonRelease(button) => WireEvent::MouseButton {
            button: button_to_wire(button),
            pressed: false,
        },
        EventType::MouseMove { .. } => return None,
    })
}

fn update_modifier_flags(flags: &mut ModifierFlags, key: Key, down: bool) {
    let slot = match key {
        Key::ShiftLeft => &mut flags.left_shift,
        Key::ShiftRight => &mut flags.right_shift,
        Key::ControlLeft => &mut flags.left_control,
        Key::ControlRight => &mut flags.right_control,
        Key::Alt => &mut flags.left_alt,
        Key::AltGr => &mut flags.right_alt,
        Key::MetaLeft => &mut flags.left_meta,
        Key::MetaRight => &mut flags.right_meta,
        _ => return,
    };
    *slot = down;
}

fn wire_key(
    key: Key,
    layout: &mut LayoutTranslator,
    modifiers: &ModifierFlags,
    translate: bool,
) -> WireKey {
    let physical_code = crate::macos_inject::keycode_for_key(key);
    WireKey {
        logical: physical_code
            .filter(|_| translate)
            .and_then(|code| layout.translate(code, modifiers))
            .unwrap_or_else(|| format!("{key:?}")),
        physical_code,
    }
}

#[cfg(test)]
fn wire_key_identity(key: &WireKey) -> String {
    key.physical_code
        .map(|code| format!("physical:{code}"))
        .unwrap_or_else(|| format!("logical:{}", key.logical))
}

fn button_to_wire(button: rdev::Button) -> u8 {
    match button {
        rdev::Button::Left => 1,
        rdev::Button::Middle => 2,
        rdev::Button::Right => 3,
        rdev::Button::Unknown(value) => value,
    }
}

async fn send_release_all_to_side(state: &HostState, side: Side) {
    let peer = {
        let remotes = state.remotes.read().await;
        remotes.get(&side).cloned()
    };

    let Some(peer) = peer else {
        return;
    };

    let seq = peer.next_seq.fetch_add(1, Ordering::Relaxed);
    if !send_release_request(&peer, HostToClientMessage::ReleaseAll { seq }).await {
        warn!("failed sending release-all to {:?} ({})", side, peer.name);
        state
            .runtime_stats
            .recovery_events
            .fetch_add(1, Ordering::Relaxed);
        if ActiveTarget::from_u8(state.active_target.load(Ordering::Relaxed)).to_side()
            == Some(side)
        {
            apply_target_change(state, ActiveTarget::Local, "release-all delivery failure");
        }
    }
}

async fn send_release_request(peer: &RemotePeer, message: HostToClientMessage) -> bool {
    let (complete_tx, complete_rx) = tokio::sync::oneshot::channel();
    let request = PeerMessage {
        message,
        complete: Some(complete_tx),
    };
    let sent = tokio::time::timeout(Duration::from_millis(500), peer.input_tx.send(request))
        .await
        .is_ok_and(|result| result.is_ok());
    if !sent {
        return false;
    }

    match tokio::time::timeout(Duration::from_millis(500), complete_rx).await {
        Ok(Ok(written)) => written,
        Ok(Err(_)) | Err(_) => false,
    }
}

async fn release_all_remote_inputs(state: &HostState) {
    for side in Side::ALL {
        send_release_all_to_side(state, side).await;
    }
}

async fn maybe_switch_to_remote_on_host_edge(state: &HostState, edge: ScreenEdge) {
    let mode = RemotePointerMode::from_u8(state.remote_pointer_mode.load(Ordering::Relaxed));
    if mode != RemotePointerMode::EdgeToEdge {
        return;
    }

    let active = ActiveTarget::from_u8(state.active_target.load(Ordering::Relaxed));
    if !matches!(active, ActiveTarget::Local) {
        return;
    }

    let side = Side::from(edge);
    switch_target_if_attached(state, ActiveTarget::from(side), "host edge reached").await;
}

fn saturating_add_i32(lhs: i32, rhs: i32) -> i32 {
    lhs.saturating_add(rhs)
}

fn dev_smoke_enabled() -> bool {
    std::env::var("MEOW_DEV_SMOKE")
        .map(|v| matches!(v.as_str(), "1" | "true" | "yes" | "on"))
        .unwrap_or(false)
}

fn bench_flush_enabled() -> bool {
    std::env::var("MEOW_BENCH_FLUSH")
        .map(|v| matches!(v.as_str(), "1" | "true" | "yes" | "on"))
        .unwrap_or(false)
}

fn skip_permissions_for_synthetic_mode() -> bool {
    dev_smoke_enabled() || bench_flush_enabled()
}

fn configured_flush_tick_ms() -> u64 {
    const DEFAULT_FLUSH_TICK_MS: u64 = 2;
    match std::env::var("MEOW_FLUSH_TICK_MS") {
        Ok(raw) => match raw.parse::<u64>() {
            Ok(parsed) if parsed > 0 => parsed,
            Ok(_) | Err(_) => {
                warn!(
                    "invalid MEOW_FLUSH_TICK_MS value {:?}; using default {}ms",
                    raw, DEFAULT_FLUSH_TICK_MS
                );
                DEFAULT_FLUSH_TICK_MS
            }
        },
        Err(_) => DEFAULT_FLUSH_TICK_MS,
    }
}

fn captured_input_channel_capacity() -> usize {
    std::env::var("MEOW_CAPTURED_INPUT_CHAN_CAP")
        .ok()
        .and_then(|v| v.parse::<usize>().ok())
        .filter(|v| *v > 0)
        .unwrap_or(8192)
}

fn peer_writer_channel_capacity() -> usize {
    std::env::var("MEOW_PEER_WRITER_CHAN_CAP")
        .ok()
        .and_then(|v| v.parse::<usize>().ok())
        .filter(|v| *v > 0)
        .unwrap_or(2048)
}

fn env_side(var_name: &str) -> Side {
    match std::env::var(var_name) {
        Ok(v) if v.eq_ignore_ascii_case("left") => Side::Left,
        Ok(v) if v.eq_ignore_ascii_case("up") => Side::Up,
        Ok(v) if v.eq_ignore_ascii_case("down") => Side::Down,
        _ => Side::Right,
    }
}

async fn run_dev_synthetic_input(tx: mpsc::Sender<CapturedInput>, state: HostState) {
    use tokio::time::{Duration, sleep};

    let side = env_side("MEOW_DEV_SIDE");
    info!("dev smoke synthetic input active for side {:?}", side);

    let mut seq_idx: u64 = 0;
    let mut target_initialized = false;
    loop {
        let attached = {
            let remotes = state.remotes.read().await;
            remotes.contains_key(&side)
        };

        if attached {
            let target = ActiveTarget::from(side);
            if should_initialize_synthetic_target(attached, target_initialized) {
                apply_target_change(&state, target, "dev smoke synthetic input");
                target_initialized = true;
            }
            let event = match seq_idx % 16 {
                0 => normalize_non_motion_event(EventType::KeyPress(Key::KeyM)),
                1 => normalize_non_motion_event(EventType::KeyRelease(Key::KeyM)),
                2 => normalize_non_motion_event(EventType::KeyPress(Key::KeyE)),
                3 => normalize_non_motion_event(EventType::KeyRelease(Key::KeyE)),
                _ => CapturedEvent::MouseMoveRelative {
                    dx: if seq_idx.is_multiple_of(2) { 4 } else { -3 },
                    dy: if seq_idx.is_multiple_of(3) { 2 } else { -2 },
                },
            };

            if tx.send(CapturedInput { target, event }).await.is_err() {
                break;
            }
            seq_idx = seq_idx.saturating_add(1);
            sleep(Duration::from_millis(12)).await;
        } else {
            target_initialized = false;
            sleep(Duration::from_millis(20)).await;
        }
    }
}

fn bench_event_rate_hz() -> u64 {
    std::env::var("MEOW_BENCH_EVENT_RATE_HZ")
        .ok()
        .and_then(|v| v.parse::<u64>().ok())
        .filter(|v| *v > 0)
        .unwrap_or(1000)
}

fn bench_axis_delta(var_name: &str, default: i32) -> i32 {
    std::env::var(var_name)
        .ok()
        .and_then(|v| v.parse::<i32>().ok())
        .unwrap_or(default)
}

async fn run_bench_synthetic_input(tx: mpsc::Sender<CapturedInput>, state: HostState) {
    use tokio::time::{Duration, sleep};

    let side = env_side("MEOW_BENCH_SIDE");
    let event_rate_hz = bench_event_rate_hz();
    let interval = Duration::from_nanos((1_000_000_000u64 / event_rate_hz).max(1));
    let dx = bench_axis_delta("MEOW_BENCH_DX", 3);
    let dy = bench_axis_delta("MEOW_BENCH_DY", 2);
    info!(
        "bench synthetic input active side={:?} rate_hz={} dx={} dy={}",
        side, event_rate_hz, dx, dy
    );

    let mut seq_idx: u64 = 0;
    let mut target_initialized = false;
    loop {
        let attached = {
            let remotes = state.remotes.read().await;
            remotes.contains_key(&side)
        };

        if attached {
            let target = ActiveTarget::from(side);
            if should_initialize_synthetic_target(attached, target_initialized) {
                apply_target_change(&state, target, "flush benchmark synthetic input");
                target_initialized = true;
            }
            let signed_dx = if seq_idx.is_multiple_of(2) { dx } else { -dx };
            let signed_dy = if seq_idx.is_multiple_of(3) { dy } else { -dy };
            let event = CapturedEvent::MouseMoveRelative {
                dx: signed_dx,
                dy: signed_dy,
            };
            if tx.send(CapturedInput { target, event }).await.is_err() {
                break;
            }
            seq_idx = seq_idx.saturating_add(1);
            sleep(interval).await;
        } else {
            target_initialized = false;
            sleep(Duration::from_millis(10)).await;
        }
    }
}

fn should_initialize_synthetic_target(attached: bool, initialized: bool) -> bool {
    attached && !initialized
}

#[cfg(test)]
mod tests {
    use super::*;

    async fn test_forward_state(side: Side, input_tx: mpsc::Sender<PeerMessage>) -> HostState {
        let state = HostState::new_for_test();
        state.next_remote_generation.store(2, Ordering::Relaxed);
        state.remotes.write().await.insert(
            side,
            RemotePeer {
                input_tx,
                next_seq: Arc::new(std::sync::atomic::AtomicU64::new(0)),
                connection: None,
                remote_id: iroh::EndpointId::from(iroh::SecretKey::generate().public()),
                generation: 1,
                name: "test-peer".to_string(),
            },
        );
        state
    }

    #[test]
    fn stale_remote_disconnect_does_not_match_replacement() {
        let (input_tx, _input_rx) = mpsc::channel(1);
        let current_id = iroh::SecretKey::generate().public();
        let stale_id = iroh::SecretKey::generate().public();
        let current = RemotePeer {
            input_tx,
            next_seq: Arc::new(std::sync::atomic::AtomicU64::new(0)),
            connection: None,
            remote_id: current_id,
            generation: 2,
            name: "current-peer".to_string(),
        };

        assert!(is_current_remote(Some(&current), current_id, 2));
        assert!(!is_current_remote(Some(&current), current_id, 1));
        assert!(!is_current_remote(Some(&current), stale_id, 2));
    }

    #[test]
    fn side_reservation_rejects_duplicate_without_replacing_current_remote() {
        let (first_tx, _first_rx) = mpsc::channel(1);
        let (second_tx, _second_rx) = mpsc::channel(1);
        let first_id = iroh::SecretKey::generate().public();
        let second_id = iroh::SecretKey::generate().public();
        let mut remotes = HashMap::new();

        assert!(insert_remote_if_vacant(
            &mut remotes,
            Side::Right,
            RemotePeer {
                input_tx: first_tx,
                next_seq: Arc::new(std::sync::atomic::AtomicU64::new(1)),
                connection: None,
                remote_id: first_id,
                generation: 1,
                name: "first-peer".to_string(),
            },
        ));
        assert!(!insert_remote_if_vacant(
            &mut remotes,
            Side::Right,
            RemotePeer {
                input_tx: second_tx,
                next_seq: Arc::new(std::sync::atomic::AtomicU64::new(1)),
                connection: None,
                remote_id: second_id,
                generation: 2,
                name: "second-peer".to_string(),
            },
        ));

        let current = remotes
            .get(&Side::Right)
            .expect("right remote should remain");
        assert_eq!(current.remote_id, first_id);
        assert_eq!(current.generation, 1);
    }

    #[test]
    fn stale_remote_can_be_pruned_before_reconnect_reservation() {
        let (stale_tx, _stale_rx) = mpsc::channel(1);
        let (new_tx, _new_rx) = mpsc::channel(1);
        let stale_id = iroh::SecretKey::generate().public();
        let new_id = iroh::SecretKey::generate().public();
        let mut remotes = HashMap::new();
        remotes.insert(
            Side::Right,
            RemotePeer {
                input_tx: stale_tx,
                next_seq: Arc::new(std::sync::atomic::AtomicU64::new(1)),
                connection: None,
                remote_id: stale_id,
                generation: 1,
                name: "stale-peer".to_string(),
            },
        );

        let removed = remove_remote_if(&mut remotes, Side::Right, |_| true)
            .expect("closed remote should be removed");
        assert_eq!(removed.remote_id, stale_id);
        assert!(insert_remote_if_vacant(
            &mut remotes,
            Side::Right,
            RemotePeer {
                input_tx: new_tx,
                next_seq: Arc::new(std::sync::atomic::AtomicU64::new(1)),
                connection: None,
                remote_id: new_id,
                generation: 2,
                name: "new-peer".to_string(),
            },
        ));
        assert_eq!(remotes.get(&Side::Right).unwrap().remote_id, new_id);
    }

    #[tokio::test]
    async fn closed_connection_is_recognized_as_stale() {
        let server = Endpoint::builder(presets::N0)
            .alpns(vec![ALPN.to_vec()])
            .bind()
            .await
            .expect("bind server endpoint");
        let client = Endpoint::builder(presets::N0)
            .alpns(vec![ALPN.to_vec()])
            .bind()
            .await
            .expect("bind client endpoint");
        let server_addr = server.addr();
        let accept_task = tokio::spawn(async move {
            server
                .accept()
                .await
                .expect("accept incoming")
                .await
                .expect("complete incoming handshake")
        });

        let client_connection = client
            .connect(server_addr, ALPN)
            .await
            .expect("connect to server");
        let server_connection = accept_task.await.expect("join accept task");
        client_connection.close(0u32.into(), b"test close");
        tokio::time::timeout(Duration::from_secs(2), server_connection.closed())
            .await
            .expect("server should observe connection close");

        let (input_tx, _input_rx) = mpsc::channel(1);
        let mut remotes = HashMap::from([(
            Side::Right,
            RemotePeer {
                input_tx,
                next_seq: Arc::new(std::sync::atomic::AtomicU64::new(1)),
                connection: Some(server_connection),
                remote_id: iroh::SecretKey::generate().public(),
                generation: 1,
                name: "closed-peer".to_string(),
            },
        )]);

        assert!(remove_closed_remote_if(&mut remotes, Side::Right).is_some());
        assert!(remotes.is_empty());
        client.close().await;
    }

    #[test]
    fn host_facing_edge_matches_layout() {
        assert!(ScreenEdge::Left.is_host_facing_for(Side::Right));
        assert!(ScreenEdge::Right.is_host_facing_for(Side::Left));
        assert!(ScreenEdge::Down.is_host_facing_for(Side::Up));
        assert!(ScreenEdge::Up.is_host_facing_for(Side::Down));
        assert!(!ScreenEdge::Right.is_host_facing_for(Side::Right));
        assert!(!ScreenEdge::Up.is_host_facing_for(Side::Up));
    }

    #[test]
    fn opposite_directional_shortcut_returns_to_local() {
        assert_eq!(
            ActiveTarget::Right.resolve_directional(ActiveTarget::Left),
            ActiveTarget::Local
        );
        assert_eq!(
            ActiveTarget::Left.resolve_directional(ActiveTarget::Right),
            ActiveTarget::Local
        );
        assert_eq!(
            ActiveTarget::Up.resolve_directional(ActiveTarget::Down),
            ActiveTarget::Local
        );
        assert_eq!(
            ActiveTarget::Down.resolve_directional(ActiveTarget::Up),
            ActiveTarget::Local
        );
    }

    #[test]
    fn directional_shortcut_keeps_requested_target_when_not_opposite() {
        assert_eq!(
            ActiveTarget::Local.resolve_directional(ActiveTarget::Right),
            ActiveTarget::Right
        );
        assert_eq!(
            ActiveTarget::Right.resolve_directional(ActiveTarget::Right),
            ActiveTarget::Right
        );
        assert_eq!(
            ActiveTarget::Right.resolve_directional(ActiveTarget::Up),
            ActiveTarget::Up
        );
    }

    #[test]
    fn clipboard_uses_active_remote_or_last_connected_remote() {
        let remotes = HashMap::from([(Side::Left, 1), (Side::Right, 2)]);
        assert_eq!(
            choose_clipboard_side(ActiveTarget::Right, Some(Side::Left), &remotes),
            Some(Side::Right)
        );
        assert_eq!(
            choose_clipboard_side(ActiveTarget::Local, Some(Side::Left), &remotes),
            Some(Side::Left)
        );
        assert_eq!(
            choose_clipboard_side(ActiveTarget::Local, Some(Side::Down), &remotes),
            Some(Side::Right)
        );
        assert_eq!(
            choose_clipboard_side(ActiveTarget::Local, None, &HashMap::new()),
            None
        );
    }

    #[test]
    fn clipboard_response_rejects_focus_or_generation_changes() {
        let pending = PendingClipboardRequest {
            request_id: 7,
            side: Side::Right,
            generation: 3,
            target_epoch: 2,
        };
        assert!(clipboard_response_matches(
            pending,
            7,
            Side::Right,
            3,
            2,
            ActiveTarget::Local
        ));
        assert!(!clipboard_response_matches(
            pending,
            7,
            Side::Right,
            4,
            2,
            ActiveTarget::Local
        ));
        assert!(!clipboard_response_matches(
            pending,
            7,
            Side::Right,
            3,
            3,
            ActiveTarget::Local
        ));
        assert!(!clipboard_response_matches(
            pending,
            7,
            Side::Right,
            3,
            2,
            ActiveTarget::Right
        ));
    }

    #[test]
    fn saturating_add_protects_overflow() {
        assert_eq!(saturating_add_i32(i32::MAX, 10), i32::MAX);
        assert_eq!(saturating_add_i32(i32::MIN, -10), i32::MIN);
    }

    #[test]
    fn screen_edge_maps_to_side() {
        assert_eq!(Side::from(ScreenEdge::Left), Side::Left);
        assert_eq!(Side::from(ScreenEdge::Right), Side::Right);
        assert_eq!(Side::from(ScreenEdge::Up), Side::Up);
        assert_eq!(Side::from(ScreenEdge::Down), Side::Down);
    }

    #[test]
    fn physical_key_identity_is_stable_across_logical_release_changes() {
        let press = WireKey {
            physical_code: Some(37),
            logical: "A".to_string(),
        };
        let release = WireKey {
            physical_code: Some(37),
            logical: "KeyL".to_string(),
        };
        assert_eq!(wire_key_identity(&press), wire_key_identity(&release));
    }

    #[test]
    fn control_press_and_release_update_forwarded_modifier_state() {
        let mut modifiers = ModifierFlags::default();
        let mut pressed_keys = HashSet::new();
        let mut layout = LayoutTranslator::new();

        let press = wire_event_from_rdev(
            EventType::KeyPress(Key::ControlLeft),
            &mut modifiers,
            &mut pressed_keys,
            &mut layout,
        );
        assert!(matches!(
            press,
            Some(WireEvent::Key {
                action: KeyAction::Down,
                modifiers: ModifierFlags {
                    left_control: true,
                    ..
                },
                ..
            })
        ));

        let release = wire_event_from_rdev(
            EventType::KeyRelease(Key::ControlLeft),
            &mut modifiers,
            &mut pressed_keys,
            &mut layout,
        );
        assert!(matches!(
            release,
            Some(WireEvent::Key {
                action: KeyAction::Up,
                modifiers: ModifierFlags {
                    left_control: false,
                    ..
                },
                ..
            })
        ));
        assert!(pressed_keys.is_empty());
        assert_eq!(modifiers, ModifierFlags::default());
    }

    #[test]
    fn standard_mouse_buttons_have_stable_wire_values() {
        assert_eq!(button_to_wire(rdev::Button::Left), 1);
        assert_eq!(button_to_wire(rdev::Button::Middle), 2);
        assert_eq!(button_to_wire(rdev::Button::Right), 3);
    }

    #[test]
    fn ordered_discrete_events_flush_only_for_remote_targets() {
        let remote = CapturedInput {
            target: ActiveTarget::Right,
            event: CapturedEvent::MouseWheel {
                delta_x: 1,
                delta_y: -1,
            },
        };
        let local_motion = CapturedInput {
            target: ActiveTarget::Local,
            event: CapturedEvent::MouseMoveRelative { dx: 1, dy: 1 },
        };
        let edge = CapturedInput {
            target: ActiveTarget::Local,
            event: CapturedEvent::HostEdgeReached {
                edge: ScreenEdge::Right,
            },
        };

        assert_eq!(side_requiring_ordered_flush(&remote), Some(Side::Right));
        assert_eq!(side_requiring_ordered_flush(&local_motion), None);
        assert_eq!(side_requiring_ordered_flush(&edge), None);
    }

    #[test]
    fn captured_events_from_previous_target_are_discarded() {
        assert!(is_stale_captured_target(
            ActiveTarget::Right,
            ActiveTarget::Local
        ));
        assert!(!is_stale_captured_target(
            ActiveTarget::Right,
            ActiveTarget::Right
        ));
    }

    #[test]
    fn synthetic_target_is_initialized_once_per_attachment() {
        assert!(should_initialize_synthetic_target(true, false));
        assert!(!should_initialize_synthetic_target(true, true));
        assert!(!should_initialize_synthetic_target(false, false));
    }

    #[tokio::test]
    async fn transition_flushes_motion_before_release_all() {
        let (input_tx, mut input_rx) = mpsc::channel(4);
        let state = test_forward_state(Side::Right, input_tx).await;
        let order_task = tokio::spawn(async move {
            assert!(matches!(
                input_rx.recv().await,
                Some(PeerMessage {
                    message: HostToClientMessage::RelativeMotion { dx: 3, dy: 4, .. },
                    ..
                })
            ));
            let release = input_rx.recv().await.expect("release-all message");
            assert!(matches!(
                release.message,
                HostToClientMessage::ReleaseAll { .. }
            ));
            release
                .complete
                .expect("release completion")
                .send(true)
                .expect("release completion receiver");
        });
        state
            .pending_release_sides
            .store(Side::Right.release_bit(), Ordering::Release);
        let mut pending_relative = HashMap::from([(Side::Right, (3, 4))]);
        let mut modifier_flags = ModifierFlags {
            left_control: true,
            ..ModifierFlags::default()
        };
        let mut pressed_keys = HashSet::from([Key::ControlLeft]);

        reconcile_target_transition(
            &state,
            &mut pending_relative,
            &mut modifier_flags,
            &mut pressed_keys,
        )
        .await;

        assert_eq!(modifier_flags, ModifierFlags::default());
        assert!(pressed_keys.is_empty());
        order_task.await.expect("writer order task");
    }

    #[tokio::test]
    async fn closed_writer_records_release_recovery_and_returns_local() {
        let (input_tx, input_rx) = mpsc::channel(1);
        drop(input_rx);
        let state = test_forward_state(Side::Right, input_tx).await;
        state
            .active_target
            .store(ActiveTarget::Right.to_u8(), Ordering::Release);

        send_release_all_to_side(&state, Side::Right).await;

        assert_eq!(
            ActiveTarget::from_u8(state.active_target.load(Ordering::Acquire)),
            ActiveTarget::Local
        );
        assert_eq!(
            state.runtime_stats.recovery_events.load(Ordering::Acquire),
            1
        );
    }

    #[tokio::test]
    async fn changing_relay_url_preserves_host_endpoint_id() {
        let secret_key = iroh::SecretKey::generate();
        let expected_id = iroh::EndpointId::from(secret_key.public());

        let default_endpoint = crate::relay::apply_relay_mode(
            Endpoint::builder(presets::N0)
                .secret_key(secret_key.clone())
                .alpns(vec![ALPN.to_vec()]),
            None,
            None,
        )
        .bind()
        .await
        .expect("bind default relay endpoint");
        assert_eq!(default_endpoint.id(), expected_id);
        default_endpoint.close().await;

        let relay_a = crate::relay::parse_relay_url("https://relay-a.example.invalid")
            .expect("valid relay a");
        let custom_a = crate::relay::apply_relay_mode(
            Endpoint::builder(presets::N0)
                .secret_key(secret_key.clone())
                .alpns(vec![ALPN.to_vec()]),
            Some(&relay_a),
            None,
        )
        .bind()
        .await
        .expect("bind custom relay a endpoint");
        assert_eq!(custom_a.id(), expected_id);
        custom_a.close().await;

        let relay_b = crate::relay::parse_relay_url("https://relay-b.example.invalid")
            .expect("valid relay b");
        let custom_b = crate::relay::apply_relay_mode(
            Endpoint::builder(presets::N0)
                .secret_key(secret_key)
                .alpns(vec![ALPN.to_vec()]),
            Some(&relay_b),
            Some("relay-token"),
        )
        .bind()
        .await
        .expect("bind custom relay b endpoint");
        assert_eq!(custom_b.id(), expected_id);
        custom_b.close().await;
    }
}
