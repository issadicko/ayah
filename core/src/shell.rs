//! Terminal distant.
//!
//! Chemin rapide : les octets passent par des fonctions C, sans la
//! sérialisation d'UniFFI. L'app écrit depuis le thread principal ; le moteur
//! rappelle l'app depuis un thread réseau.

use crate::conn::Connection;
use crate::tmux::{self, Control, PersistentShell};
use crate::{SshError, on_rt};
use russh::client::Msg;
use russh::{Channel, ChannelMsg, Pty};
use std::collections::HashMap;
use std::ffi::c_void;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, LazyLock, RwLock};
use std::time::Duration;
use tokio::sync::{mpsc, oneshot, watch};

pub type DataCallback = extern "C" fn(ctx: *mut c_void, data: *const u8, len: usize);
/// `code` vaut -1 si le shell n'a pas donné de code : coupure ou signal.
pub type ExitCallback = extern "C" fn(ctx: *mut c_void, code: i32);

enum Command {
    Input(Vec<u8>),
    Resize(TermSize),
    Close,
}

#[derive(Debug, Clone, Copy, uniffi::Record)]
pub struct TermSize {
    pub cols: u32,
    pub rows: u32,
    pub width_px: u32,
    pub height_px: u32,
}

#[derive(Clone)]
struct Sink {
    ctx: usize,
    on_data: DataCallback,
    on_exit: ExitCallback,
}

struct Entry {
    commands: mpsc::UnboundedSender<Command>,
    attach: Option<oneshot::Sender<Sink>>,
    paused: watch::Sender<bool>,
}

static SHELLS: LazyLock<RwLock<HashMap<u64, Entry>>> = LazyLock::new(Default::default);
static NEXT_ID: AtomicU64 = AtomicU64::new(1);

#[uniffi::export]
impl Connection {
    /// Ouvre un shell et renvoie son identifiant pour les fonctions `ayah_shell_*`.
    /// `startup_command` remplace le shell de connexion s'il est présent.
    pub async fn open_shell(
        self: Arc<Self>,
        size: TermSize,
        startup_command: Option<String>,
    ) -> Result<u64, SshError> {
        on_rt(async move {
            let channel = self.prepared_channel().await?;
            channel
                .request_pty(
                    false,
                    "xterm-256color",
                    size.cols,
                    size.rows,
                    size.width_px,
                    size.height_px,
                    &[(Pty::IUTF8, 1)],
                )
                .await?;
            match startup_command.filter(|c| !c.trim().is_empty()) {
                Some(command) => channel.exec(false, command).await?,
                None => channel.request_shell(false).await?,
            }
            Ok(register(channel, None))
        })
        .await
    }

    /// Rejoint la session tmux `name` ou la crée. Les programmes y survivent aux coupures.
    pub async fn open_persistent_shell(
        self: Arc<Self>,
        size: TermSize,
        name: String,
        startup_command: Option<String>,
    ) -> Result<PersistentShell, SshError> {
        tmux::check_name(&name)?;
        on_rt(async move {
            let mut channel = self.prepared_channel().await?;
            channel.exec(false, tmux::attach_command(&name, startup_command.as_deref())).await?;
            let mut first = Vec::new();
            let answered = tokio::time::timeout(Duration::from_secs(10), async {
                while let Some(message) = channel.wait().await {
                    match message {
                        ChannelMsg::Data { data } => first.extend_from_slice(&data),
                        ChannelMsg::Failure | ChannelMsg::Close => break,
                        _ => {}
                    }
                    // tmux 3.5a plante si une commande arrive avant la fin de l'attachement.
                    let text = String::from_utf8_lossy(&first);
                    if text.contains("\nayah none ") || text.starts_with("ayah none ") || text.contains("%session-changed ") {
                        break;
                    }
                }
            });
            let _ = answered.await;
            if self.is_closed() {
                return Err(SshError::Closed);
            }
            // Un `.bashrc` bavard peut écrire avant le script : on cherche notre ligne.
            let text = String::from_utf8_lossy(&first).into_owned();
            let line = text.lines().find_map(|l| l.strip_prefix("ayah "));
            let resumed = match line {
                Some("new") => false,
                Some("old") => true,
                other => {
                    let _ = channel.close().await;
                    let reason = match other.and_then(|l| l.strip_prefix("none ")) {
                        Some("absent") => "tmux n'est pas installé sur ce serveur".to_string(),
                        Some(version) => format!("{version} est trop ancien : il faut tmux 3.0 ou plus"),
                        None => "ce serveur ne sait pas garder une session".into(),
                    };
                    return Ok(PersistentShell::Unavailable { reason });
                }
            };
            channel.data_bytes(tmux::opening(&name, size).into_bytes()).await?;
            let id = register(channel, Some(Session { name, control: Control::new(resumed), first }));
            Ok(PersistentShell::Open { id, resumed })
        })
        .await
    }
}

impl Connection {
    async fn prepared_channel(&self) -> Result<Channel<Msg>, SshError> {
        let channel = self.session_channel().await?;
        if self.forward_agent {
            // Le serveur peut refuser (AllowAgentForwarding no) : le shell reste utile.
            let _ = channel.agent_forward(false).await;
        }
        let _ = channel.set_env(false, "LANG", "fr_FR.UTF-8").await;
        let _ = channel.set_env(false, "COLORTERM", "truecolor").await;
        Ok(channel)
    }
}

/// Session tmux : ses octets passent par le mode contrôle.
struct Session {
    name: String,
    control: Control,
    /// Octets reçus avec la première ligne du script.
    first: Vec<u8>,
}

