//! Connexion SSH : transport, rebonds, clé du serveur et authentification.

use crate::hostkeys::{self, Verdict};
use crate::{SshError, on_rt, runtime};
use russh::client::{self, AuthResult, ChannelOpenHandle, Handle, KeyboardInteractiveAuthResponse, Msg};
use russh::keys::agent::AgentIdentity;
use russh::keys::agent::client::AgentClient;
use russh::keys::{Algorithm, HashAlg, PrivateKey, PrivateKeyWithHashAlg, PublicKey, PublicKeyOrCertificate, load_secret_key};
use russh::{Channel, ChannelMsg, ChannelOpenFailure, Disconnect, MethodKind, MethodSet};
use std::borrow::Cow;
use std::collections::HashMap;
use std::path::PathBuf;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::task::{Context, Poll};
use std::time::{Duration, Instant};
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
use tokio::net::{TcpStream, UnixStream};
use tokio::sync::oneshot;

const TCP_TIMEOUT: Duration = Duration::from_secs(15);
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(20);
/// `MaxAuthTries` vaut 6 par défaut dans sshd : on garde des essais pour le mot de passe.
const MAX_AGENT_KEYS: usize = 4;

/// Un saut de la connexion. Le dernier de la liste est le serveur visé.
#[derive(Debug, Clone, uniffi::Record)]
pub struct HostSpec {
    pub host: String,
    pub port: u16,
    pub user: String,
    /// Clés gardées par l'app (Secure Enclave), essayées en premier.
    pub app_keys: Vec<AppKey>,
    /// Fichiers de clé privée, essayés dans l'ordre.
    pub key_paths: Vec<String>,
    /// Mot de passe enregistré, s'il existe.
    pub password: Option<String>,
    pub use_agent: bool,
    /// Socket d'un agent particulier (1Password, Secretive). `None` = `SSH_AUTH_SOCK`.
    pub agent_socket: Option<String>,
    pub forward_agent: bool,
    /// Commande qui sert de transport. Elle ne compte que pour le premier saut.
    pub proxy_command: Option<String>,
}

