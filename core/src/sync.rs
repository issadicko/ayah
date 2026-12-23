//! Copie d'un dossier dans un seul sens, avec un plan montré avant toute écriture.

use crate::hostkeys::glob;
use crate::sftp::{EntryKind, PartFile, Progress, Sftp, Transfer, TransferObserver, copy, join, list_dir, safe_name, start};
use crate::{SshError, on_rt};
use russh_sftp::client::SftpSession;
use russh_sftp::protocol::{FileAttributes, OpenFlags};
use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tokio::task::JoinSet;

/// Dossiers distants lus en même temps : un par un, 500 dossiers à 80 ms prendraient 40 s.
const PARALLEL_LISTS: usize = 16;

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum SyncKind {
    MakeDir,
    Copy,
    /// Remplace un fichier différent.
    Replace,
    Delete,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct SyncAction {
    pub kind: SyncKind,
    /// Chemin relatif au dossier synchronisé.
    pub path: String,
    pub is_dir: bool,
    pub size: u64,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct SyncPlan {
    pub actions: Vec<SyncAction>,
    /// Fichiers déjà identiques.
    pub same: u64,
    /// Liens et conflits que la synchronisation laisse en place.
    pub skipped: Vec<String>,
}

#[derive(Clone, Copy, PartialEq)]
enum Node {
    Dir,
    File { size: u64, modified: u64 },
    /// Lien, socket… : jamais suivi, jamais supprimé.
    Other,
}

#[derive(Default)]
struct Tree {
    nodes: BTreeMap<String, Node>,
    /// Éléments exclus. Leurs dossiers parents ne peuvent pas être supprimés.
    excluded: BTreeSet<String>,
}

fn is_excluded(name: &str, patterns: &[String]) -> bool {
    patterns.iter().any(|p| glob(p, name))
}

fn child(dir: &str, name: &str) -> String {
    if dir.is_empty() { name.into() } else { format!("{dir}/{name}") }
}

async fn scan_local(root: PathBuf, patterns: Vec<String>) -> Result<Tree, SshError> {
    let scan = move || -> Result<Tree, SshError> {
        let (mut tree, mut stack) = (Tree::default(), vec![String::new()]);
        while let Some(dir) = stack.pop() {
            for item in std::fs::read_dir(root.join(&dir))? {
                let item = item?;
                // Un nom qui n'est pas en UTF-8 ne survivrait pas à l'aller-retour.
                let Ok(name) = item.file_name().into_string() else {
                    tree.nodes.insert(child(&dir, &item.file_name().to_string_lossy()), Node::Other);
                    continue;
                };
                let path = child(&dir, &name);
                if is_excluded(&name, &patterns) {
                    tree.excluded.insert(path);
                    continue;
                }
                let meta = item.metadata()?;
                let node = if meta.is_dir() {
                    stack.push(path.clone());
                    Node::Dir
                } else if meta.is_file() {
                    Node::File { size: meta.len(), modified: seconds(meta.modified()?) }
                } else {
                    Node::Other
                };
                tree.nodes.insert(path, node);
            }
        }
        Ok(tree)
    };
    tokio::task::spawn_blocking(scan).await.map_err(|e| SshError::other(e.to_string()))?
}

fn seconds(time: SystemTime) -> u64 {
    time.duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs())
}

async fn scan_remote(session: &Arc<SftpSession>, root: &str, patterns: &[String]) -> Result<Tree, SshError> {
    let mut tree = Tree::default();
    let mut waiting = vec![String::new()];
    let mut running = JoinSet::new();
    loop {
        while running.len() < PARALLEL_LISTS
            && let Some(dir) = waiting.pop()
        {
            let (session, full) = (session.clone(), if dir.is_empty() { root.to_string() } else { join(root, &dir) });
            running.spawn(async move { (dir, list_dir(&session, &full).await) });
        }
        let Some(result) = running.join_next().await else { break };
        let (dir, entries) = result.map_err(|e| SshError::other(e.to_string()))?;
        for entry in entries? {
            let path = child(&dir, safe_name(&entry.name)?);
            if is_excluded(&entry.name, patterns) {
                tree.excluded.insert(path);
                continue;
            }
            let node = match entry.kind {
                EntryKind::Directory => {
                    waiting.push(path.clone());
                    Node::Dir
                }
                EntryKind::File => Node::File {
                    size: entry.size,
                    modified: entry.modified.unwrap_or(0),
                },
                _ => Node::Other,
            };
            tree.nodes.insert(path, node);
        }
    }
    Ok(tree)
}

fn is_inside(path: &str, dir: &str) -> bool {
    path.strip_prefix(dir).is_some_and(|rest| rest.starts_with('/'))
}

fn make_plan(source: &Tree, target: &Tree, delete_extra: bool) -> SyncPlan {
    let mut plan = SyncPlan { actions: Vec::new(), same: 0, skipped: Vec::new() };
    let mut blocked: Option<String> = None;
    let action = |kind, path: &str, is_dir, size| SyncAction { kind, path: path.into(), is_dir, size };
    // Une BTreeMap donne « a » avant « a/b » : un dossier existe avant son contenu.
    for (path, node) in &source.nodes {
        if blocked.as_ref().is_some_and(|dir| is_inside(path, dir)) {
            continue;
        }
        match (*node, target.nodes.get(path)) {
            (Node::Other, _) => plan.skipped.push(path.clone()),
            (Node::Dir, Some(Node::Dir)) => {}
            (Node::Dir, None) => plan.actions.push(action(SyncKind::MakeDir, path, true, 0)),
            (Node::File { size, .. }, None) => plan.actions.push(action(SyncKind::Copy, path, false, size)),
            (Node::File { size, modified }, Some(Node::File { size: old, modified: before })) => {
                if size == *old && modified.abs_diff(*before) <= 1 {
                    plan.same += 1;
                } else {
                    plan.actions.push(action(SyncKind::Replace, path, false, size));
                }
            }
            // Un dossier face à un fichier, ou l'inverse : à l'utilisateur de trancher.
            (node, Some(_)) => {
                plan.skipped.push(path.clone());
                if node == Node::Dir {
                    blocked = Some(path.clone());
                }
            }
        }
    }
    if delete_extra {
        let mut deleted: Option<String> = None;
        for (path, node) in &target.nodes {
            if source.nodes.contains_key(path) || deleted.as_ref().is_some_and(|dir| is_inside(path, dir)) {
                continue;
            }
            // Un fichier du côté source bloque ce dossier : on ne touche pas à son contenu.
            if plan.skipped.iter().any(|s| is_inside(path, s)) {
                continue;
            }
            match node {
                Node::Other => plan.skipped.push(path.clone()),
                Node::File { size, .. } => plan.actions.push(action(SyncKind::Delete, path, false, *size)),
                Node::Dir => {
                    let keeps = target.excluded.iter().any(|e| is_inside(e, path))
                        || target.nodes.iter().any(|(p, n)| *n == Node::Other && is_inside(p, path));
                    if !keeps {
                        plan.actions.push(action(SyncKind::Delete, path, true, 0));
                        deleted = Some(path.clone());
                    }
                }
            }
        }
    }
    plan
}

/// Refuse un chemin qui sortirait du dossier.
fn checked(path: &str) -> Result<&str, SshError> {
    for part in path.split('/') {
        safe_name(part)?;
    }
    Ok(path)
}

#[uniffi::export]
impl Sftp {
    /// Compare les deux dossiers par taille et par date. N'écrit rien.
    pub async fn plan_sync(
        self: Arc<Self>,
        local_dir: String,
        remote_dir: String,
        to_server: bool,
        delete_extra: bool,
        excludes: Vec<String>,
    ) -> Result<SyncPlan, SshError> {
        on_rt(async move {
            let (local, remote) = tokio::try_join!(
                scan_local(PathBuf::from(local_dir), excludes.clone()),
                scan_remote(&self.session, &remote_dir, &excludes)
            )?;
            Ok(if to_server { make_plan(&local, &remote, delete_extra) } else { make_plan(&remote, &local, delete_extra) })
        })
        .await
    }

    /// Exécute un plan. L'app met elle-même à la corbeille les fichiers à supprimer sur le Mac.
    pub fn run_sync(
        &self,
        local_dir: String,
        remote_dir: String,
        to_server: bool,
        actions: Vec<SyncAction>,
        observer: Arc<dyn TransferObserver>,
    ) -> Arc<Transfer> {
        let session = Arc::new(Sftp { session: self.session.clone() });
        start(observer, move |progress| async move {
            let total = actions.iter().filter(|a| a.kind != SyncKind::Delete).map(|a| a.size).sum();
            progress.total.store(total, Ordering::Relaxed);
            let local = PathBuf::from(local_dir);
            for action in actions {
                let path = checked(&action.path)?;
                let (here, there) = (local.join(path), join(&remote_dir, path));
                match action.kind {
                    SyncKind::MakeDir if to_server => session.session.create_dir(&there).await?,
                    SyncKind::MakeDir => tokio::fs::create_dir(&here).await?,
                    SyncKind::Delete if to_server => session.clone().remove(there).await?,
                    SyncKind::Delete => {}
                    _ if to_server => send(&session.session, &here, &there, &progress).await?,
                    _ => receive(&session.session, &there, &here, &progress).await?,
                }
            }
            Ok(())
        })
    }
}

/// La date suit le fichier : au prochain passage, il compte comme identique.
async fn send(session: &SftpSession, local: &Path, remote: &str, progress: &Progress) -> Result<(), SshError> {
    use std::os::unix::fs::PermissionsExt;
    let source = tokio::fs::File::open(local).await?;
    let meta = source.metadata().await?;
    let attrs = FileAttributes { permissions: Some(meta.permissions().mode() & 0o777), ..FileAttributes::empty() };
    let flags = OpenFlags::WRITE | OpenFlags::CREATE | OpenFlags::TRUNCATE;
    let dest = session.open_with_flags_and_attributes(remote, flags, attrs).await?;
    copy(source, dest, remote, progress).await?;
    let modified = seconds(meta.modified()?) as u32;
    let times = FileAttributes { atime: Some(modified), mtime: Some(modified), ..FileAttributes::empty() };
    Ok(session.set_metadata(remote, times).await?)
}

async fn receive(session: &SftpSession, remote: &str, local: &Path, progress: &Progress) -> Result<(), SshError> {
    use std::os::unix::fs::PermissionsExt;
    let meta = session.metadata(remote).await?;
    let mut part = local.to_path_buf().into_os_string();
    part.push(".ayah-part");
    let part = PathBuf::from(part);
    let guard = PartFile(Some(part.clone()));
    let source = session.open(remote).await?;
    copy(source, tokio::fs::File::create(&part).await?, remote, progress).await?;
    let mode = meta.permissions.unwrap_or(0o644) & 0o777;
    tokio::fs::set_permissions(&part, std::fs::Permissions::from_mode(mode)).await?;
    if let Some(modified) = meta.mtime {
        let time = UNIX_EPOCH + Duration::from_secs(modified.into());
        // `File::open` suffit : macOS vérifie le propriétaire, pas le mode d'ouverture.
        let _ = std::fs::File::open(&part).and_then(|f| f.set_modified(time));
    }
    tokio::fs::rename(&part, local).await?;
    guard.keep();
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tree(items: &[(&str, Node)], excluded: &[&str]) -> Tree {
        Tree {
            nodes: items.iter().map(|(p, n)| (p.to_string(), *n)).collect(),
            excluded: excluded.iter().map(|s| s.to_string()).collect(),
        }
    }
    fn file(size: u64, modified: u64) -> Node {
        Node::File { size, modified }
    }
    fn show(plan: &SyncPlan) -> Vec<String> {
        plan.actions.iter().map(|a| format!("{:?} {}", a.kind, a.path)).collect()
    }

    #[test]
    fn plan_copies_differences_and_protects_what_it_does_not_know() {
        let source = tree(&[("a", Node::Dir), ("a/new", file(1, 9)), ("same", file(5, 100)), ("edit", file(5, 200)), ("lien", Node::Other)], &[]);
        let target = tree(
            &[("same", file(5, 101)), ("edit", file(5, 100)), ("old", Node::Dir), ("old/x", file(1, 1)), ("repo", Node::Dir), ("repo/y", file(1, 1)), ("lien2", Node::Other)],
            &["repo/.git"],
        );
        let plan = make_plan(&source, &target, false);
        assert_eq!(show(&plan), ["MakeDir a", "Copy a/new", "Replace edit"]);
        assert_eq!((plan.same, plan.skipped.as_slice()), (1, ["lien".to_string()].as_slice()));
        // « repo » contient un élément exclu : le dossier reste, son fichier part.
        let plan = make_plan(&source, &target, true);
        assert_eq!(show(&plan)[3..], ["Delete old", "Delete repo/y"]);
        assert_eq!(plan.skipped, ["lien", "lien2"]);
    }

    #[test]
    fn plan_never_replaces_a_folder_with_a_file() {
        let source = tree(&[("x", file(1, 1)), ("y", Node::Dir), ("y/z", file(1, 1))], &[]);
        let target = tree(&[("x", Node::Dir), ("x/keep", file(1, 1)), ("y", file(1, 1))], &[]);
        let plan = make_plan(&source, &target, true);
        assert!(plan.actions.is_empty(), "{:?}", plan.actions);
        assert_eq!(plan.skipped, ["x", "y"]);
    }

    #[test]
    fn paths_stay_inside_the_folder() {
        assert!(checked("a/b").is_ok());
        for bad in ["../a", "a/../../b", "/etc", "a//b", ""] {
            assert!(checked(bad).is_err(), "{bad}");
        }
    }
}
