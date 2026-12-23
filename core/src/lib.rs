//! Moteur SSH d'Ayah.
//!
//! L'app Swift pilote ce moteur avec UniFFI (connexion, SFTP, tunnels).
//! Les octets du terminal passent par les fonctions C de `shell.rs`.

uniffi::setup_scaffolding!();

mod conn;
mod error;
mod forward;
mod hostkeys;
mod keys;
mod sftp;
mod shell;
mod sshconfig;
mod sync;
mod tmux;

pub use conn::*;
pub use error::*;
pub use forward::*;
pub use hostkeys::*;
pub use keys::*;
pub use sftp::*;
pub use shell::*;
pub use sshconfig::*;
pub use sync::*;
pub use tmux::PersistentShell;

use std::future::Future;
use std::sync::OnceLock;
use tokio::runtime::Runtime;

pub(crate) fn runtime() -> &'static Runtime {
    static RT: OnceLock<Runtime> = OnceLock::new();
    RT.get_or_init(|| {
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(4)
            .thread_name("ayah-ssh")
            .enable_all()
            .build()
            .expect("tokio runtime")
    })
}

/// Exécute `fut` sur notre runtime Tokio, quel que soit le thread qui attend.
/// Swift attend le résultat depuis ses propres threads, sans runtime Tokio.
pub(crate) async fn on_rt<T, F>(fut: F) -> Result<T, SshError>
where
    F: Future<Output = Result<T, SshError>> + Send + 'static,
    T: Send + 'static,
{
    match runtime().spawn(fut).await {
        Ok(result) => result,
        Err(e) => Err(SshError::other(format!("tâche interrompue : {e}"))),
    }
}