/// Clé ECDSA P-256 dont l'app garde la partie privée.
#[derive(Debug, Clone, uniffi::Record)]
pub struct AppKey {
    pub id: String,
    /// Ligne `ecdsa-sha2-nistp256 AAAA…`.
    pub public_key: String,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct ConnectOptions {
    pub keepalive_secs: u32,
    /// `None` = `~/.ssh/known_hosts`.
    pub known_hosts_path: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct HostKeyInfo {
    pub host: String,
    pub port: u16,
    pub algorithm: String,
    pub fingerprint: String,
    pub known_with_other_type: bool,
    /// Raison du refus d'un certificat, quand le serveur en présente un.
    pub certificate_problem: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum PromptKind {
    Password,
    Passphrase,
    /// Question posée par le serveur (code 2FA, par exemple).
    Challenge,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct PromptField {
    pub label: String,
    pub echo: bool,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct AuthPrompt {
    pub kind: PromptKind,
    pub host: String,
    pub user: String,
    /// Chemin de la clé quand `kind` vaut `Passphrase`.
    pub key_path: Option<String>,
    pub title: String,
    pub instructions: String,
    pub fields: Vec<PromptField>,
    /// Vrai si la réponse précédente a été refusée.
    pub retry: bool,
}

/// Implémenté par l'app. Le moteur pose ses questions ici.
#[uniffi::export(with_foreign)]
#[async_trait::async_trait]
pub trait ConnectionDelegate: Send + Sync {
    async fn confirm_host_key(&self, info: HostKeyInfo) -> bool;
    /// `None` = l'utilisateur annule.
    async fn prompt(&self, prompt: AuthPrompt) -> Option<Vec<String>>;
    /// Signe `data` avec une clé de l'app. Renvoie r puis s, sur 32 octets chacun.
    /// `None` = refus de l'utilisateur ou clé absente.
    async fn sign(&self, key_id: String, data: Vec<u8>) -> Option<Vec<u8>>;
    fn progress(&self, message: String);
    /// Appelé une seule fois, quand la connexion établie tombe ou se ferme.
    fn disconnected(&self, reason: String);
}

/// Cible locale d'un tunnel distant, indexée par port d'écoute sur le serveur.
pub(crate) type RemoteTargets = Arc<Mutex<HashMap<u32, crate::forward::RemoteTarget>>>;

pub(crate) struct Client {
    delegate: Arc<dyn ConnectionDelegate>,
    host: String,
    port: u16,
    known_hosts: PathBuf,
    /// Raison précise d'un refus : russh ne renvoie que `UnknownKey`.
    rejection: Arc<Mutex<Option<SshError>>>,
    /// Vrai pendant une question à l'utilisateur : le délai est suspendu.
    asking: Arc<AtomicBool>,
    remote_targets: RemoteTargets,
    agent_socket: Option<PathBuf>,
    /// russh détruit le handler quand la session finit : l'autre bout le remarque.
    _alive: oneshot::Sender<()>,
}

impl client::Handler for Client {
    type Error = russh::Error;

    async fn check_server_key(&mut self, presented: &PublicKeyOrCertificate) -> Result<bool, russh::Error> {
        let key = presented.public_key();
        let mut certificate_problem = None;
        let fingerprint = hostkeys::fingerprint(&key);
        let reject = |e: SshError| {
            *self.rejection.lock().unwrap() = Some(e);
            Ok(false)
        };
        if let PublicKeyOrCertificate::Certificate(cert) = presented {
            let authority = PublicKey::new(cert.signature_key().clone(), "");
            if hostkeys::is_revoked(&self.known_hosts, &authority) {
                return reject(SshError::other(format!(
                    "L'autorité qui a signé la clé de {} est révoquée dans known_hosts",
                    self.host
                )));
            }
            if !hostkeys::is_revoked(&self.known_hosts, &key) {
                match hostkeys::check_certificate(&self.known_hosts, &self.host, self.port, cert) {
                    Ok(()) => return Ok(true),
                    // Comme OpenSSH : sans certificat valable, la clé seule doit être connue.
                    Err(reason) => certificate_problem = Some(reason),
                }
            }
        }
        match hostkeys::check(&self.known_hosts, &self.host, self.port, &key) {
            Ok(Verdict::Known) => Ok(true),
            Ok(Verdict::Changed { line }) => reject(SshError::HostKeyChanged {
                host: self.host.clone(),
                port: self.port,
                line,
                fingerprint,
            }),
            Ok(Verdict::Revoked) => reject(SshError::other(format!(
                "La clé de {} est révoquée dans known_hosts",
                self.host
            ))),
            Ok(Verdict::Unknown { other_types }) => {
                self.asking.store(true, Ordering::SeqCst);
                let accepted = self
                    .delegate
                    .confirm_host_key(HostKeyInfo {
                        host: self.host.clone(),
                        port: self.port,
                        algorithm: key.algorithm().to_string(),
                        fingerprint,
                        known_with_other_type: other_types,
                        certificate_problem,
                    })
                    .await;
                self.asking.store(false, Ordering::SeqCst);
                if !accepted {
                    return reject(SshError::HostKeyRejected {
                        host: self.host.clone(),
                    });
                }
                match hostkeys::learn(&self.known_hosts, &self.host, self.port, &key) {
                    Ok(()) => Ok(true),
                    Err(e) => reject(e),
                }
            }
            Err(e) => reject(e),
        }
    }

    async fn server_channel_open_forwarded_tcpip(
        &mut self,
        channel: Channel<Msg>,
        _connected_address: &str,
        connected_port: u32,
        _originator_address: &str,
        _originator_port: u32,
        reply: ChannelOpenHandle,
        _session: &mut client::Session,
    ) -> Result<(), russh::Error> {
        let target = self
            .remote_targets
            .lock()
            .unwrap()
            .get(&connected_port)
            .cloned();
        match target {
            // Un serveur ne peut ouvrir que les ports que l'utilisateur a demandés.
            None => reply.reject(ChannelOpenFailure::AdministrativelyProhibited).await,
            Some(target) => {
                reply.accept().await;
                tokio::spawn(target.serve(channel));
            }
        }
        Ok(())
    }

    async fn server_channel_open_agent_forward(
        &mut self,
        channel: Channel<Msg>,
        reply: ChannelOpenHandle,
        _session: &mut client::Session,
    ) -> Result<(), russh::Error> {
        let Some(path) = self.agent_socket.clone() else {
            reply.reject(ChannelOpenFailure::AdministrativelyProhibited).await;
            return Ok(());
        };
        reply.accept().await;
        tokio::spawn(async move {
            if let Ok(mut agent) = UnixStream::connect(path).await {
                let mut stream = channel.into_stream();
                let _ = tokio::io::copy_bidirectional(&mut stream, &mut agent).await;
            }
        });
        Ok(())
    }

    async fn disconnected(
        &mut self,
        reason: client::DisconnectReason<russh::Error>,
    ) -> Result<(), russh::Error> {
        match reason {
            client::DisconnectReason::ReceivedDisconnect(_) => Ok(()),
            client::DisconnectReason::Error(e) => Err(e),
        }
    }
}

trait Stream: AsyncRead + AsyncWrite + Unpin + Send {}
impl<T: AsyncRead + AsyncWrite + Unpin + Send> Stream for T {}

/// Transport fourni par `ProxyCommand`. Le processus meurt avec la connexion.
struct ProxyStream {
    io: tokio::io::Join<tokio::process::ChildStdout, tokio::process::ChildStdin>,
    _child: tokio::process::Child,
}

impl AsyncRead for ProxyStream {
    fn poll_read(mut self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &mut ReadBuf<'_>) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.io).poll_read(cx, buf)
    }
}

impl AsyncWrite for ProxyStream {
    fn poll_write(mut self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &[u8]) -> Poll<std::io::Result<usize>> {
        Pin::new(&mut self.io).poll_write(cx, buf)
    }
    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.io).poll_flush(cx)
    }
    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<std::io::Result<()>> {
        Pin::new(&mut self.io).poll_shutdown(cx)
    }
}

fn spawn_proxy(command: &str, spec: &HostSpec) -> Result<ProxyStream, SshError> {
    let mut expanded = String::new();
    let mut chars = command.chars();
    while let Some(c) = chars.next() {
        match (c, if c == '%' { chars.next() } else { None }) {
            ('%', Some('h')) => expanded.push_str(&spec.host),
            ('%', Some('p')) => expanded.push_str(&spec.port.to_string()),
            ('%', Some('r')) => expanded.push_str(&spec.user),
            ('%', Some('%')) => expanded.push('%'),
            ('%', Some(other)) => {
                expanded.push('%');
                expanded.push(other);
            }
            (c, _) => expanded.push(c),
        }
    }
    // Une app lancée depuis le Finder n'a pas Homebrew dans son PATH.
    let path = std::env::var("PATH").unwrap_or_default();
    let mut child = tokio::process::Command::new("/bin/sh")
        .arg("-c")
        .arg(format!("exec {expanded}"))
        .env("PATH", format!("{path}:/opt/homebrew/bin:/usr/local/bin"))
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .kill_on_drop(true)
        .spawn()?;
    let (stdout, stdin) = (child.stdout.take().unwrap(), child.stdin.take().unwrap());
    Ok(ProxyStream {
        io: tokio::io::join(stdout, stdin),
        _child: child,
    })
}

fn agent_path(spec: &HostSpec) -> Option<PathBuf> {
    spec.agent_socket
        .clone()
        .or_else(|| std::env::var("SSH_AUTH_SOCK").ok())
        .filter(|p| !p.is_empty())
        .map(PathBuf::from)
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct ExecOutput {
    pub stdout: String,
    pub stderr: String,
    /// `None` si le serveur n'a pas donné de code (signal, coupure).
    pub exit_code: Option<u32>,
    pub truncated: bool,
}

#[derive(uniffi::Object)]
pub struct Connection {
    pub(crate) handle: Arc<Handle<Client>>,
    /// Les rebonds restent ouverts tant que la connexion vit.
    _jumps: Vec<Handle<Client>>,
    pub(crate) remote_targets: RemoteTargets,
    pub(crate) forward_agent: bool,
    closing: Arc<AtomicBool>,
}

/// Ouvre une connexion à travers tous les sauts de `chain`.
#[uniffi::export]
pub async fn connect(
    chain: Vec<HostSpec>,
    options: ConnectOptions,
    delegate: Arc<dyn ConnectionDelegate>,
) -> Result<Arc<Connection>, SshError> {
    on_rt(connect_chain(chain, options, delegate)).await
}

async fn connect_chain(
    chain: Vec<HostSpec>,
    options: ConnectOptions,
    delegate: Arc<dyn ConnectionDelegate>,
) -> Result<Arc<Connection>, SshError> {
    let known_hosts = options
        .known_hosts_path
        .map(PathBuf::from)
        .unwrap_or_else(hostkeys::default_path);
    let mut jumps: Vec<Handle<Client>> = Vec::new();
    let mut last: Option<(HostSpec, Handle<Client>, RemoteTargets, oneshot::Receiver<()>)> = None;

    for spec in chain {
        delegate.progress(format!("Connexion à {}:{}", spec.host, spec.port));
        let unreachable = |message: String| SshError::Unreachable {
            host: spec.host.clone(),
            message,
        };
        let stream: Box<dyn Stream> = if let Some((_, previous, ..)) = last.take() {
            let channel = previous
                .channel_open_direct_tcpip(spec.host.clone(), spec.port as u32, "127.0.0.1", 0)
                .await
                .map_err(|e| unreachable(format!("le rebond refuse le passage ({e})")))?;
            jumps.push(previous);
            Box::new(channel.into_stream())
        } else if let Some(command) = &spec.proxy_command {
            Box::new(spawn_proxy(command, &spec)?)
        } else {
            let tcp = tokio::time::timeout(
                TCP_TIMEOUT,
                TcpStream::connect((spec.host.as_str(), spec.port)),
            )
            .await
            .map_err(|_| unreachable("pas de réponse après 15 s".into()))?
            .map_err(|e| unreachable(e.to_string()))?;
            // Sans TCP_NODELAY, Nagle retient les frappes isolées.
            tcp.set_nodelay(true)?;
            Box::new(tcp)
        };

        let mut preferred = russh::Preferred::default();
        let known = hostkeys::known_algorithms(&known_hosts, &spec.host, spec.port);
        if !known.is_empty() {
            let (mut first, rest): (Vec<_>, Vec<_>) = preferred.key.iter().cloned().partition(|a| {
                known.iter().any(|k| k == a || (k.clone().is_rsa() && a.clone().is_rsa()))
            });
            first.extend(rest);
            preferred.key = Cow::Owned(first);
        }
        if !hostkeys::authorities(&known_hosts, &spec.host, spec.port).is_empty() {
            preferred.host_key_certificates = Cow::Owned(
                preferred
                    .key
                    .iter()
                    .filter(|a| matches!(a, Algorithm::Ed25519 | Algorithm::Ecdsa { .. } | Algorithm::Rsa { hash: Some(_) }))
                    .cloned()
                    .collect(),
            );
        }
        let mut config = client::Config::default();
        config.client_id = russh::SshId::Standard("SSH-2.0-Ayah_0.1".into());
        config.keepalive_interval = (options.keepalive_secs > 0)
            .then(|| Duration::from_secs(options.keepalive_secs as u64));
        config.keepalive_max = 3;
        config.nodelay = true;
        config.preferred = preferred;
        let config = Arc::new(config);

        let rejection = Arc::new(Mutex::new(None));
        let asking = Arc::new(AtomicBool::new(false));
        let remote_targets = RemoteTargets::default();
        let (alive, ended) = oneshot::channel();
        let handler = Client {
            delegate: delegate.clone(),
            host: spec.host.clone(),
            port: spec.port,
            known_hosts: known_hosts.clone(),
            rejection: rejection.clone(),
            asking: asking.clone(),
            remote_targets: remote_targets.clone(),
            agent_socket: spec.forward_agent.then(|| agent_path(&spec)).flatten(),
            _alive: alive,
        };
        let mut handle = tokio::select! {
            result = client::connect_stream(config, stream, handler) => result.map_err(|e| {
                rejection.lock().unwrap().take().unwrap_or_else(|| unreachable(e.to_string()))
            })?,
            _ = handshake_deadline(asking) => {
                return Err(unreachable("le serveur ne répond pas en SSH".into()));
            }
        };

        delegate.progress(format!("Authentification de {} sur {}", spec.user, spec.host));
        Authenticator { spec: &spec, delegate: &*delegate, handle: &mut handle, hardware_key: None }.run().await?;
        last = Some((spec, handle, remote_targets, ended));
    }

    let (spec, handle, remote_targets, ended) =
        last.ok_or_else(|| SshError::other("aucun serveur à joindre"))?;
    let connection = Arc::new(Connection {
        handle: Arc::new(handle),
        _jumps: jumps,
        remote_targets,
        forward_agent: spec.forward_agent,
        closing: Arc::default(),
    });
    connection.watch(ended, delegate);
    Ok(connection)
}

/// Se termine après 20 s sans compter le temps passé à attendre l'utilisateur.
async fn handshake_deadline(asking: Arc<AtomicBool>) {
    let step = Duration::from_millis(250);
    let mut left = HANDSHAKE_TIMEOUT;
    while !left.is_zero() {
        tokio::time::sleep(step).await;
        if !asking.load(Ordering::SeqCst) {
            left = left.saturating_sub(step);
        }
    }
}

struct Authenticator<'a> {
    spec: &'a HostSpec,
    delegate: &'a dyn ConnectionDelegate,
    handle: &'a mut Handle<Client>,
    /// Clé `sk-` ignorée : seul un agent sait parler à la clé USB.
    hardware_key: Option<String>,
}

/// Fait signer l'app à la place d'un fichier de clé.
struct AppSigner<'a> {
    id: String,
    delegate: &'a dyn ConnectionDelegate,
}

#[derive(Debug)]
struct SignRefused;

impl From<russh::SendError> for SignRefused {
    fn from(_: russh::SendError) -> Self {
        SignRefused
    }
}

fn put(out: &mut Vec<u8>, bytes: &[u8]) {
    out.extend((bytes.len() as u32).to_be_bytes());
    out.extend(bytes);
}

/// Entier positif au format SSH : sans zéro inutile, avec un zéro si le bit de signe est pris.
fn put_mpint(out: &mut Vec<u8>, bytes: &[u8]) {
    let start = bytes.iter().position(|b| *b != 0).unwrap_or(bytes.len());
    let mut value = bytes[start..].to_vec();
    if value.first().is_some_and(|b| b & 0x80 != 0) {
        value.insert(0, 0);
    }
    put(out, &value);
}

impl russh::Signer for AppSigner<'_> {
    type Error = SignRefused;

    async fn auth_sign(&mut self, _: &AgentIdentity, _: Option<HashAlg>, mut data: Vec<u8>) -> Result<Vec<u8>, SignRefused> {
        let raw = self.delegate.sign(self.id.clone(), data.clone()).await.ok_or(SignRefused)?;
        if raw.len() != 64 {
            return Err(SignRefused);
        }
        let (mut numbers, mut signature) = (Vec::new(), Vec::new());
        put_mpint(&mut numbers, &raw[..32]);
        put_mpint(&mut numbers, &raw[32..]);
        put(&mut signature, b"ecdsa-sha2-nistp256");
        put(&mut signature, &numbers);
        put(&mut data, &signature);
        Ok(data)
    }
}

enum Step {
    Done,
    /// Le serveur accepte encore ces méthodes.
    Continue(MethodSet),
}

impl From<AuthResult> for Step {
    fn from(r: AuthResult) -> Self {
        match r {
            AuthResult::Success => Step::Done,
            AuthResult::Failure { remaining_methods, .. } => Step::Continue(remaining_methods),
        }
    }
}

impl Authenticator<'_> {
    async fn run(&mut self) -> Result<(), SshError> {
        let user = self.spec.user.clone();
        let Step::Continue(mut methods) = self.handle.authenticate_none(&user).await?.into() else {
            return Ok(());
        };

        if methods.contains(&MethodKind::PublicKey) {
            match self.public_keys(&mut methods).await? {
                Step::Done => return Ok(()),
                Step::Continue(m) => methods = m,
            }
        }
        let mut saved = self.spec.password.clone();
        if methods.contains(&MethodKind::Password)
            && let Some(password) = saved.clone()
        {
            saved = None;
            match self.handle.authenticate_password(&user, password).await?.into() {
                Step::Done => return Ok(()),
                Step::Continue(m) => methods = m,
            }
        }
        if methods.contains(&MethodKind::KeyboardInteractive) {
            match self.keyboard_interactive(&mut saved).await? {
                Step::Done => return Ok(()),
                Step::Continue(m) => methods = m,
            }
        }
        let mut retry = self.spec.password.is_some();
        for _ in 0..3 {
            if !methods.contains(&MethodKind::Password) {
                break;
            }
            let password = self.ask_secret(PromptKind::Password, None, retry).await?;
            retry = true;
            match self.handle.authenticate_password(&user, password).await?.into() {
                Step::Done => return Ok(()),
                Step::Continue(m) => methods = m,
            }
        }
        if let Some(path) = &self.hardware_key {
            return Err(SshError::other(format!(
                "{path} est une clé matérielle. Chargez-la dans un agent avec ssh-add, puis indiquez cet agent dans la fiche de l'hôte."
            )));
        }
        let names: Vec<&str> = methods.iter().map(Into::into).collect();
        Err(SshError::AuthFailed {
            host: self.spec.host.clone(),
            user,
            methods: if names.is_empty() { "aucune".into() } else { names.join(", ") },
        })
    }

