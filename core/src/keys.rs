//! Clés de l'utilisateur dans `~/.ssh`.

use crate::conn::{Connection, expand_home};
use crate::{SshError, on_rt};
use russh::keys::ssh_key::LineEnding;
use russh::keys::{Algorithm, HashAlg, PrivateKey, load_public_key};
use std::io::Write;
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;
use std::sync::Arc;

#[derive(Debug, Clone, uniffi::Record)]
pub struct KeyInfo {
    pub name: String,
    pub path: String,
    pub algorithm: String,
    pub fingerprint: String,
    pub comment: String,
    pub public_key: String,
}

fn info(path: &str) -> Option<KeyInfo> {
    let public = load_public_key(format!("{path}.pub")).ok()?;
    let line = std::fs::read_to_string(format!("{path}.pub")).ok()?;
    Some(KeyInfo {
        name: Path::new(path).file_name()?.to_string_lossy().into_owned(),
        path: path.to_string(),
        algorithm: public.algorithm().to_string(),
        fingerprint: public.fingerprint(HashAlg::Sha256).to_string(),
        comment: line.trim().splitn(3, ' ').nth(2).unwrap_or("").to_string(),
        public_key: line.trim().to_string(),
    })
}

/// Paires de clés de `~/.ssh` : un fichier et son `.pub`.
#[uniffi::export]
pub fn list_keys() -> Vec<KeyInfo> {
    let mut keys: Vec<KeyInfo> = std::fs::read_dir(expand_home("~/.ssh/"))
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|e| {
            let path = e.path().to_string_lossy().into_owned();
            let private = path.strip_suffix(".pub")?;
            (Path::new(private).is_file() && !private.ends_with("-cert")).then(|| info(private))?
        })
        .collect();
    keys.sort_by_key(|k| k.name.to_lowercase());
    keys
}

/// Crée une clé Ed25519 au format OpenSSH. Refuse d'écraser un fichier.
#[uniffi::export]
pub fn generate_key(path: String, comment: String, passphrase: Option<String>) -> Result<KeyInfo, SshError> {
    let path = expand_home(&path);
    let public_path = format!("{path}.pub");
    if Path::new(&path).exists() || Path::new(&public_path).exists() {
        return Err(SshError::other(format!("{path} existe déjà")));
    }
    let failed = |e: russh::keys::ssh_key::Error| SshError::other(format!("création de la clé : {e}"));
    let mut rng = russh::keys::key::safe_rng();
    let mut key = PrivateKey::random(&mut rng, Algorithm::Ed25519).map_err(failed)?;
    key.set_comment(comment);
    let public = key.public_key().to_openssh().map_err(failed)?;
    if let Some(passphrase) = passphrase.filter(|p| !p.is_empty()) {
        key = key.encrypt(&mut rng, passphrase).map_err(failed)?;
    }
    let pem = key.to_openssh(LineEnding::LF).map_err(failed)?;
    if let Some(dir) = Path::new(&path).parent() {
        std::fs::create_dir_all(dir)?;
    }
    let create = |path: &str, mode: u32| {
        std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(mode)
            .open(path)
    };
    create(&path, 0o600)?.write_all(pem.as_bytes())?;
    create(&public_path, 0o644)?.write_all(format!("{public}\n").as_bytes())?;
    info(&path).ok_or_else(|| SshError::other("clé créée mais illisible"))
}

#[uniffi::export]
impl Connection {
    /// Ajoute une clé publique à `~/.ssh/authorized_keys`, comme `ssh-copy-id`.
    /// Renvoie faux si la clé y était déjà.
    pub async fn install_public_key(self: Arc<Self>, public_key: String) -> Result<bool, SshError> {
        let line = public_key.trim().to_string();
        if line.is_empty() || line.contains('\n') {
            return Err(SshError::other("clé publique invalide"));
        }
        let quoted = format!("'{}'", line.replace('\'', r"'\''"));
        // Le blob en base64 identifie la clé : le commentaire peut changer.
        let blob = line.split(' ').nth(1).unwrap_or_default().to_string();
        if blob.is_empty() || !blob.bytes().all(|b| b.is_ascii_alphanumeric() || b"+/=".contains(&b)) {
            return Err(SshError::other("clé publique invalide"));
        }
        let script = format!(
            "umask 077; mkdir -p ~/.ssh && f=~/.ssh/authorized_keys && touch \"$f\" && \
             if grep -qF '{blob}' \"$f\"; then echo present; else \
             if [ -s \"$f\" ] && [ -n \"$(tail -c1 \"$f\")\" ]; then echo >> \"$f\"; fi; \
             printf '%s\\n' {quoted} >> \"$f\" && echo added; fi"
        );
        let out = on_rt({
            let me = self.clone();
            async move { me.exec(script, 20).await }
        })
        .await?;
        match (out.exit_code, out.stdout.trim()) {
            (Some(0), "added") => Ok(true),
            (Some(0), "present") => Ok(false),
            _ => Err(SshError::other(format!(
                "le serveur a refusé la clé : {}",
                out.stderr.trim()
            ))),
        }
    }
}
