//! Import de `~/.ssh/config`.
//!
//! On lit seulement les noms d'hôtes. `ssh -G` calcule ensuite les réglages :
//! OpenSSH applique lui-même `Include`, `Match` et ses valeurs par défaut.

use crate::conn::expand_home;
use crate::forward::{ForwardKind, ForwardSpec};
use crate::{SshError, on_rt};
use std::path::{Path, PathBuf};
use tokio::process::Command;

#[derive(Debug, Clone, uniffi::Record)]
pub struct ImportedHost {
    pub alias: String,
    pub host: String,
    pub port: u16,
    pub user: String,
    pub key_paths: Vec<String>,
    pub identities_only: bool,
    pub agent_socket: Option<String>,
    pub forward_agent: bool,
    /// Alias ou `user@host:port`, du premier rebond au dernier.
    pub jumps: Vec<String>,
    pub proxy_command: Option<String>,
    pub forwards: Vec<ForwardSpec>,
}

/// `path` : `None` = `~/.ssh/config`.
#[uniffi::export]
pub async fn import_ssh_config(path: Option<String>) -> Result<Vec<ImportedHost>, SshError> {
    on_rt(async move {
        let file = PathBuf::from(path.clone().unwrap_or_else(|| expand_home("~/.ssh/config")));
        let mut aliases = Vec::new();
        collect_aliases(&file, 0, &mut aliases);
        let mut hosts = Vec::new();
        for alias in aliases {
            let mut command = Command::new("/usr/bin/ssh");
            if let Some(path) = &path {
                command.arg("-F").arg(path);
            }
            let out = command.arg("-G").arg("--").arg(&alias).output().await?;
            if out.status.success() {
                hosts.push(parse_resolved(alias, &String::from_utf8_lossy(&out.stdout)));
            }
        }
        Ok(hosts)
    })
    .await
}

fn collect_aliases(file: &Path, depth: u8, out: &mut Vec<String>) {
    let Ok(text) = std::fs::read_to_string(file) else {
        return;
    };
    for line in text.lines() {
        let line = line.trim();
        let Some((key, value)) = line.split_once(|c: char| c.is_whitespace() || c == '=') else {
            continue;
        };
        let words = value
            .trim_start_matches(|c: char| c.is_whitespace() || c == '=')
            .split_whitespace()
            .map(|w| w.trim_matches('"'));
        match key.to_ascii_lowercase().as_str() {
            "host" => {
                for word in words.take_while(|w| !w.starts_with('#')) {
                    let pattern = word.contains(['*', '?', '!']) || word.starts_with('-');
                    if !pattern && !out.iter().any(|a| a == word) {
                        out.push(word.to_string());
                    }
                }
            }
            "include" if depth < 16 => {
                for word in words {
                    for path in expand_include(word) {
                        collect_aliases(&path, depth + 1, out);
                    }
                }
            }
            _ => {}
        }
    }
}

/// Gère `*` et `?` dans le dernier élément du chemin, la forme courante (`config.d/*`).
fn expand_include(word: &str) -> Vec<PathBuf> {
    let mut path = PathBuf::from(expand_home(word));
    if path.is_relative() {
        path = PathBuf::from(expand_home("~/.ssh/")).join(path);
    }
    let name = path
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_default();
    if !name.contains(['*', '?']) {
        return vec![path];
    }
    let mut found: Vec<PathBuf> = std::fs::read_dir(path.parent().unwrap_or(Path::new("/")))
        .into_iter()
        .flatten()
        .flatten()
        .filter(|e| {
            let file = e.file_name().to_string_lossy().into_owned();
            !file.starts_with('.') && glob(name.as_bytes(), file.as_bytes())
        })
        .map(|e| e.path())
        .collect();
    found.sort();
    found
}

fn glob(pattern: &[u8], text: &[u8]) -> bool {
    match (pattern.first(), text.first()) {
        (None, None) => true,
        (Some(b'*'), _) => {
            glob(&pattern[1..], text) || (!text.is_empty() && glob(pattern, &text[1..]))
        }
        (Some(b'?'), Some(_)) => glob(&pattern[1..], &text[1..]),
        (Some(a), Some(b)) if a == b => glob(&pattern[1..], &text[1..]),
        _ => false,
    }
}

