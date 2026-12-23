//! Vérification des clés de serveur avec `known_hosts`.

use crate::SshError;
use russh::keys::known_hosts::{known_host_keys_path, learn_known_hosts_path};
use russh::keys::{Algorithm, HashAlg, PublicKey};
use std::path::{Path, PathBuf};

pub(crate) enum Verdict {
    Known,
    /// `other_types` : le serveur est connu, mais avec un autre type de clé.
    Unknown { other_types: bool },
    Changed { line: u32 },
    Revoked,
}

pub(crate) fn default_path() -> PathBuf {
    std::env::home_dir()
        .unwrap_or_default()
        .join(".ssh/known_hosts")
}

pub(crate) fn fingerprint(key: &PublicKey) -> String {
    key.fingerprint(HashAlg::Sha256).to_string()
}

pub(crate) fn check(
    path: &Path,
    host: &str,
    port: u16,
    key: &PublicKey,
) -> Result<Verdict, SshError> {
    if is_revoked(path, key) {
        return Ok(Verdict::Revoked);
    }
    let recorded = known_host_keys_path(host, port, path)
        .map_err(|e| SshError::other(format!("known_hosts illisible : {e}")))?;
    // OpenSSH accepte plusieurs clés du même type pour un hôte : une seule suffit.
    if recorded.iter().any(|(_, k)| k.key_data() == key.key_data()) {
        return Ok(Verdict::Known);
    }
    if let Some((line, _)) = recorded
        .iter()
        .find(|(_, k)| k.algorithm() == key.algorithm())
    {
        return Ok(Verdict::Changed { line: *line as u32 });
    }
    Ok(Verdict::Unknown {
        other_types: !recorded.is_empty(),
    })
}

fn is_revoked(path: &Path, key: &PublicKey) -> bool {
    let Ok(text) = std::fs::read_to_string(path) else {
        return false;
    };
    let Ok(openssh) = key.to_openssh() else {
        return false;
    };
    let Some(blob) = openssh.split_whitespace().nth(1) else {
        return false;
    };
    text.lines()
        .filter(|l| l.starts_with("@revoked"))
        .any(|l| l.split_whitespace().any(|w| w == blob))
}

pub(crate) fn learn(path: &Path, host: &str, port: u16, key: &PublicKey) -> Result<(), SshError> {
    learn_known_hosts_path(host, port, key, path)
        .map_err(|e| SshError::other(format!("écriture de known_hosts impossible : {e}")))
}

/// Algorithmes déjà enregistrés pour cet hôte. On les demande en premier, comme
/// OpenSSH, pour que le serveur présente la clé que l'utilisateur a validée.
pub(crate) fn known_algorithms(path: &Path, host: &str, port: u16) -> Vec<Algorithm> {
    known_host_keys_path(host, port, path)
        .unwrap_or_default()
        .into_iter()
        .map(|(_, k)| k.algorithm())
        .collect()
}

/// Retire toutes les clés d'un hôte de `~/.ssh/known_hosts`.
/// `ssh-keygen -R` sait traiter les noms hachés et garde une copie `.old`.
#[uniffi::export]
pub fn forget_host_key(host: String, port: u16) -> Result<(), SshError> {
    let name = if port == 22 {
        host
    } else {
        format!("[{host}]:{port}")
    };
    let out = std::process::Command::new("/usr/bin/ssh-keygen")
        .arg("-R")
        .arg(name)
        .output()?;
    if out.status.success() {
        Ok(())
    } else {
        Err(SshError::other(
            String::from_utf8_lossy(&out.stderr).trim().to_string(),
        ))
    }
}
