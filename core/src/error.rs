#[derive(Debug, Clone, thiserror::Error, uniffi::Error)]
pub enum SshError {
    #[error("{host} est injoignable : {message}")]
    Unreachable { host: String, message: String },
    #[error("La clé de {host} a changé (known_hosts, ligne {line}). Empreinte reçue : {fingerprint}")]
    HostKeyChanged {
        host: String,
        port: u16,
        line: u32,
        fingerprint: String,
    },
    #[error("Clé du serveur {host} refusée")]
    HostKeyRejected { host: String },
    #[error("{host} a refusé l'authentification de {user}. Méthodes proposées : {methods}")]
    AuthFailed {
        host: String,
        user: String,
        methods: String,
    },
    #[error("Connexion annulée")]
    Cancelled,
    #[error("Connexion fermée")]
    Closed,
    #[error("{message}")]
    Other { message: String },
}

impl SshError {
    pub fn other(message: impl Into<String>) -> Self {
        SshError::Other {
            message: message.into(),
        }
    }
}

impl From<russh::Error> for SshError {
    fn from(e: russh::Error) -> Self {
        match e {
            russh::Error::Disconnect | russh::Error::SendError | russh::Error::HUP => {
                SshError::Closed
            }
            e => SshError::other(e.to_string()),
        }
    }
}

impl From<russh_sftp::client::error::Error> for SshError {
    fn from(e: russh_sftp::client::error::Error) -> Self {
        SshError::other(e.to_string())
    }
}

impl From<std::io::Error> for SshError {
    fn from(e: std::io::Error) -> Self {
        SshError::other(e.to_string())
    }
}