    async fn ask_secret(
        &self,
        kind: PromptKind,
        key_path: Option<&str>,
        retry: bool,
    ) -> Result<String, SshError> {
        let label = match kind {
            PromptKind::Passphrase => "Phrase secrète",
            _ => "Mot de passe",
        };
        self.delegate
            .prompt(AuthPrompt {
                kind,
                host: self.spec.host.clone(),
                user: self.spec.user.clone(),
                key_path: key_path.map(str::to_string),
                title: label.into(),
                instructions: String::new(),
                fields: vec![PromptField { label: label.into(), echo: false }],
                retry,
            })
            .await
            .and_then(|mut answers| answers.pop())
            .ok_or(SshError::Cancelled)
    }

    async fn public_keys(&mut self, methods: &mut MethodSet) -> Result<Step, SshError> {
        let mut agent = match agent_path(self.spec) {
            Some(path) => AgentClient::connect_uds(path).await.ok(),
            None => None,
        };
        let identities = match agent.as_mut() {
            Some(agent) => agent.request_identities().await.unwrap_or_default(),
            None => Vec::new(),
        };
        let mut tried: Vec<PublicKey> = Vec::new();

        // 0. Les clés de l'app.
        for app_key in &self.spec.app_keys {
            let Ok(public) = PublicKey::from_openssh(&app_key.public_key) else { continue };
            let mut signer = AppSigner { id: app_key.id.clone(), delegate: self.delegate };
            if let Ok(result) = self
                .handle
                .authenticate_publickey_with(&self.spec.user, public, None, &mut signer)
                .await
            {
                match result.into() {
                    Step::Done => return Ok(Step::Done),
                    Step::Continue(m) => *methods = m,
                }
            }
        }

        // 1. Les clés choisies pour cet hôte.
        for path in &self.spec.key_paths {
            let path = expand_home(path);
            // Si l'agent détient déjà la clé, il signe : pas de phrase secrète à demander.
            if let Ok(public) = russh::keys::load_public_key(format!("{path}.pub"))
                && let Some(agent) = agent.as_mut()
                && identities.iter().any(|i| matches!(i, AgentIdentity::PublicKey { key, .. } if key.key_data() == public.key_data()))
            {
                tried.push(public.clone());
                let hash = self.hash_for(&public).await?;
                if let Ok(result) = self
                    .handle
                    .authenticate_publickey_with(&self.spec.user, public, hash, agent)
                    .await
                {
                    match result.into() {
                        Step::Done => return Ok(Step::Done),
                        Step::Continue(m) => {
                            *methods = m;
                            continue;
                        }
                    }
                }
            }
            let key = match self.load_key(&path).await? {
                Some(key) => key,
                None => continue,
            };
            let public = key.public_key().clone();
            if matches!(public.algorithm(), Algorithm::SkEd25519 | Algorithm::SkEcdsaSha2NistP256) {
                self.hardware_key = Some(path);
                continue;
            }
            let key = PrivateKeyWithHashAlg::new(Arc::new(key), self.hash_for(&public).await?);
            let certificate = russh::keys::load_openssh_certificate(format!("{path}-cert.pub")).ok();
            if let Some(cert) = certificate {
                match self.handle.authenticate_openssh_cert(&self.spec.user, key.clone(), cert).await?.into() {
                    Step::Done => return Ok(Step::Done),
                    Step::Continue(m) => *methods = m,
                }
            }
            tried.push(public);
            match self.handle.authenticate_publickey(&self.spec.user, key).await?.into() {
                Step::Done => return Ok(Step::Done),
                Step::Continue(m) => *methods = m,
            }
        }

        // 2. Les autres clés de l'agent.
        if self.spec.use_agent
            && let Some(agent) = agent.as_mut()
        {
            let mut attempts = 0;
            for identity in &identities {
                if attempts >= MAX_AGENT_KEYS || !methods.contains(&MethodKind::PublicKey) {
                    break;
                }
                let result = match identity {
                    AgentIdentity::PublicKey { key, .. } => {
                        if tried.iter().any(|t| t.key_data() == key.key_data()) {
                            continue;
                        }
                        let hash = self.hash_for(key).await?;
                        self.handle
                            .authenticate_publickey_with(&self.spec.user, key.clone(), hash, agent)
                            .await
                    }
                    AgentIdentity::Certificate { certificate, .. } => {
                        let public = PublicKey::new(certificate.public_key().clone(), "");
                        let hash = self.hash_for(&public).await?;
                        self.handle
                            .authenticate_certificate_with(&self.spec.user, certificate.clone(), hash, agent)
                            .await
                    }
                };
                attempts += 1;
                if let Ok(result) = result {
                    match result.into() {
                        Step::Done => return Ok(Step::Done),
                        Step::Continue(m) => *methods = m,
                    }
                }
            }
        }
        Ok(Step::Continue(methods.clone()))
    }