fn register(channel: Channel<Msg>, session: Option<Session>) -> u64 {
    let id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
    let (commands, rx) = mpsc::unbounded_channel();
    let (attach, attached) = oneshot::channel();
    let (paused, pause) = watch::channel(false);
    SHELLS.write().unwrap().insert(
        id,
        Entry {
            commands,
            attach: Some(attach),
            paused,
        },
    );
    tokio::spawn(pump(id, channel, session, rx, attached, pause));
    id
}

async fn pump(
    id: u64,
    channel: Channel<Msg>,
    session: Option<Session>,
    mut commands: mpsc::UnboundedReceiver<Command>,
    attached: oneshot::Receiver<Sink>,
    mut pause: watch::Receiver<bool>,
) {
    let (mut reader, writer) = channel.split();
    let name = session.as_ref().map(|s| s.name.clone());
    let is_session = name.is_some();
    let mut session = session;
    let first = session.as_mut().map(|s| std::mem::take(&mut s.first)).unwrap_or_default();
    // L'écriture a sa propre tâche : un gros affichage ne retarde pas les frappes.
    let input = tokio::spawn(async move {
        while let Some(command) = commands.recv().await {
            let result = match command {
                Command::Input(data) => match &name {
                    Some(name) => writer.data_bytes(tmux::input(name, &data)).await,
                    None => writer.data_bytes(data).await,
                },
                Command::Resize(s) if name.is_some() => writer.data_bytes(tmux::resize(s).into_bytes()).await,
                Command::Resize(s) => {
                    writer
                        .window_change(s.cols, s.rows, s.width_px, s.height_px)
                        .await
                }
                Command::Close => {
                    let _ = writer.close().await;
                    break;
                }
            };
            if result.is_err() {
                break;
            }
        }
    });
    let mut code = -1;
    if let Ok(sink) = attached.await {
        let mut screen = Vec::new();
        let mut show = |data: &[u8]| {
            let bytes = match &mut session {
                None => data,
                Some(session) => {
                    screen.clear();
                    session.control.feed(data, &mut screen);
                    &screen
                }
            };
            if !bytes.is_empty() {
                (sink.on_data)(sink.ctx as *mut c_void, bytes.as_ptr(), bytes.len())
            }
        };
        if !first.is_empty() {
            show(&first);
        }
        loop {
            // L'affichage a du retard : on cesse de lire, et SSH freine le serveur.
            let _ = pause.wait_for(|paused| !paused).await;
            let Some(msg) = reader.wait().await else { break };
            match msg {
                // Les erreurs de tmux ne suivent pas le protocole : on ne les affiche pas.
                ChannelMsg::ExtendedData { .. } if is_session => {}
                ChannelMsg::Data { data } | ChannelMsg::ExtendedData { data, .. } => show(&data),
                ChannelMsg::ExitStatus { exit_status } => code = exit_status as i32,
                // Un shell tué par un signal n'est pas une fin voulue : un serveur qui
                // redémarre tue les shells juste avant de couper. `code` reste à -1.
                ChannelMsg::Close => break,
                _ => {}
            }
        }
        SHELLS.write().unwrap().remove(&id);
        (sink.on_exit)(sink.ctx as *mut c_void, code);
    } else {
        SHELLS.write().unwrap().remove(&id);
    }
    input.abort();
}

fn send(id: u64, command: Command) -> bool {
    match SHELLS.read().unwrap().get(&id) {
        Some(entry) => entry.commands.send(command).is_ok(),
        None => false,
    }
}

/// Branche l'affichage. À appeler une fois par shell.
/// Après `on_exit`, le moteur n'utilise plus `ctx`.
///
/// Renvoie faux si le shell est inconnu ou déjà branché : `on_exit` ne sera
/// alors jamais appelé et l'appelant garde la charge de libérer `ctx`.
#[unsafe(no_mangle)]
pub extern "C" fn ayah_shell_attach(
    id: u64,
    ctx: *mut c_void,
    on_data: DataCallback,
    on_exit: ExitCallback,
) -> bool {
    let attach = SHELLS
        .write()
        .unwrap()
        .get_mut(&id)
        .and_then(|e| e.attach.take());
    match attach {
        Some(attach) => attach
            .send(Sink {
                ctx: ctx as usize,
                on_data,
                on_exit,
            })
            .is_ok(),
        None => false,
    }
}

/// # Safety
/// `data` pointe sur `len` octets lisibles pendant l'appel.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ayah_shell_write(id: u64, data: *const u8, len: usize) -> bool {
    if data.is_null() || len == 0 {
        return true;
    }
    let bytes = unsafe { std::slice::from_raw_parts(data, len) }.to_vec();
    send(id, Command::Input(bytes))
}

#[unsafe(no_mangle)]
pub extern "C" fn ayah_shell_resize(id: u64, cols: u32, rows: u32, width_px: u32, height_px: u32) {
    send(
        id,
        Command::Resize(TermSize {
            cols,
            rows,
            width_px,
            height_px,
        }),
    );
}

#[unsafe(no_mangle)]
pub extern "C" fn ayah_shell_close(id: u64) {
    send(id, Command::Close);
}

/// Suspend ou reprend la lecture quand l'affichage ne suit plus.
#[unsafe(no_mangle)]
pub extern "C" fn ayah_shell_pause(id: u64, paused: bool) {
    if let Some(entry) = SHELLS.read().unwrap().get(&id) {
        entry.paused.send_replace(paused);
    }
}
