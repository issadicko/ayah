//! Fichiers distants.

use crate::conn::Connection;
use crate::{SshError, on_rt, runtime};
use russh_sftp::client::{Config, SftpSession};
use russh_sftp::protocol::{FileAttributes, FileType, OpenFlags};
use std::path::{Component, Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::task::AbortHandle;

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum EntryKind {
    File,
    Directory,
    Symlink,
    Other,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct RemoteEntry {
    pub name: String,
    pub path: String,
    pub kind: EntryKind,
    /// Vrai pour un dossier ou un lien vers un dossier.
    pub is_dir: bool,
    pub size: u64,
    pub modified: Option<u64>,
    pub permissions: Option<u32>,
}

/// Suivi d'un transfert. Appelé depuis un thread réseau, au plus 10 fois par seconde.
#[uniffi::export(with_foreign)]
pub trait TransferObserver: Send + Sync {
    fn progress(&self, done: u64, total: u64, current: String);
    /// `None` = réussite.
    fn finished(&self, error: Option<String>);
}

#[derive(uniffi::Object)]
pub struct Transfer {
    task: AbortHandle,
    observer: Arc<dyn TransferObserver>,
}

#[uniffi::export]
impl Transfer {
    pub fn cancel(&self) {
        if !self.task.is_finished() {
            self.task.abort();
            self.observer.finished(Some("Transfert annulé".into()));
        }
    }
}

#[derive(uniffi::Object)]
pub struct Sftp {
    pub(crate) session: Arc<SftpSession>,
}

#[uniffi::export]
impl Connection {
    pub async fn open_sftp(self: Arc<Self>) -> Result<Arc<Sftp>, SshError> {
        on_rt(async move {
            let channel = self.session_channel().await?;
            channel.request_subsystem(true, "sftp").await?;
            // 64 requêtes en vol : à 80 ms de ping, 16 plafonneraient l'envoi à ~6 Mo/s.
            let config = Config {
                max_concurrent_reads: 64,
                max_concurrent_writes: 64,
                request_timeout_secs: 30,
                ..Default::default()
            };
            let session = SftpSession::new_with_config(channel.into_stream(), config)
                .await
                .map_err(|e| SshError::other(format!("SFTP indisponible sur ce serveur : {e}")))?;
            Ok(Arc::new(Sftp {
                session: Arc::new(session),
            }))
        })
        .await
    }
}

pub(crate) fn join(dir: &str, name: &str) -> String {
    if dir.ends_with('/') {
        format!("{dir}{name}")
    } else {
        format!("{dir}/{name}")
    }
}

/// Un serveur malveillant peut annoncer un fichier nommé `../../.zshrc`.
/// On refuse tout nom qui n'est pas un simple nom de fichier.
pub(crate) fn safe_name(name: &str) -> Result<&str, SshError> {
    let mut parts = Path::new(name).components();
    match (parts.next(), parts.next()) {
        (Some(Component::Normal(_)), None) if !name.contains(['/', '\0']) => Ok(name),
        _ => Err(SshError::other(format!("nom de fichier refusé : {name:?}"))),
    }
}

fn kind_of(t: FileType) -> EntryKind {
    match t {
        FileType::Dir => EntryKind::Directory,
        FileType::File => EntryKind::File,
        FileType::Symlink => EntryKind::Symlink,
        FileType::Other => EntryKind::Other,
    }
}

pub(crate) async fn list_dir(session: &SftpSession, path: &str) -> Result<Vec<RemoteEntry>, SshError> {
    let mut entries = Vec::new();
    for item in session.read_dir(path).await? {
        let name = item.file_name().to_string();
        if name == "." || name == ".." {
            continue;
        }
        let meta = item.metadata();
        let kind = kind_of(meta.file_type());
        let full = join(path, &name);
        let is_dir = match kind {
            EntryKind::Directory => true,
            EntryKind::Symlink => session.metadata(&full).await.is_ok_and(|m| m.is_dir()),
            _ => false,
        };
        entries.push(RemoteEntry {
            name,
            path: full,
            kind,
            is_dir,
            size: meta.len(),
            modified: meta.mtime.map(u64::from),
            permissions: meta.permissions.map(|p| p & 0o7777),
        });
    }
    Ok(entries)
}

#[uniffi::export]
impl Sftp {
    pub async fn home(self: Arc<Self>) -> Result<String, SshError> {
        on_rt(async move { Ok(self.session.canonicalize(".").await?.to_string()) }).await
    }

    pub async fn list(self: Arc<Self>, path: String) -> Result<Vec<RemoteEntry>, SshError> {
        on_rt(async move { list_dir(&self.session, &path).await }).await
    }

    /// Taille et date d'un fichier. `None` s'il n'existe plus.
    pub async fn stat(self: Arc<Self>, path: String) -> Result<Option<RemoteEntry>, SshError> {
        on_rt(async move {
            if !self.session.try_exists(&path).await? {
                return Ok(None);
            }
            let meta = self.session.metadata(&path).await?;
            Ok(Some(RemoteEntry {
                name: path.rsplit('/').next().unwrap_or_default().to_string(),
                kind: kind_of(meta.file_type()),
                is_dir: meta.is_dir(),
                size: meta.len(),
                modified: meta.mtime.map(u64::from),
                permissions: meta.permissions.map(|p| p & 0o7777),
                path,
            }))
        })
        .await
    }

    pub async fn exists(self: Arc<Self>, path: String) -> Result<bool, SshError> {
        on_rt(async move { Ok(self.session.try_exists(path).await?) }).await
    }

    pub async fn mkdir(self: Arc<Self>, path: String) -> Result<(), SshError> {
        on_rt(async move { Ok(self.session.create_dir(path).await?) }).await
    }

    pub async fn rename(self: Arc<Self>, from: String, to: String) -> Result<(), SshError> {
        on_rt(async move { Ok(self.session.rename(from, to).await?) }).await
    }

    pub async fn chmod(self: Arc<Self>, path: String, mode: u32) -> Result<(), SshError> {
        on_rt(async move {
            let attrs = FileAttributes {
                permissions: Some(mode & 0o7777),
                ..FileAttributes::empty()
            };
            Ok(self.session.set_metadata(path, attrs).await?)
        })
        .await
    }

    /// Supprime un fichier, ou un dossier avec tout son contenu.
    /// Un lien symbolique est supprimé, jamais suivi.
    pub async fn remove(self: Arc<Self>, path: String) -> Result<(), SshError> {
        on_rt(async move {
            if !self.session.symlink_metadata(&path).await?.is_dir() {
                return Ok(self.session.remove_file(path).await?);
            }
            let (mut stack, mut dirs) = (vec![path], Vec::new());
            while let Some(dir) = stack.pop() {
                for item in self.session.read_dir(&dir).await? {
                    let name = item.file_name().to_string();
                    let full = join(&dir, safe_name(&name)?);
                    if item.file_type() == FileType::Dir {
                        stack.push(full);
                    } else {
                        self.session.remove_file(full).await?;
                    }
                }
                dirs.push(dir);
            }
            // Les enfants arrivent après leurs parents : on supprime à l'envers.
            for dir in dirs.into_iter().rev() {
                self.session.remove_dir(dir).await?;
            }
            Ok(())
        })
        .await
    }

    /// Copie des éléments distants dans `local_dir`. Remplace les fichiers du même nom.
    pub fn download(
        &self,
        remote_paths: Vec<String>,
        local_dir: String,
        observer: Arc<dyn TransferObserver>,
    ) -> Arc<Transfer> {
        let session = self.session.clone();
        start(observer, move |progress| async move {
            download_all(&session, remote_paths, PathBuf::from(local_dir), &progress).await
        })
    }

    /// Copie des éléments locaux dans `remote_dir`. Remplace les fichiers du même nom.
    pub fn upload(
        &self,
        local_paths: Vec<String>,
        remote_dir: String,
        observer: Arc<dyn TransferObserver>,
    ) -> Arc<Transfer> {
        let session = self.session.clone();
        start(observer, move |progress| async move {
            upload_all(&session, local_paths, remote_dir, &progress).await
        })
    }
}

pub(crate) struct Progress {
    observer: Arc<dyn TransferObserver>,
    done: AtomicU64,
    pub(crate) total: AtomicU64,
}

pub(crate) fn start<F, Fut>(observer: Arc<dyn TransferObserver>, job: F) -> Arc<Transfer>
where
    F: FnOnce(Arc<Progress>) -> Fut,
    Fut: Future<Output = Result<(), SshError>> + Send + 'static,
{
    let progress = Arc::new(Progress {
        observer: observer.clone(),
        done: AtomicU64::new(0),
        total: AtomicU64::new(0),
    });
    let job = job(progress.clone());
    let task = runtime().spawn(async move {
        let result = job.await;
        let (done, total) = (
            progress.done.load(Ordering::Relaxed),
            progress.total.load(Ordering::Relaxed),
        );
        progress.observer.progress(done, total, String::new());
        progress.observer.finished(result.err().map(|e| e.to_string()));
    });
    Arc::new(Transfer {
        task: task.abort_handle(),
        observer,
    })
}

pub(crate) async fn copy(
    mut from: impl AsyncRead + Unpin,
    mut to: impl AsyncWrite + Unpin,
    name: &str,
    progress: &Progress,
) -> Result<(), SshError> {
    let mut buf = vec![0u8; 256 * 1024];
    let mut last = Instant::now();
    loop {
        let n = from.read(&mut buf).await?;
        if n == 0 {
            break;
        }
        to.write_all(&buf[..n]).await?;
        let done = progress.done.fetch_add(n as u64, Ordering::Relaxed) + n as u64;
        if last.elapsed() >= Duration::from_millis(100) {
            last = Instant::now();
            progress
                .observer
                .progress(done, progress.total.load(Ordering::Relaxed), name.into());
        }
    }
    to.flush().await?;
    to.shutdown().await?;
    Ok(())
}

async fn download_all(
    session: &SftpSession,
    remotes: Vec<String>,
    local_dir: PathBuf,
    progress: &Progress,
) -> Result<(), SshError> {
    // On liste d'abord tout, pour afficher un total exact.
    let mut files: Vec<(String, PathBuf, Option<u32>)> = Vec::new();
    let mut stack = Vec::new();
    for remote in remotes {
        let name = remote.trim_end_matches('/').rsplit('/').next().unwrap_or("");
        let local = local_dir.join(safe_name(name)?);
        let meta = session.metadata(&remote).await?;
        if meta.is_dir() {
            stack.push((remote, local));
        } else {
            progress.total.fetch_add(meta.len(), Ordering::Relaxed);
            files.push((remote, local, meta.permissions));
        }
    }
    while let Some((remote, local)) = stack.pop() {
        tokio::fs::create_dir_all(&local).await?;
        for entry in list_dir(session, &remote).await? {
            let target = local.join(safe_name(&entry.name)?);
            match entry.kind {
                EntryKind::Directory => stack.push((entry.path, target)),
                EntryKind::File => {
                    progress.total.fetch_add(entry.size, Ordering::Relaxed);
                    files.push((entry.path, target, entry.permissions));
                }
                // Suivre un lien vers un dossier pourrait boucler sans fin.
                EntryKind::Symlink if !entry.is_dir => {
                    if let Ok(meta) = session.metadata(&entry.path).await
                        && meta.file_type() == FileType::File
                    {
                        progress.total.fetch_add(meta.len(), Ordering::Relaxed);
                        files.push((entry.path, target, meta.permissions));
                    }
                }
                _ => {}
            }
        }
    }
    for (remote, local, mode) in files {
        // Écriture à côté puis renommage : une coupure n'abîme pas le fichier existant.
        let mut part = local.clone().into_os_string();
        part.push(".ayah-part");
        let part = PathBuf::from(part);
        let guard = PartFile(Some(part.clone()));
        let source = session.open(&remote).await?;
        let dest = tokio::fs::File::create(&part).await?;
        copy(source, dest, &remote, progress).await?;
        if let Some(mode) = mode {
            use std::os::unix::fs::PermissionsExt;
            let perms = std::fs::Permissions::from_mode(mode & 0o777);
            let _ = tokio::fs::set_permissions(&part, perms).await;
        }
        tokio::fs::rename(&part, &local).await?;
        guard.keep();
    }
    Ok(())
}

/// Supprime le fichier partiel si le transfert échoue ou s'arrête.
pub(crate) struct PartFile(pub(crate) Option<PathBuf>);

impl PartFile {
    pub(crate) fn keep(mut self) {
        self.0 = None;
    }
}

impl Drop for PartFile {
    fn drop(&mut self) {
        if let Some(path) = &self.0 {
            let _ = std::fs::remove_file(path);
        }
    }
}

async fn upload_all(
    session: &SftpSession,
    locals: Vec<String>,
    remote_dir: String,
    progress: &Progress,
) -> Result<(), SshError> {
    use std::os::unix::fs::PermissionsExt;
    let mut files = Vec::new();
    let mut stack: Vec<(PathBuf, String)> = Vec::new();
    for local in locals {
        let local = PathBuf::from(local);
        let name = local
            .file_name()
            .ok_or_else(|| SshError::other("chemin local sans nom"))?
            .to_string_lossy()
            .into_owned();
        stack.push((local, join(&remote_dir, &name)));
    }
    while let Some((local, remote)) = stack.pop() {
        let meta = tokio::fs::metadata(&local).await?;
        if meta.is_dir() {
            if !session.try_exists(&remote).await? {
                session.create_dir(&remote).await?;
            }
            let mut dir = tokio::fs::read_dir(&local).await?;
            while let Some(item) = dir.next_entry().await? {
                // Même règle qu'à la réception : pas de lien vers un dossier.
                if item.file_type().await?.is_symlink()
                    && !tokio::fs::metadata(item.path()).await.is_ok_and(|m| m.is_file())
                {
                    continue;
                }
                let name = item.file_name().to_string_lossy().into_owned();
                stack.push((item.path(), join(&remote, &name)));
            }
        } else if meta.is_file() {
            progress.total.fetch_add(meta.len(), Ordering::Relaxed);
            files.push((local, remote, meta.permissions().mode() & 0o777));
        }
    }
    for (local, remote, mode) in files {
        let source = tokio::fs::File::open(&local).await?;
        // Les droits ne s'appliquent qu'à un nouveau fichier : un fichier
        // existant garde les siens, son propriétaire et ses liens.
        let attrs = FileAttributes {
            permissions: Some(mode),
            ..FileAttributes::empty()
        };
        let dest = session
            .open_with_flags_and_attributes(
                &remote,
                OpenFlags::WRITE | OpenFlags::CREATE | OpenFlags::TRUNCATE,
                attrs,
            )
            .await?;
        copy(source, dest, &local.to_string_lossy(), progress).await?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::safe_name;

    #[test]
    fn rejects_names_that_escape_the_target_directory() {
        for bad in ["..", ".", "", "a/b", "/etc/passwd", "../x", "a\0b"] {
            assert!(safe_name(bad).is_err(), "{bad:?}");
        }
        for good in ["a", ".zshrc", "été.txt", "a b", "..."] {
            assert!(safe_name(good).is_ok(), "{good:?}");
        }
    }
}
