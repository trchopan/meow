use std::{
    fs,
    io::{ErrorKind, Write},
    path::{Path, PathBuf},
};

use anyhow::{Context, Result, anyhow, bail};
use iroh::{EndpointId, SecretKey};
use rand::{Rng, distributions::Alphanumeric, thread_rng};
use serde::{Deserialize, Serialize};

use crate::cli::OverlayPosition;
use crate::input::{
    DEFAULT_COPY_FILE_KEY, DEFAULT_DETACH_KEY, DEFAULT_DOWN_KEY, DEFAULT_EDGE_DWELL_MS,
    DEFAULT_EDGE_ZONE_PX, DEFAULT_LEFT_KEY, DEFAULT_PASTE_KEY, DEFAULT_RIGHT_KEY, DEFAULT_UP_KEY,
    DetachChord, default_copy_file_key, default_detach_key, default_down_key, default_left_key,
    default_paste_key, default_right_key, default_up_key, parse_copy_file_chord,
    parse_detach_chord, parse_directional_chord, parse_paste_chord,
};
use crate::model::{RemotePointerMode, Side};
use crate::presentation::{print_identity_reset_complete, print_rotate_secret_complete};

fn default_remote_pointer_mode() -> RemotePointerMode {
    RemotePointerMode::EdgeToEdge
}

fn default_edge_zone_px() -> u32 {
    DEFAULT_EDGE_ZONE_PX
}

fn default_edge_dwell_ms() -> u64 {
    DEFAULT_EDGE_DWELL_MS
}

fn default_attach_side() -> Side {
    Side::Right
}

fn default_overlay_position() -> OverlayPosition {
    OverlayPosition::TopRight
}

fn default_overlay_idle_ms() -> u64 {
    1500
}

#[derive(Debug, Clone)]
pub(crate) struct ShortcutChords {
    pub(crate) detach: DetachChord,
    pub(crate) paste: DetachChord,
    pub(crate) copy_file: DetachChord,
    pub(crate) up: DetachChord,
    pub(crate) down: DetachChord,
    pub(crate) left: DetachChord,
    pub(crate) right: DetachChord,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub(crate) struct RelayConfigFile {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) token: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub(crate) struct HostConfig {
    #[serde(default = "default_edge_zone_px")]
    pub(crate) edge_zone_px: u32,
    #[serde(default = "default_edge_dwell_ms")]
    pub(crate) edge_dwell_ms: u64,
    #[serde(default = "default_remote_pointer_mode")]
    pub(crate) pointer_mode: RemotePointerMode,
    #[serde(default = "default_detach_key")]
    pub(crate) detach_key: String,
    #[serde(default = "default_paste_key")]
    pub(crate) paste_key: String,
    #[serde(default = "default_copy_file_key")]
    pub(crate) copy_file_key: String,
    #[serde(default = "default_up_key")]
    pub(crate) up_key: String,
    #[serde(default = "default_down_key")]
    pub(crate) down_key: String,
    #[serde(default = "default_left_key")]
    pub(crate) left_key: String,
    #[serde(default = "default_right_key")]
    pub(crate) right_key: String,
}

impl Default for HostConfig {
    fn default() -> Self {
        Self {
            edge_zone_px: default_edge_zone_px(),
            edge_dwell_ms: default_edge_dwell_ms(),
            pointer_mode: default_remote_pointer_mode(),
            detach_key: default_detach_key(),
            paste_key: default_paste_key(),
            copy_file_key: default_copy_file_key(),
            up_key: default_up_key(),
            down_key: default_down_key(),
            left_key: default_left_key(),
            right_key: default_right_key(),
        }
    }
}

impl HostConfig {
    pub(crate) fn validate_edge_settings(&self) -> Result<()> {
        if !(1..=1000).contains(&self.edge_zone_px) {
            bail!(
                "invalid host.edge_zone_px {}: must be in 1..=1000",
                self.edge_zone_px
            );
        }
        if self.edge_dwell_ms > 10_000 {
            bail!(
                "invalid host.edge_dwell_ms {}: must be in 0..=10000",
                self.edge_dwell_ms
            );
        }
        Ok(())
    }