    /// Seules les clés RSA ont besoin de négocier un hachage. La question peut
    /// coûter 1 s sur un vieux serveur : on ne la pose pas pour les autres clés.
    async fn hash_for(&self, key: &PublicKey) -> Result<Option<HashAlg>, SshError> {
        if !key.algorithm().is_rsa() {
            return Ok(None);
        }
        let supported = self.handle.best_supported_rsa_hash().await?;
        Ok(supported.unwrap_or(Some(HashAlg::Sha512)))
    }

    /// `None` si le fichier manque ou n'est pas une clé lisible.
    async fn load_key(&self, path: &str) -> Result<Option<PrivateKey>, SshError> {
        match load_secret_key(path, None) {
            Ok(key) => return Ok(Some(key)),
            Err(russh::keys::Error::KeyIsEncrypted) => {}
            Err(e) => {
                self.delegate.progress(format!("Clé {path} ignorée : {e}"));
                return Ok(None);
            }
        }
        for attempt in 0..3 {
            let passphrase = self
                .ask_secret(PromptKind::Passphrase, Some(path), attempt > 0)
                .await?;
            let path = path.to_string();
            // bcrypt occupe un cœur pendant ~100 ms : on le sort des threads réseau.
            let loaded = tokio::task::spawn_blocking(move || load_secret_key(path, Some(&passphrase))).await;
            if let Ok(Ok(key)) = loaded {
                return Ok(Some(key));
            }
        }
        Ok(None)
    }

