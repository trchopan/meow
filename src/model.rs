use std::{
    collections::HashMap,
    fmt,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicU8, AtomicU64},
    },
};

use clap::ValueEnum;
use iroh::EndpointId;
use rdev::EventType;
use serde::{Deserialize, Serialize};
use tokio::sync::{Notify, RwLock, mpsc};

use crate::protocol::HostToClientMessage;

pub(crate) type TransferRegistry = Arc<Mutex<HashMap<String, crate::transfer::TransferGrant>>>;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, ValueEnum)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Side {
    Left,
    Right,
    Up,
    Down,
}

impl Side {
    pub(crate) const ALL: [Self; 4] = [Self::Left, Self::Right, Self::Up, Self::Down];

    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Self::Left => "left",
            Self::Right => "right",
            Self::Up => "up",
            Self::Down => "down",
        }
    }

    pub(crate) fn release_bit(self) -> u8 {
        match self {
            Self::Left => 1 << 0,
            Self::Right => 1 << 1,
            Self::Up => 1 << 2,
            Self::Down => 1 << 3,
        }
    }

    pub(crate) fn opposite(self) -> Self {
        match self {
            Self::Left => Self::Right,
            Self::Right => Self::Left,
            Self::Up => Self::Down,
            Self::Down => Self::Up,
        }
    }
}

impl fmt::Display for Side {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, ValueEnum)]
#[serde(rename_all = "snake_case")]
pub(crate) enum RemotePointerMode {
    EdgeToEdge,
    Confine,
}

impl RemotePointerMode {
    pub(crate) fn to_u8(self) -> u8 {
        match self {
            Self::EdgeToEdge => 0,
            Self::Confine => 1,
        }
    }

    pub(crate) fn from_u8(value: u8) -> Self {
        match value {
            1 => Self::Confine,
            _ => Self::EdgeToEdge,
        }
    }
}