    pub(crate) fn parse_chords(&self) -> Result<ShortcutChords> {
        let detach = parse_detach_chord(&self.detach_key)
            .with_context(|| format!("invalid detach_key {:?}", self.detach_key))?;
        let paste = parse_paste_chord(&self.paste_key)
            .with_context(|| format!("invalid paste_key {:?}", self.paste_key))?;
        let copy_file = parse_copy_file_chord(&self.copy_file_key)
            .with_context(|| format!("invalid copy_file_key {:?}", self.copy_file_key))?;
        let up = parse_directional_chord(&self.up_key, "up_key", DEFAULT_UP_KEY)
            .with_context(|| format!("invalid up_key {:?}", self.up_key))?;
        let down = parse_directional_chord(&self.down_key, "down_key", DEFAULT_DOWN_KEY)
            .with_context(|| format!("invalid down_key {:?}", self.down_key))?;
        let left = parse_directional_chord(&self.left_key, "left_key", DEFAULT_LEFT_KEY)
            .with_context(|| format!("invalid left_key {:?}", self.left_key))?;
        let right = parse_directional_chord(&self.right_key, "right_key", DEFAULT_RIGHT_KEY)
            .with_context(|| format!("invalid right_key {:?}", self.right_key))?;

        let shortcuts = [
            ("detach_key", &detach),
            ("paste_key", &paste),
            ("copy_file_key", &copy_file),
            ("up_key", &up),
            ("down_key", &down),
            ("left_key", &left),
            ("right_key", &right),
        ];
        for (index, (name, chord)) in shortcuts.iter().enumerate() {
            for (other_name, other_chord) in shortcuts.iter().skip(index + 1) {
                if chord.key == other_chord.key
                    && (modifiers_are_subset(chord, other_chord)
                        || modifiers_are_subset(other_chord, chord))
                {
                    bail!("shortcut conflict: {name} and {other_name}");
                }
            }
        }

        Ok(ShortcutChords {
            detach,
            paste,
            copy_file,
            up,
            down,
            left,
            right,
        })
    }