    async fn keyboard_interactive(&mut self, saved: &mut Option<String>) -> Result<Step, SshError> {
        let mut asked = false;
        let mut methods = MethodSet::empty();
        for _ in 0..3 {
            let had_saved = saved.is_some();
            let mut asked_now = false;
            let mut response = self
                .handle
                .authenticate_keyboard_interactive_start(&self.spec.user, None::<String>)
                .await?;
            loop {
                match response {
                    KeyboardInteractiveAuthResponse::Success => return Ok(Step::Done),
                    KeyboardInteractiveAuthResponse::Failure { remaining_methods, .. } => {
                        methods = remaining_methods;
                        break;
                    }
                    KeyboardInteractiveAuthResponse::InfoRequest { name, instructions, prompts } => {
                        let answers = if prompts.is_empty() {
                            Vec::new()
                        } else if prompts.len() == 1
                            && !prompts[0].echo
                            && is_password_prompt(&prompts[0].prompt)
                            && saved.is_some()
                        {
                            vec![saved.take().unwrap()]
                        } else {
                            asked_now = true;
                            let password = prompts.len() == 1 && !prompts[0].echo && is_password_prompt(&prompts[0].prompt);
                            self.delegate
                                .prompt(AuthPrompt {
                                    kind: if password { PromptKind::Password } else { PromptKind::Challenge },
                                    host: self.spec.host.clone(),
                                    user: self.spec.user.clone(),
                                    key_path: None,
                                    title: name,
                                    instructions,
                                    fields: prompts
                                        .into_iter()
                                        .map(|p| PromptField { label: p.prompt, echo: p.echo })
                                        .collect(),
                                    retry: asked,
                                })
                                .await
                                .ok_or(SshError::Cancelled)?
                        };
                        response = self
                            .handle
                            .authenticate_keyboard_interactive_respond(answers)
                            .await?;
                    }
                }
            }
            asked |= asked_now;
            let used_saved = had_saved && saved.is_none();
            // Certains serveurs refusent d'emblée, sans poser de question.
            if !(asked_now || used_saved) || !methods.contains(&MethodKind::KeyboardInteractive) {
                break;
            }
        }
        // L'utilisateur a déjà répondu ici : inutile de redemander le même mot de passe ensuite.
        let kept: Vec<MethodKind> = methods
            .iter()
            .copied()
            .filter(|m| *m != MethodKind::KeyboardInteractive && !(asked && *m == MethodKind::Password))
            .collect();
        Ok(Step::Continue(MethodSet::from(kept.as_slice())))
    }
}