impl fmt::Display for RemotePointerMode {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let s = match self {
            Self::EdgeToEdge => "edge-to-edge",
            Self::Confine => "confine",
        };
        write!(f, "{s}")
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum ScreenEdge {
    Left,
    Right,
    Up,
    Down,
}

impl ScreenEdge {
    pub(crate) fn is_host_facing_for(self, side: Side) -> bool {
        Side::from(self) == side.opposite()
    }
}

impl From<Side> for ScreenEdge {
    fn from(side: Side) -> Self {
        match side {
            Side::Left => Self::Left,
            Side::Right => Self::Right,
            Side::Up => Self::Up,
            Side::Down => Self::Down,
        }
    }
}

impl From<ScreenEdge> for Side {
    fn from(edge: ScreenEdge) -> Self {
        match edge {
            ScreenEdge::Left => Self::Left,
            ScreenEdge::Right => Self::Right,
            ScreenEdge::Up => Self::Up,
            ScreenEdge::Down => Self::Down,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum ActiveTarget {
    Local,
    Left,
    Right,
    Up,
    Down,
}

impl ActiveTarget {
    pub(crate) fn to_u8(self) -> u8 {
        match self {
            Self::Local => 0,
            Self::Left => 1,
            Self::Right => 2,
            Self::Up => 3,
            Self::Down => 4,
        }
    }

    pub(crate) fn from_u8(value: u8) -> Self {
        match value {
            1 => Self::Left,
            2 => Self::Right,
            3 => Self::Up,
            4 => Self::Down,
            _ => Self::Local,
        }
    }

    pub(crate) fn to_side(self) -> Option<Side> {
        match self {
            Self::Local => None,
            Self::Left => Some(Side::Left),
            Self::Right => Some(Side::Right),
            Self::Up => Some(Side::Up),
            Self::Down => Some(Side::Down),
        }
    }

    pub(crate) fn resolve_directional(self, requested: Self) -> Self {
        if let (Some(active_side), Some(requested_side)) = (self.to_side(), requested.to_side())
            && active_side.opposite() == requested_side
        {
            Self::Local
        } else {
            requested
        }
    }
}

impl From<Side> for ActiveTarget {
    fn from(value: Side) -> Self {
        match value {
            Side::Left => Self::Left,
            Side::Right => Self::Right,
            Side::Up => Self::Up,
            Side::Down => Self::Down,
        }
    }
}

impl fmt::Display for ActiveTarget {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self.to_side() {
            Some(side) => write!(f, "{side}"),
            None => f.write_str("local"),
        }
    }
}

#[derive(Debug)]
pub(crate) struct CapturedInput {
    pub(crate) target: ActiveTarget,
    pub(crate) event: CapturedEvent,
}

#[derive(Debug)]
pub(crate) enum CapturedEvent {
    Raw(EventType),
    MouseButton { button: rdev::Button, pressed: bool },
    MouseWheel { delta_x: i64, delta_y: i64 },
    MouseMoveRelative { dx: i32, dy: i32 },
    HostEdgeReached { edge: ScreenEdge },
    ClipboardPaste,
    CopyFileCommand,
}

#[derive(Clone)]
pub(crate) struct RemotePeer {
    pub(crate) input_tx: mpsc::Sender<PeerMessage>,
    pub(crate) next_seq: Arc<AtomicU64>,
    pub(crate) connection: Option<iroh::endpoint::Connection>,
    pub(crate) remote_id: EndpointId,
    pub(crate) generation: u64,
    pub(crate) name: String,
}

pub(crate) struct PeerMessage {
    pub(crate) message: HostToClientMessage,
    pub(crate) complete: Option<tokio::sync::oneshot::Sender<bool>>,
}

#[derive(Clone)]
pub(crate) struct HostState {
    pub(crate) blob_runtime: Arc<crate::blob::BlobRuntime>,
    pub(crate) endpoint_id: EndpointId,
    pub(crate) relay_url: Option<String>,
    pub(crate) relay_auth_enabled: bool,
    pub(crate) transition_lock: Arc<Mutex<()>>,
    pub(crate) active_target: Arc<AtomicU8>,
    pub(crate) remote_pointer_mode: Arc<AtomicU8>,
    pub(crate) pointer_lock_active: Arc<AtomicBool>,
    pub(crate) pointer_hidden: Arc<AtomicBool>,
    pub(crate) pinned_pointer_pos: Arc<Mutex<Option<(f64, f64)>>>,
    pub(crate) pointer_lock_recovery_running: Arc<AtomicBool>,
    pub(crate) pointer_lock_recovery_target: Arc<AtomicU8>,
    pub(crate) pointer_lock_recovery_generation: Arc<AtomicU64>,
    pub(crate) pointer_tap_healthy: Arc<AtomicBool>,
    pub(crate) remotes: Arc<RwLock<HashMap<Side, RemotePeer>>>,
    pub(crate) next_remote_generation: Arc<AtomicU64>,
    pub(crate) pending_release_sides: Arc<AtomicU8>,
    pub(crate) last_remote_target: Arc<AtomicU8>,
    pub(crate) target_epoch: Arc<AtomicU64>,
    pub(crate) next_clipboard_request: Arc<AtomicU64>,
    pub(crate) pending_clipboard_request: Arc<Mutex<Option<PendingClipboardRequest>>>,
    pub(crate) transfer_registry: TransferRegistry,
    pub(crate) runtime_stats: Arc<RuntimeStats>,
    pub(crate) shutdown_requested: Arc<AtomicBool>,
    pub(crate) shutdown_notify: Arc<Notify>,
}

impl HostState {
    pub(crate) fn new(
        endpoint_id: EndpointId,
        relay_url: Option<String>,
        relay_auth_enabled: bool,
        remote_pointer_mode: RemotePointerMode,
        blob_runtime: Arc<crate::blob::BlobRuntime>,
        transfer_registry: TransferRegistry,
    ) -> Self {
        Self {
            blob_runtime,
            endpoint_id,
            relay_url,
            relay_auth_enabled,
            transition_lock: Arc::new(Mutex::new(())),
            active_target: Arc::new(AtomicU8::new(ActiveTarget::Local.to_u8())),
            remote_pointer_mode: Arc::new(AtomicU8::new(remote_pointer_mode.to_u8())),
            pointer_lock_active: Arc::new(AtomicBool::new(false)),
            pointer_hidden: Arc::new(AtomicBool::new(false)),
            pinned_pointer_pos: Arc::new(Mutex::new(None)),
            pointer_lock_recovery_running: Arc::new(AtomicBool::new(false)),
            pointer_lock_recovery_target: Arc::new(AtomicU8::new(ActiveTarget::Local.to_u8())),
            pointer_lock_recovery_generation: Arc::new(AtomicU64::new(0)),
            pointer_tap_healthy: Arc::new(AtomicBool::new(false)),
            remotes: Arc::new(RwLock::new(HashMap::new())),
            next_remote_generation: Arc::new(AtomicU64::new(1)),
            pending_release_sides: Arc::new(AtomicU8::new(0)),
            last_remote_target: Arc::new(AtomicU8::new(ActiveTarget::Local.to_u8())),
            target_epoch: Arc::new(AtomicU64::new(0)),
            next_clipboard_request: Arc::new(AtomicU64::new(1)),
            pending_clipboard_request: Arc::new(Mutex::new(None)),
            transfer_registry,
            runtime_stats: Arc::new(RuntimeStats::default()),
            shutdown_requested: Arc::new(AtomicBool::new(false)),
            shutdown_notify: Arc::new(Notify::new()),
        }
    }

    #[cfg(test)]
    pub(crate) fn new_for_test() -> Self {
        Self::new(
            EndpointId::from(iroh::SecretKey::generate().public()),
            None,
            false,
            RemotePointerMode::EdgeToEdge,
            crate::blob::BlobRuntime::disabled(),
            Arc::new(Mutex::new(HashMap::new())),
        )
    }
}

#[derive(Debug, Clone, Copy)]
pub(crate) struct PendingClipboardRequest {
    pub(crate) request_id: u64,
    pub(crate) side: Side,
    pub(crate) generation: u64,
    pub(crate) target_epoch: u64,
}

#[derive(Default)]
pub(crate) struct RuntimeStats {
    pub(crate) captured_events: AtomicU64,
    pub(crate) normalized_events: AtomicU64,
    pub(crate) replay_failures: AtomicU64,
    pub(crate) capture_tap_user_disabled: AtomicU64,
    pub(crate) recovery_events: AtomicU64,
    pub(crate) captured_queue_full_mouse_dropped: AtomicU64,
    pub(crate) captured_queue_full_non_mouse_dropped: AtomicU64,
    pub(crate) writer_queue_full_dropped: AtomicU64,
    pub(crate) writer_queue_full_forced_local: AtomicU64,
    pub(crate) capture_tap_stopped: AtomicU64,
}