fn parse_resolved(alias: String, text: &str) -> ImportedHost {
    let mut host = ImportedHost {
        host: alias.clone(),
        alias,
        port: 22,
        user: String::new(),
        key_paths: Vec::new(),
        identities_only: false,
        agent_socket: None,
        forward_agent: false,
        jumps: Vec::new(),
        proxy_command: None,
        forwards: Vec::new(),
    };
    for line in text.lines() {
        let Some((key, value)) = line.split_once(' ') else {
            continue;
        };
        match key {
            "hostname" => host.host = value.into(),
            "port" => host.port = value.parse().unwrap_or(22),
            "user" => host.user = value.into(),
            // `ssh -G` liste aussi les clés par défaut, présentes ou non.
            "identityfile" => {
                let path = expand_home(value);
                if Path::new(&path).is_file() {
                    host.key_paths.push(path);
                }
            }
            "identitiesonly" => host.identities_only = value == "yes",
            "identityagent" if value != "none" && value != "SSH_AUTH_SOCK" => {
                host.agent_socket = Some(expand_home(value));
            }
            "forwardagent" => host.forward_agent = value == "yes",
            "proxyjump" if value != "none" => {
                host.jumps = value.split(',').map(|j| j.trim().to_string()).collect();
            }
            "proxycommand" if value != "none" => host.proxy_command = Some(value.into()),
            "localforward" => host.forwards.extend(parse_forward(ForwardKind::Local, value)),
            "remoteforward" => host.forwards.extend(parse_forward(ForwardKind::Remote, value)),
            "dynamicforward" => host.forwards.extend(parse_forward(ForwardKind::Socks, value)),
            _ => {}
        }
    }
    host
}

fn parse_forward(kind: ForwardKind, value: &str) -> Option<ForwardSpec> {
    let mut parts = value.split_whitespace();
    let (bind_host, bind_port) = parse_endpoint(parts.next()?)?;
    let (target_host, target_port) = match parts.next() {
        Some(target) => parse_endpoint(target)?,
        None if kind == ForwardKind::Socks => (String::new(), 0),
        None => return None,
    };
    Some(ForwardSpec {
        kind,
        bind_host,
        bind_port,
        target_host,
        target_port,
    })
}

/// `8080`, `hôte:8080` ou `[::1]:8080`.
fn parse_endpoint(text: &str) -> Option<(String, u16)> {
    let (host, port) = match text.rsplit_once(':') {
        Some((host, port)) => (host.trim_matches(['[', ']']), port),
        None => ("127.0.0.1", text),
    };
    let host = match host {
        "" | "localhost" => "127.0.0.1",
        "*" => "0.0.0.0",
        h => h,
    };
    Some((host.to_string(), port.parse().ok()?))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_forwards_as_printed_by_ssh_g() {
        let h = parse_resolved(
            "db".into(),
            "hostname 10.0.0.5\nport 2222\nuser root\nlocalforward 5432 [localhost]:5432\n\
             localforward [127.0.0.1]:8080 [::1]:80\ndynamicforward 1080\nproxyjump a,b@c:23\n",
        );
        assert_eq!((h.host.as_str(), h.port), ("10.0.0.5", 2222));
        assert_eq!(h.jumps, ["a", "b@c:23"]);
        let f: Vec<_> = h.forwards.iter().map(|f| (f.bind_port, f.target_host.as_str(), f.target_port)).collect();
        assert_eq!(f, [(5432, "127.0.0.1", 5432), (8080, "::1", 80), (1080, "", 0)]);
    }

    #[test]
    fn glob_matches_like_a_shell() {
        assert!(glob(b"*.conf", b"a.conf") && glob(b"*", b"x") && glob(b"a?c", b"abc"));
        assert!(!glob(b"*.conf", b"a.con"));
    }
}