fn is_password_prompt(prompt: &str) -> bool {
    let p = prompt.to_lowercase();
    p.contains("password") || p.contains("mot de passe")
}

pub(crate) fn expand_home(path: &str) -> String {
    match path.strip_prefix("~/") {
        Some(rest) => std::env::home_dir()
            .unwrap_or_default()
            .join(rest)
            .to_string_lossy()
            .into_owned(),
        None => path.to_string(),
    }
}

impl Connection {
    /// Prévient l'app quand la connexion tombe.
    fn watch(&self, ended: oneshot::Receiver<()>, delegate: Arc<dyn ConnectionDelegate>) {
        let closing = self.closing.clone();
        runtime().spawn(async move {
            let _ = ended.await;
            let reason = if closing.load(Ordering::SeqCst) {
                "Connexion fermée"
            } else {
                "Connexion perdue"
            };
            delegate.disconnected(reason.into());
        });
    }

    pub(crate) async fn session_channel(&self) -> Result<Channel<Msg>, SshError> {
        self.handle.channel_open_session().await.map_err(|e| match e {
            russh::Error::ChannelOpenFailure(_) => SshError::other(
                "Le serveur refuse une session de plus sur cette connexion (voir MaxSessions)",
            ),
            e => e.into(),
        })
    }
}

