//! Tunnels : local (-L), distant (-R) et SOCKS5 (-D).

use crate::conn::{Client, Connection};
use crate::{SshError, on_rt, runtime};
use russh::Channel;
use russh::client::{Handle, Msg};
use std::sync::atomic::{AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, Weak};
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::task::{AbortHandle, JoinSet};

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ForwardKind {
    Local,
    Remote,
    Socks,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct ForwardSpec {
    pub kind: ForwardKind,
    pub bind_host: String,
    /// 0 = port libre choisi par le système.
    pub bind_port: u16,
    /// Ignoré pour SOCKS.
    pub target_host: String,
    pub target_port: u16,
}

#[derive(Default)]
struct Stats {
    active: AtomicU32,
    up: AtomicU64,
    down: AtomicU64,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct ForwardStats {
    pub active: u32,
    pub bytes_up: u64,
    pub bytes_down: u64,
}

#[derive(uniffi::Object)]
pub struct Forward {
    port: u16,
    stats: Arc<Stats>,
    task: Mutex<Option<AbortHandle>>,
    remote: Option<(Weak<Handle<Client>>, String, crate::conn::RemoteTargets)>,
}

#[uniffi::export]
impl Forward {
    /// Port réellement écouté.
    pub fn port(&self) -> u16 {
        self.port
    }

    pub fn stats(&self) -> ForwardStats {
        ForwardStats {
            active: self.stats.active.load(Ordering::Relaxed),
            bytes_up: self.stats.up.load(Ordering::Relaxed),
            bytes_down: self.stats.down.load(Ordering::Relaxed),
        }
    }

    pub fn stop(&self) {
        if let Some(task) = self.task.lock().unwrap().take() {
            task.abort();
            if let Some((handle, address, targets)) = &self.remote {
                targets.lock().unwrap().remove(&(self.port as u32));
                if let Some(handle) = handle.upgrade() {
                    let (address, port) = (address.clone(), self.port as u32);
                    runtime().spawn(async move { handle.cancel_tcpip_forward(address, port).await });
                }
            }
        }
    }
}

impl Drop for Forward {
    fn drop(&mut self) {
        self.stop();
    }
}

#[derive(Clone)]
pub(crate) struct RemoteTarget {
    host: String,
    port: u16,
    stats: Arc<Stats>,
}

impl RemoteTarget {
    pub(crate) async fn serve(self, channel: Channel<Msg>) {
        if let Ok(tcp) = TcpStream::connect((self.host.as_str(), self.port)).await {
            let _ = tcp.set_nodelay(true);
            pipe(channel.into_stream(), tcp, self.stats).await;
        }
    }
}

/// Relie `a` et `b`, et compte les octets : `up` va de `a` vers `b`.
async fn pipe<A, B>(a: A, b: B, stats: Arc<Stats>)
where
    A: AsyncRead + AsyncWrite + Unpin,
    B: AsyncRead + AsyncWrite + Unpin,
{
    struct Active(Arc<Stats>);
    impl Drop for Active {
        fn drop(&mut self) {
            self.0.active.fetch_sub(1, Ordering::Relaxed);
        }
    }
    stats.active.fetch_add(1, Ordering::Relaxed);
    let _active = Active(stats.clone());

    async fn copy(mut r: impl AsyncRead + Unpin, mut w: impl AsyncWrite + Unpin, n: &AtomicU64) {
        let mut buf = vec![0u8; 64 * 1024];
        while let Ok(len) = r.read(&mut buf).await {
            if len == 0 || w.write_all(&buf[..len]).await.is_err() || w.flush().await.is_err() {
                break;
            }
            n.fetch_add(len as u64, Ordering::Relaxed);
        }
        let _ = w.shutdown().await;
    }
    let (ar, aw) = tokio::io::split(a);
    let (br, bw) = tokio::io::split(b);
    tokio::join!(copy(ar, bw, &stats.up), copy(br, aw, &stats.down));
}

#[uniffi::export]
impl Connection {
    pub async fn start_forward(self: Arc<Self>, spec: ForwardSpec) -> Result<Arc<Forward>, SshError> {
        on_rt(async move {
            match spec.kind {
                ForwardKind::Remote => self.start_remote(spec).await,
                _ => self.start_listener(spec).await,
            }
        })
        .await
    }
}

impl Connection {
    async fn start_remote(&self, spec: ForwardSpec) -> Result<Arc<Forward>, SshError> {
        let assigned = self
            .handle
            .tcpip_forward(spec.bind_host.clone(), spec.bind_port as u32)
            .await
            .map_err(|_| {
                SshError::other(format!(
                    "Le serveur refuse d'écouter sur {}:{}",
                    spec.bind_host, spec.bind_port
                ))
            })?;
        // Le serveur ne renvoie un port que si on a demandé 0.
        let port = if spec.bind_port != 0 { spec.bind_port } else { assigned as u16 };
        let stats = Arc::new(Stats::default());
        self.remote_targets.lock().unwrap().insert(
            port as u32,
            RemoteTarget {
                host: spec.target_host,
                port: spec.target_port,
                stats: stats.clone(),
            },
        );
        // Tâche vide : elle marque seulement le tunnel comme actif pour `stop`.
        let marker = runtime().spawn(std::future::pending::<()>());
        Ok(Arc::new(Forward {
            port,
            stats,
            task: Mutex::new(Some(marker.abort_handle())),
            remote: Some((
                Arc::downgrade(&self.handle),
                spec.bind_host,
                self.remote_targets.clone(),
            )),
        }))
    }

    async fn start_listener(&self, spec: ForwardSpec) -> Result<Arc<Forward>, SshError> {
        let listener = TcpListener::bind((spec.bind_host.as_str(), spec.bind_port))
            .await
            .map_err(|e| {
                SshError::other(match e.kind() {
                    std::io::ErrorKind::AddrInUse => {
                        format!("Le port {} est déjà utilisé sur ce Mac", spec.bind_port)
                    }
                    _ => format!("Écoute impossible sur le port {} : {e}", spec.bind_port),
                })
            })?;
        let port = listener.local_addr()?.port();
        let stats = Arc::new(Stats::default());
        let handle = Arc::downgrade(&self.handle);
        let counters = stats.clone();
        let task = runtime().spawn(async move {
            // Le JoinSet coupe les connexions en cours quand le tunnel s'arrête.
            let mut clients = JoinSet::new();
            loop {
                tokio::select! {
                    accepted = listener.accept() => match accepted {
                        Ok((tcp, _)) => {
                            let Some(handle) = handle.upgrade() else { return };
                            clients.spawn(serve_local(tcp, handle, spec.clone(), counters.clone()));
                        }
                        // Plus de descripteurs, par exemple : on attend au lieu de boucler.
                        Err(_) => tokio::time::sleep(Duration::from_millis(100)).await,
                    },
                    Some(_) = clients.join_next() => {}
                }
            }
        });
        Ok(Arc::new(Forward {
            port,
            stats,
            task: Mutex::new(Some(task.abort_handle())),
            remote: None,
        }))
    }
}

async fn serve_local(mut tcp: TcpStream, handle: Arc<Handle<Client>>, spec: ForwardSpec, stats: Arc<Stats>) {
    let _ = tcp.set_nodelay(true);
    let socks = spec.kind == ForwardKind::Socks;
    let (host, port) = if socks {
        let negotiation = tokio::time::timeout(Duration::from_secs(10), socks_request(&mut tcp));
        match negotiation.await {
            Ok(Ok(target)) => target,
            _ => return,
        }
    } else {
        (spec.target_host, spec.target_port)
    };
    let opened = handle
        .channel_open_direct_tcpip(host, port as u32, "127.0.0.1", 0)
        .await;
    drop(handle);
    if socks {
        let status = if opened.is_ok() { 0 } else { 5 };
        if tcp
            .write_all(&[5, status, 0, 1, 0, 0, 0, 0, 0, 0])
            .await
            .is_err()
        {
            return;
        }
    }
    if let Ok(channel) = opened {
        pipe(tcp, channel.into_stream(), stats).await;
    }
}

/// Lit une demande SOCKS5 CONNECT sans authentification (RFC 1928).
async fn socks_request(tcp: &mut TcpStream) -> std::io::Result<(String, u16)> {
    let bad = |m: &str| std::io::Error::other(m.to_string());
    let mut head = [0u8; 2];
    tcp.read_exact(&mut head).await?;
    if head[0] != 5 {
        return Err(bad("version SOCKS inconnue"));
    }
    let mut methods = vec![0u8; head[1] as usize];
    tcp.read_exact(&mut methods).await?;
    if !methods.contains(&0) {
        tcp.write_all(&[5, 0xff]).await?;
        return Err(bad("authentification SOCKS non gérée"));
    }
    tcp.write_all(&[5, 0]).await?;
    let mut req = [0u8; 4];
    tcp.read_exact(&mut req).await?;
    if req[1] != 1 {
        tcp.write_all(&[5, 7, 0, 1, 0, 0, 0, 0, 0, 0]).await?;
        return Err(bad("seul CONNECT est géré"));
    }
    let host = match req[3] {
        1 => {
            let mut ip = [0u8; 4];
            tcp.read_exact(&mut ip).await?;
            std::net::Ipv4Addr::from(ip).to_string()
        }
        3 => {
            let len = tcp.read_u8().await? as usize;
            let mut name = vec![0u8; len];
            tcp.read_exact(&mut name).await?;
            String::from_utf8(name).map_err(|_| bad("nom invalide"))?
        }
        4 => {
            let mut ip = [0u8; 16];
            tcp.read_exact(&mut ip).await?;
            std::net::Ipv6Addr::from(ip).to_string()
        }
        _ => return Err(bad("type d'adresse inconnu")),
    };
    Ok((host, tcp.read_u16().await?))
}
