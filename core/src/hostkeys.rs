//! Vérification des clés de serveur avec `known_hosts`.

use crate::SshError;
use russh::keys::known_hosts::{known_host_keys_path, learn_known_hosts_path};
use russh::keys::{Algorithm, Certificate, HashAlg, PublicKey};
use std::path::{Path, PathBuf};
use std::time::SystemTime;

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

pub(crate) fn is_revoked(path: &Path, key: &PublicKey) -> bool {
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

/// Compare un nom à un motif OpenSSH : `*` et `?`, sans tenir compte de la casse.
pub(crate) fn glob(pattern: &str, name: &str) -> bool {
    glob_exact(&pattern.to_lowercase(), &name.to_lowercase())
}

/// Même règle, casse comprise. Reste rapide avec plusieurs `*`.
pub(crate) fn glob_exact(pattern: &str, name: &str) -> bool {
    let (p, n): (Vec<char>, Vec<char>) = (pattern.chars().collect(), name.chars().collect());
    let (mut i, mut j, mut star) = (0, 0, None);
    while j < n.len() {
        if i < p.len() && p[i] == '*' {
            star = Some((i, j));
            i += 1;
        } else if i < p.len() && (p[i] == '?' || p[i] == n[j]) {
            (i, j) = (i + 1, j + 1);
        } else if let Some((at, from)) = star {
            // Le dernier `*` avale un caractère de plus.
            star = Some((at, from + 1));
            (i, j) = (at + 1, from + 1);
        } else {
            return false;
        }
    }
    p[i..].iter().all(|c| *c == '*')
}

/// Liste de motifs séparés par des virgules. `!motif` exclut le nom.
fn matches_list(list: &str, name: &str) -> bool {
    let mut found = false;
    for pattern in list.split(',') {
        match pattern.strip_prefix('!') {
            Some(excluded) if glob(excluded, name) => return false,
            None if glob(pattern, name) => found = true,
            _ => {}
        }
    }
    found
}

/// Autorités (`@cert-authority`) auxquelles l'utilisateur fait confiance pour cet hôte.
pub(crate) fn authorities(path: &Path, host: &str, port: u16) -> Vec<PublicKey> {
    let text = std::fs::read_to_string(path).unwrap_or_default();
    let with_port = format!("[{host}]:{port}");
    text.lines()
        .filter_map(|line| {
            let mut words = line.split_whitespace();
            if words.next() != Some("@cert-authority") {
                return None;
            }
            let (hosts, algorithm, blob) = (words.next()?, words.next()?, words.next()?);
            // Comme OpenSSH, un motif sans port vaut pour tous les ports.
            if !matches_list(hosts, host) && !matches_list(hosts, &with_port) {
                return None;
            }
            PublicKey::from_openssh(&format!("{algorithm} {blob}")).ok()
        })
        .collect()
}

/// Vérifie qu'une autorité de confiance a signé ce certificat pour cet hôte.
/// L'erreur donne la raison du refus.
pub(crate) fn check_certificate(path: &Path, host: &str, port: u16, cert: &Certificate) -> Result<(), String> {
    let trusted = authorities(path, host, port);
    let authority = PublicKey::new(cert.signature_key().clone(), "");
    if !trusted.iter().any(|k| k.key_data() == authority.key_data()) {
        return Err("une autorité inconnue l'a signé".into());
    }
    if !cert.cert_type().is_host() {
        return Err("ce n'est pas un certificat de serveur".into());
    }
    let now = SystemTime::now().duration_since(SystemTime::UNIX_EPOCH).map_or(0, |d| d.as_secs());
    if now >= cert.valid_before() {
        return Err("il a expiré".into());
    }
    if now < cert.valid_after() {
        return Err("il n'est pas encore valable".into());
    }
    // Sans nom, le certificat vaudrait pour tous les serveurs : on le refuse.
    if !cert.valid_principals().iter().any(|p| glob(p, host)) {
        return Err(format!("il ne nomme pas {host}"));
    }
    if !cert.critical_options().is_empty() {
        return Err("il contient une option inconnue".into());
    }
    cert.validate_at(now, &[authority.fingerprint(HashAlg::Sha256)])
        .map_err(|_| "sa signature est fausse".into())
}

/// Autorité enregistrée dans `known_hosts`.
#[derive(Debug, Clone, uniffi::Record)]
pub struct HostAuthority {
    pub hosts: String,
    pub algorithm: String,
    pub fingerprint: String,
    pub line: u32,
}

#[uniffi::export]
pub fn list_host_authorities(known_hosts_path: Option<String>) -> Vec<HostAuthority> {
    let path = known_hosts_path.map_or_else(default_path, PathBuf::from);
    let text = std::fs::read_to_string(path).unwrap_or_default();
    text.lines()
        .enumerate()
        .filter_map(|(index, line)| {
            let words: Vec<&str> = line.split_whitespace().collect();
            if words.first() != Some(&"@cert-authority") || words.len() < 4 {
                return None;
            }
            let key = PublicKey::from_openssh(&format!("{} {}", words[2], words[3])).ok()?;
            Some(HostAuthority {
                hosts: words[1].into(),
                algorithm: key.algorithm().to_string(),
                fingerprint: fingerprint(&key),
                line: index as u32 + 1,
            })
        })
        .collect()
}

/// Ajoute une autorité à la fin de `known_hosts`.
#[uniffi::export]
pub fn add_host_authority(hosts: String, public_key: String, known_hosts_path: Option<String>) -> Result<(), SshError> {
    use std::io::Write;
    use std::os::unix::fs::OpenOptionsExt;
    let hosts: Vec<&str> = hosts.split([',', ' ']).map(str::trim).filter(|h| !h.is_empty()).collect();
    if hosts.is_empty() || hosts.iter().any(|h| h.starts_with(['@', '#', '|']) || h.contains(char::is_whitespace)) {
        return Err(SshError::other("indiquez les serveurs concernés, par exemple *.exemple.com"));
    }
    let key = PublicKey::from_openssh(public_key.trim()).map_err(|_| SshError::other("cette clé publique est illisible"))?;
    let key = PublicKey::new(key.key_data().clone(), "");
    let line = key.to_openssh().map_err(|e| SshError::other(e.to_string()))?;
    let path = known_hosts_path.map_or_else(default_path, PathBuf::from);
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir)?;
    }
    let old = std::fs::read(&path).unwrap_or_default();
    let separator = if old.is_empty() || old.ends_with(b"\n") { "" } else { "\n" };
    let mut file = std::fs::OpenOptions::new().create(true).append(true).mode(0o600).open(&path)?;
    file.write_all(format!("{separator}@cert-authority {} {}\n", hosts.join(","), line.trim()).as_bytes())?;
    Ok(())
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

#[cfg(test)]
mod tests {
    use super::{glob, matches_list};

    #[test]
    fn patterns_follow_openssh() {
        assert!(glob("*.exemple.com", "Web.exemple.com"));
        assert!(glob("10.0.0.?", "10.0.0.4") && glob("*", "x") && glob("a*b*c", "a1b2b3c"));
        assert!(!glob("*.exemple.com", "exemple.com") && !glob("10.0.0.?", "10.0.0.42") && !glob("a*b", "abc"));
        assert!(matches_list("*.exemple.com,!db.exemple.com", "web.exemple.com"));
        assert!(!matches_list("*.exemple.com,!db.exemple.com", "db.exemple.com"));
    }
}