#[uniffi::export]
impl Connection {
    pub fn is_closed(&self) -> bool {
        self.handle.is_closed()
    }

    pub async fn disconnect(self: Arc<Self>) {
        self.closing.store(true, Ordering::SeqCst);
        let _ = on_rt(async move {
            self.handle
                .disconnect(Disconnect::ByApplication, "", "")
                .await?;
            Ok(())
        })
        .await;
    }

    /// Aller-retour SSH complet, en microsecondes.
    pub async fn ping(self: Arc<Self>) -> Result<u64, SshError> {
        on_rt(async move {
            let start = Instant::now();
            tokio::time::timeout(Duration::from_secs(10), self.handle.send_ping())
                .await
                .map_err(|_| SshError::other("pas de réponse au ping"))??;
            if self.handle.is_closed() {
                return Err(SshError::Closed);
            }
            Ok(start.elapsed().as_micros() as u64)
        })
        .await
    }

    /// Lance une commande sans terminal et attend la fin.
    pub async fn exec(self: Arc<Self>, command: String, timeout_secs: u32) -> Result<ExecOutput, SshError> {
        on_rt(async move {
            let limit = Duration::from_secs(timeout_secs.max(1) as u64);
            tokio::time::timeout(limit, self.exec_inner(command))
                .await
                .map_err(|_| SshError::other(format!("commande arrêtée après {timeout_secs} s")))?
        })
        .await
    }
}

impl Connection {
    async fn exec_inner(&self, command: String) -> Result<ExecOutput, SshError> {
        const MAX_OUTPUT: usize = 4 * 1024 * 1024;
        let mut channel = self.session_channel().await?;
        channel.exec(true, command).await?;
        let _ = channel.eof().await;
        let (mut out, mut err) = (Vec::new(), Vec::new());
        let (mut exit_code, mut truncated) = (None, false);
        while let Some(msg) = channel.wait().await {
            let (target, data) = match msg {
                ChannelMsg::Data { data } => (&mut out, data),
                ChannelMsg::ExtendedData { data, .. } => (&mut err, data),
                ChannelMsg::ExitStatus { exit_status } => {
                    exit_code = Some(exit_status);
                    continue;
                }
                ChannelMsg::Failure => return Err(SshError::other("le serveur refuse la commande")),
                _ => continue,
            };
            let room = MAX_OUTPUT.saturating_sub(target.len());
            truncated |= data.len() > room;
            target.extend_from_slice(&data[..data.len().min(room)]);
        }
        Ok(ExecOutput {
            stdout: String::from_utf8_lossy(&out).into_owned(),
            stderr: String::from_utf8_lossy(&err).into_owned(),
            exit_code,
            truncated,
        })
    }
}