    fn fill_empty_shortcuts(&mut self) -> bool {
        let mut changed = false;
        for (value, default) in [
            (&mut self.detach_key, DEFAULT_DETACH_KEY),
            (&mut self.paste_key, DEFAULT_PASTE_KEY),
            (&mut self.copy_file_key, DEFAULT_COPY_FILE_KEY),
            (&mut self.up_key, DEFAULT_UP_KEY),
            (&mut self.down_key, DEFAULT_DOWN_KEY),
            (&mut self.left_key, DEFAULT_LEFT_KEY),
            (&mut self.right_key, DEFAULT_RIGHT_KEY),
        ] {
            if value.trim().is_empty() {
                *value = default.to_string();
                changed = true;
            }
        }
        changed
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub(crate) struct AttachConfig {
    #[serde(default)]
    pub(crate) host_id: String,
    #[serde(default)]
    pub(crate) secret: String,
    #[serde(default = "default_attach_side")]
    pub(crate) side: Side,
    #[serde(default)]
    pub(crate) input_overlay: bool,
    #[serde(default = "default_overlay_position")]
    pub(crate) input_overlay_position: OverlayPosition,
    #[serde(default = "default_overlay_idle_ms")]
    pub(crate) input_overlay_idle_ms: u64,
}

impl Default for AttachConfig {
    fn default() -> Self {
        Self {
            host_id: String::new(),
            secret: String::new(),
            side: default_attach_side(),
            input_overlay: false,
            input_overlay_position: default_overlay_position(),
            input_overlay_idle_ms: default_overlay_idle_ms(),
        }
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub(crate) struct AppConfig {
    #[serde(default)]
    pub(crate) relay: RelayConfigFile,
    #[serde(default)]
    pub(crate) host: HostConfig,
    #[serde(default)]
    pub(crate) attach: AttachConfig,
}

#[derive(Debug, Serialize, Deserialize)]
pub(crate) struct PersistedHostState {
    pub(crate) schema_version: u8,
    pub(crate) endpoint_id: String,
    pub(crate) attach_secret: String,
}

pub(crate) fn app_data_dir() -> Result<PathBuf> {
    if let Some(path) = std::env::var_os("MEOW_STATE_DIR")
        && !path.is_empty()
    {
        return Ok(PathBuf::from(path));
    }
    let home = dirs::home_dir().ok_or_else(|| anyhow!("could not determine home directory"))?;
    Ok(home.join(".local").join("share").join("meow"))
}

pub(crate) fn socket_path() -> Result<PathBuf> {
    let dir = app_data_dir()?;
    std::fs::create_dir_all(&dir)?;
    Ok(dir.join("meow.sock"))
}

pub(crate) fn client_identity_path() -> Result<PathBuf> {
    Ok(app_data_dir()?.join("client.id"))
}

pub(crate) fn load_or_create_client_identity() -> Result<String> {
    let path = client_identity_path()?;
    let app_dir = app_data_dir()?;
    fs::create_dir_all(&app_dir)
        .with_context(|| format!("failed to create {}", app_dir.display()))?;
    load_or_create_client_identity_at(&path, &app_dir.join("client.id.lock"))
}

fn load_or_create_client_identity_at(path: &Path, lock_path: &Path) -> Result<String> {
    let _identity_lock = AdvisoryFileLock::acquire(lock_path)?;
    if path.exists() {
        let identity = fs::read_to_string(path)
            .with_context(|| format!("failed to read {}", path.display()))?;
        let identity = identity.trim();
        if !identity.is_empty() {
            return Ok(identity.to_string());
        }
    }

    let identity = uuid::Uuid::new_v4().simple().to_string();
    write_file_atomic(path, identity.as_bytes())?;
    Ok(identity)
}

struct AdvisoryFileLock {
    file: fs::File,
}

impl AdvisoryFileLock {
    fn acquire(path: &Path) -> Result<Self> {
        let file = fs::OpenOptions::new()
            .create(true)
            .truncate(false)
            .read(true)
            .write(true)
            .open(path)
            .with_context(|| format!("failed to open {}", path.display()))?;

        #[cfg(unix)]
        {
            use std::os::fd::AsRawFd;
            let result = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
            if result != 0 {
                let err = std::io::Error::last_os_error();
                if err.kind() == ErrorKind::WouldBlock {
                    bail!("advisory lock is already held: {}", path.display());
                }
                return Err(err).with_context(|| format!("failed to lock {}", path.display()));
            }
        }

        #[cfg(not(unix))]
        {
            let _ = path;
            bail!("client attach locking is unsupported on this platform");
        }

        Ok(Self { file })
    }
}

impl Drop for AdvisoryFileLock {
    fn drop(&mut self) {
        #[cfg(unix)]
        {
            use std::os::fd::AsRawFd;
            unsafe { libc::flock(self.file.as_raw_fd(), libc::LOCK_UN) };
        }
    }
}

pub(crate) struct ClientAttachLock {
    _lock: AdvisoryFileLock,
}

impl ClientAttachLock {
    pub(crate) fn acquire(host_id: &str, side: Side) -> Result<Self> {
        let app_dir = app_data_dir()?;
        fs::create_dir_all(&app_dir)
            .with_context(|| format!("failed to create {}", app_dir.display()))?;
        let path = app_dir.join(format!("attach-{}-{}.lock", host_id, side.as_str()));
        Ok(Self {
            _lock: AdvisoryFileLock::acquire(&path)
                .with_context(|| format!("already attached to this host as {side:?}"))?,
        })
    }
}

pub(crate) fn config_path() -> Result<PathBuf> {
    Ok(app_data_dir()?.join("config.json"))
}

pub(crate) fn load_config() -> Result<AppConfig> {
    load_config_at(&config_path()?)
}

pub(crate) fn load_config_at(path: &Path) -> Result<AppConfig> {
    if !path.exists() {
        return Ok(AppConfig::default());
    }
    let bytes = fs::read(path).with_context(|| format!("failed to read {}", path.display()))?;
    let mut config: AppConfig = serde_json::from_slice(&bytes)
        .with_context(|| format!("failed to parse {}", path.display()))?;
    config.host.fill_empty_shortcuts();
    config
        .host
        .validate_edge_settings()
        .with_context(|| format!("in {}", path.display()))?;
    Ok(config)
}

pub(crate) fn save_config(config: &AppConfig) -> Result<()> {
    write_config_file(&config_path()?, config)
}

pub(crate) fn write_config_file(path: &Path, config: &AppConfig) -> Result<()> {
    let bytes = serde_json::to_vec_pretty(config)?;
    write_file_atomic(path, &bytes)
}

pub(crate) fn host_key_path() -> Result<PathBuf> {
    Ok(app_data_dir()?.join("host.key"))
}

pub(crate) fn host_state_path() -> Result<PathBuf> {
    Ok(app_data_dir()?.join("host_state.json"))
}

pub(crate) async fn reset_identity() -> Result<()> {
    if crate::ipc::is_daemon_running().await {
        bail!("host daemon is running, stop it first with `meow stop`");
    }

    let key_path = host_key_path()?;
    let state_path = host_state_path()?;

    if key_path.exists() {
        fs::remove_file(&key_path)
            .with_context(|| format!("failed to remove {}", key_path.display()))?;
    }
    if state_path.exists() {
        fs::remove_file(&state_path)
            .with_context(|| format!("failed to remove {}", state_path.display()))?;
    }

    print_identity_reset_complete();
    Ok(())
}

pub(crate) async fn rotate_secret() -> Result<()> {
    if crate::ipc::is_daemon_running().await {
        bail!("host daemon is running, stop it first with `meow stop`");
    }

    let endpoint_id = EndpointId::from(load_or_create_host_secret_key()?.public());
    let state_path = host_state_path()?;
    let mut state = load_or_create_host_state(endpoint_id)?;

    state.endpoint_id = endpoint_id.to_string();
    state.attach_secret = random_secret();
    write_host_state_file(&state_path, &state)?;

    print_rotate_secret_complete(&state.endpoint_id, &state.attach_secret);
    Ok(())
}

pub(crate) fn load_or_create_host_secret_key() -> Result<SecretKey> {
    let key_path = host_key_path()?;
    let app_dir = app_data_dir()?;
    fs::create_dir_all(&app_dir)
        .with_context(|| format!("failed to create {}", app_dir.display()))?;

    if key_path.exists() {
        let bytes = fs::read(&key_path)
            .with_context(|| format!("failed to read {}", key_path.display()))?;
        if bytes.len() != 32 {
            bail!("invalid host key length in {}", key_path.display());
        }
        let mut key_bytes = [0u8; 32];
        key_bytes.copy_from_slice(&bytes);
        return Ok(SecretKey::from_bytes(&key_bytes));
    }

    let secret = SecretKey::generate();
    write_secret_key_file(&key_path, &secret.to_bytes())?;
    Ok(secret)
}

fn write_secret_key_file(path: &Path, key: &[u8; 32]) -> Result<()> {
    write_file_atomic(path, key)
}

pub(crate) fn load_or_create_host_state(endpoint_id: EndpointId) -> Result<PersistedHostState> {
    let state_path = host_state_path()?;
    if state_path.exists() {
        let bytes = fs::read(&state_path)
            .with_context(|| format!("failed to read {}", state_path.display()))?;
        let state: PersistedHostState = serde_json::from_slice(&bytes)
            .with_context(|| format!("failed to parse {}", state_path.display()))?;
        let (state, repaired) = repair_host_state_for_endpoint(state, endpoint_id);
        if repaired {
            write_host_state_file(&state_path, &state)?;
        }
        return Ok(state);
    }

    let state = PersistedHostState {
        schema_version: 2,
        endpoint_id: endpoint_id.to_string(),
        attach_secret: random_secret(),
    };
    write_host_state_file(&state_path, &state)?;
    Ok(state)
}

fn modifiers_are_subset(a: &DetachChord, b: &DetachChord) -> bool {
    (!a.ctrl || b.ctrl) && (!a.alt || b.alt) && (!a.meta || b.meta) && (!a.shift || b.shift)
}

pub(crate) fn write_host_state_file(path: &Path, state: &PersistedHostState) -> Result<()> {
    let bytes = serde_json::to_vec_pretty(state)?;
    write_file_atomic(path, &bytes)
}

fn write_file_atomic(path: &Path, bytes: &[u8]) -> Result<()> {
    let parent = path
        .parent()
        .ok_or_else(|| anyhow!("missing parent directory for {}", path.display()))?;
    fs::create_dir_all(parent).with_context(|| format!("failed to create {}", parent.display()))?;

    let temp_path = unique_temp_path(path);

    let write_result: Result<()> = (|| {
        #[cfg(unix)]
        use std::os::unix::fs::OpenOptionsExt;

        let mut options = fs::OpenOptions::new();
        options.create_new(true).write(true);
        #[cfg(unix)]
        options.mode(0o600);

        let mut file = options
            .open(&temp_path)
            .with_context(|| format!("failed to create {}", temp_path.display()))?;
        file.write_all(bytes)
            .with_context(|| format!("failed to write {}", temp_path.display()))?;
        file.sync_all()
            .with_context(|| format!("failed to sync {}", temp_path.display()))?;

        fs::rename(&temp_path, path)
            .with_context(|| format!("failed to replace {}", path.display()))?;

        #[cfg(unix)]
        {
            let dir = fs::File::open(parent)
                .with_context(|| format!("failed to open {}", parent.display()))?;
            dir.sync_all()
                .with_context(|| format!("failed to sync {}", parent.display()))?;
        }
        Ok(())
    })();

    if write_result.is_err() {
        let _ = fs::remove_file(&temp_path);
    }

    write_result
}

fn unique_temp_path(path: &Path) -> PathBuf {
    let file_name = path
        .file_name()
        .map(|name| name.to_string_lossy().into_owned())
        .unwrap_or_else(|| "meow-state".to_string());
    let random_id: u64 = thread_rng().r#gen();
    let temp_name = format!(".{file_name}.tmp-{}-{random_id}", std::process::id());
    path.with_file_name(temp_name)
}

pub(crate) fn random_secret() -> String {
    thread_rng()
        .sample_iter(&Alphanumeric)
        .take(32)
        .map(char::from)
        .collect()
}

fn repair_host_state_for_endpoint(
    mut state: PersistedHostState,
    endpoint_id: EndpointId,
) -> (PersistedHostState, bool) {
    let mut changed = false;

    if state.attach_secret.trim().is_empty() {
        state.attach_secret = random_secret();
        changed = true;
    }

    let endpoint_id_str = endpoint_id.to_string();
    if state.endpoint_id != endpoint_id_str {
        state.endpoint_id = endpoint_id_str;
        changed = true;
    }

    (state, changed)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_endpoint_id() -> EndpointId {
        EndpointId::from(SecretKey::generate().public())
    }

    #[test]
    fn repair_fills_missing_secret() {
        let endpoint_id = sample_endpoint_id();
        let state = PersistedHostState {
            schema_version: 2,
            endpoint_id: endpoint_id.to_string(),
            attach_secret: "   ".to_string(),
        };

        let (repaired, changed) = repair_host_state_for_endpoint(state, endpoint_id);

        assert!(changed);
        assert!(!repaired.attach_secret.trim().is_empty());
    }

    #[test]
    fn repair_updates_endpoint_id_when_mismatched() {
        let endpoint_id = sample_endpoint_id();
        let state = PersistedHostState {
            schema_version: 2,
            endpoint_id: "old-endpoint".to_string(),
            attach_secret: "secret".to_string(),
        };

        let (repaired, changed) = repair_host_state_for_endpoint(state, endpoint_id);

        assert!(changed);
        assert_eq!(repaired.endpoint_id, endpoint_id.to_string());
    }

    #[test]
    fn repair_keeps_valid_state_unchanged() {
        let endpoint_id = sample_endpoint_id();
        let state = PersistedHostState {
            schema_version: 2,
            endpoint_id: endpoint_id.to_string(),
            attach_secret: "already-good".to_string(),
        };

        let (repaired, changed) = repair_host_state_for_endpoint(state, endpoint_id);

        assert!(!changed);
        assert_eq!(repaired.endpoint_id, endpoint_id.to_string());
        assert_eq!(repaired.attach_secret, "already-good");
    }

    #[test]
    fn host_state_ignores_legacy_extra_fields() {
        let raw = serde_json::json!({
            "schema_version": 1,
            "endpoint_id": "endpoint",
            "attach_secret": "secret",
            "detach_key": "ctrl+alt+cmd+u",
            "remote_pointer_mode": "confine"
        });
        let decoded: PersistedHostState =
            serde_json::from_value(raw).expect("decode state ignoring legacy fields");
        assert_eq!(decoded.endpoint_id, "endpoint");
        assert_eq!(decoded.attach_secret, "secret");
    }

    #[test]
    fn shortcut_conflicts_are_rejected_when_matching_can_overlap() {
        let host = HostConfig {
            detach_key: "ctrl+alt+cmd+l".to_string(),
            left_key: "ctrl+alt+cmd+right".to_string(),
            right_key: "ctrl+alt+cmd+right".to_string(),
            ..HostConfig::default()
        };

        let err = host.parse_chords().expect_err("conflict should fail");
        assert!(err.to_string().contains("left_key and right_key"));
    }

    #[test]
    fn config_json_defaults_and_round_trips_minimal_file() {
        let base = std::env::temp_dir().join(format!(
            "meow-test-config-{}",
            uuid::Uuid::new_v4().simple()
        ));
        fs::create_dir_all(&base).expect("create config test dir");
        let path = base.join("config.json");

        assert_eq!(
            load_config_at(&path).expect("missing config uses defaults"),
            AppConfig::default()
        );

        fs::write(
            &path,
            serde_json::json!({
                "relay": {
                    "url": "https://relay.example.com",
                    "token": "secret-tok"
                },
                "host": {
                    "pointer_mode": "confine"
                }
            })
            .to_string(),
        )
        .expect("write minimal config");

        let loaded = load_config_at(&path).expect("load minimal config");
        assert_eq!(
            loaded.relay.url.as_deref(),
            Some("https://relay.example.com")
        );
        assert_eq!(loaded.relay.token.as_deref(), Some("secret-tok"));
        assert_eq!(loaded.host.pointer_mode, RemotePointerMode::Confine);
        assert_eq!(loaded.host.edge_zone_px, DEFAULT_EDGE_ZONE_PX);
        assert_eq!(loaded.host.detach_key, default_detach_key());
        assert_eq!(loaded.attach.side, Side::Right);
        assert_eq!(
            loaded.attach.input_overlay_position,
            OverlayPosition::TopRight
        );

        write_config_file(&path, &loaded).expect("write config atomically");
        let reloaded = load_config_at(&path).expect("reload config");
        assert_eq!(reloaded, loaded);

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = fs::metadata(&path)
                .expect("stat config")
                .permissions()
                .mode()
                & 0o777;
            assert_eq!(mode, 0o600);
        }

        fs::remove_dir_all(base).expect("remove config test dir");
    }

    #[test]
    fn config_rejects_out_of_range_edge_settings() {
        let base = std::env::temp_dir().join(format!(
            "meow-test-config-bad-{}",
            uuid::Uuid::new_v4().simple()
        ));
        fs::create_dir_all(&base).expect("create config test dir");
        let path = base.join("config.json");

        fs::write(&path, r#"{"host":{"edge_zone_px":0}}"#).expect("write invalid edge zone");
        assert!(load_config_at(&path).is_err());

        fs::write(&path, r#"{"host":{"edge_dwell_ms":10001}}"#).expect("write invalid dwell");
        assert!(load_config_at(&path).is_err());

        fs::remove_dir_all(base).expect("remove config test dir");
    }

    #[cfg(unix)]
    #[test]
    fn advisory_lock_allows_only_one_owner() {
        let path = std::env::temp_dir().join(format!(
            "meow-test-client-lock-{}.lock",
            uuid::Uuid::new_v4().simple()
        ));
        let first = AdvisoryFileLock::acquire(&path).expect("first lock should succeed");
        assert!(AdvisoryFileLock::acquire(&path).is_err());
        drop(first);
        let second = AdvisoryFileLock::acquire(&path).expect("lock should be released");
        drop(second);
        fs::remove_file(path).expect("remove test lock");
    }

    #[test]
    fn client_identity_is_stable_across_loads() {
        let base = std::env::temp_dir().join(format!(
            "meow-test-client-identity-{}",
            uuid::Uuid::new_v4().simple()
        ));
        fs::create_dir_all(&base).expect("create identity test directory");
        let identity_path = base.join("client.id");
        let lock_path = base.join("client.id.lock");

        let first = load_or_create_client_identity_at(&identity_path, &lock_path)
            .expect("create client identity");
        let second = load_or_create_client_identity_at(&identity_path, &lock_path)
            .expect("load client identity");
        assert_eq!(first, second);

        fs::remove_dir_all(base).expect("remove identity test directory");
    }
}
