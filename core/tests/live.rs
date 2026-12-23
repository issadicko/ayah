//! Tests contre le vrai sshd de macOS, lancé sur un port libre sans droits root.

use ayah_core::*;
use std::ffi::c_void;
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::{Arc, Mutex, mpsc};
use std::time::{Duration, Instant};
use tempfile::TempDir;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

struct Sshd {
    dir: TempDir,
    port: u16,
    child: Child,
}

impl Drop for Sshd {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn keygen(path: &Path, passphrase: &str) {
    let ok = Command::new("/usr/bin/ssh-keygen")
        .args(["-q", "-t", "ed25519", "-N", passphrase, "-f"])
        .arg(path)
        .status()
        .unwrap()
        .success();
    assert!(ok);
}

fn free_port() -> u16 {
    TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port()
}

impl Sshd {
    fn start() -> Sshd {
        let dir = tempfile::Builder::new().prefix("ayah").tempdir_in("/private/tmp").unwrap();
        let p = dir.path();
        keygen(&p.join("host"), "");
        keygen(&p.join("user"), "");
        keygen(&p.join("locked"), "sésame");
        std::fs::create_dir(p.join("home")).unwrap();
        let keys: String = ["user.pub", "locked.pub"]
            .iter()
            .map(|k| std::fs::read_to_string(p.join(k)).unwrap())
            .collect();
        std::fs::write(p.join("authorized"), keys).unwrap();
        let port = free_port();
        let d = p.display();
        std::fs::write(
            p.join("sshd_config"),
            format!(
                "Port {port}\nListenAddress 127.0.0.1\nHostKey {d}/host\nAuthorizedKeysFile {d}/authorized\n\
                 PidFile none\nStrictModes no\nUsePAM no\nPasswordAuthentication no\n\
                 KbdInteractiveAuthentication no\nAcceptEnv LANG COLORTERM\n\
                 SetEnv HOME={d}/home\nSubsystem sftp /usr/libexec/sftp-server\n"
            ),
        )
        .unwrap();
        let child = Command::new("/usr/sbin/sshd")
            .args(["-D", "-e", "-f"])
            .arg(p.join("sshd_config"))
            .stderr(Stdio::from(std::fs::File::create(p.join("log")).unwrap()))
            .spawn()
            .unwrap();
        let sshd = Sshd { dir, port, child };
        let start = Instant::now();
        while TcpStream::connect(("127.0.0.1", port)).is_err() {
            assert!(start.elapsed() < Duration::from_secs(5), "{}", sshd.log());
            std::thread::sleep(Duration::from_millis(20));
        }
        sshd
    }

    fn path(&self, name: &str) -> PathBuf {
        self.dir.path().join(name)
    }
    fn str(&self, name: &str) -> String {
        self.path(name).to_string_lossy().into_owned()
    }
    fn log(&self) -> String {
        std::fs::read_to_string(self.path("log")).unwrap_or_default()
    }

    fn spec(&self) -> HostSpec {
        HostSpec {
            host: "127.0.0.1".into(),
            port: self.port,
            user: std::env::var("USER").unwrap(),
            app_keys: vec![],
            key_paths: vec![self.str("user")],
            password: None,
            use_agent: false,
            agent_socket: Some("/nonexistent".into()),
            forward_agent: false,
            proxy_command: None,
        }
    }

    fn options(&self) -> ConnectOptions {
        ConnectOptions {
            keepalive_secs: 5,
            known_hosts_path: Some(self.str("known_hosts")),
        }
    }

    async fn connect(&self) -> Arc<Connection> {
        self.try_connect(vec![self.spec()], Asker::yes()).await.unwrap_or_else(|e| panic!("{e}\n{}", self.log()))
    }

    async fn try_connect(&self, chain: Vec<HostSpec>, asker: Arc<Asker>) -> Result<Arc<Connection>, SshError> {
        connect(chain, self.options(), asker).await
    }
}

#[derive(Default)]
struct Asker {
    accept: bool,
    answers: Mutex<Vec<&'static str>>,
    keys: Mutex<Vec<HostKeyInfo>>,
    prompts: Mutex<Vec<AuthPrompt>>,
    lost: Mutex<Vec<String>>,
    /// Clé P-256 logicielle, à la place de la Secure Enclave.
    signer: Option<p256::ecdsa::SigningKey>,
}

impl Asker {
    fn yes() -> Arc<Asker> {
        Arc::new(Asker { accept: true, ..Default::default() })
    }
    fn answering(answers: &[&'static str]) -> Arc<Asker> {
        let answers = Mutex::new(answers.iter().rev().copied().collect());
        Arc::new(Asker { accept: true, answers, ..Default::default() })
    }
}

#[async_trait::async_trait]
impl ConnectionDelegate for Asker {
    async fn confirm_host_key(&self, info: HostKeyInfo) -> bool {
        self.keys.lock().unwrap().push(info);
        self.accept
    }
    async fn prompt(&self, prompt: AuthPrompt) -> Option<Vec<String>> {
        self.prompts.lock().unwrap().push(prompt);
        self.answers.lock().unwrap().pop().map(|a| vec![a.to_string()])
    }
    async fn sign(&self, key_id: String, data: Vec<u8>) -> Option<Vec<u8>> {
        use p256::ecdsa::signature::Signer;
        assert_eq!(key_id, "puce");
        let signature: p256::ecdsa::Signature = self.signer.as_ref()?.sign(&data);
        Some(signature.to_bytes().to_vec())
    }
    fn progress(&self, _: String) {}
    fn disconnected(&self, reason: String) {
        self.lost.lock().unwrap().push(reason);
    }
}

// ---- Clé du serveur ----

#[tokio::test]
async fn host_key_is_asked_once_then_a_changed_key_is_blocked() {
    let sshd = Sshd::start();
    let first = Asker::yes();
    sshd.try_connect(vec![sshd.spec()], first.clone()).await.unwrap();
    assert_eq!(first.keys.lock().unwrap().len(), 1);

    let second = Asker::yes();
    sshd.try_connect(vec![sshd.spec()], second.clone()).await.unwrap();
    assert!(second.keys.lock().unwrap().is_empty(), "clé déjà connue");

    // On remplace la clé enregistrée par une autre : attaque ou serveur réinstallé.
    let other = std::fs::read_to_string(sshd.path("user.pub")).unwrap();
    let blob = other.split(' ').take(2).collect::<Vec<_>>().join(" ");
    std::fs::write(sshd.path("known_hosts"), format!("[127.0.0.1]:{} {blob}\n", sshd.port)).unwrap();
    let third = Asker::yes();
    let err = sshd.try_connect(vec![sshd.spec()], third.clone()).await.err().unwrap();
    assert!(matches!(err, SshError::HostKeyChanged { line: 1, .. }), "{err}");
    assert!(third.keys.lock().unwrap().is_empty(), "aucune question : on bloque");
}

#[tokio::test]
async fn refused_host_key_is_not_recorded() {
    let sshd = Sshd::start();
    let err = sshd.try_connect(vec![sshd.spec()], Arc::new(Asker::default())).await.err().unwrap();
    assert!(matches!(err, SshError::HostKeyRejected { .. }), "{err}");
    assert!(!sshd.path("known_hosts").exists());
}

#[tokio::test]
async fn revoked_host_key_is_blocked() {
    let sshd = Sshd::start();
    let host = std::fs::read_to_string(sshd.path("host.pub")).unwrap();
    std::fs::write(sshd.path("known_hosts"), format!("@revoked * {host}")).unwrap();
    let err = sshd.try_connect(vec![sshd.spec()], Asker::yes()).await.err().unwrap();
    assert!(err.to_string().contains("révoquée"), "{err}");
}

// ---- Authentification ----

#[tokio::test]
async fn encrypted_key_asks_again_after_a_wrong_passphrase() {
    let sshd = Sshd::start();
    let mut spec = sshd.spec();
    spec.key_paths = vec![sshd.str("locked")];
    let asker = Asker::answering(&["faux", "sésame"]);
    sshd.try_connect(vec![spec], asker.clone()).await.unwrap();
    let prompts = asker.prompts.lock().unwrap();
    assert_eq!(prompts.iter().map(|p| p.retry).collect::<Vec<_>>(), [false, true]);
    assert_eq!(prompts[0].kind, PromptKind::Passphrase);
}

#[tokio::test]
async fn agent_signs_for_a_locked_key_without_asking() {
    let sshd = Sshd::start();
    let sock = sshd.str("agent.sock");
    let mut agent = Command::new("/usr/bin/ssh-agent").args(["-D", "-a", &sock]).stdout(Stdio::null()).spawn().unwrap();
    while !Path::new(&sock).exists() {
        std::thread::sleep(Duration::from_millis(10));
    }
    // Copie sans phrase secrète, pour la charger sans terminal.
    std::fs::copy(sshd.path("locked"), sshd.path("open")).unwrap();
    assert!(Command::new("/usr/bin/ssh-keygen").args(["-q", "-p", "-P", "sésame", "-N", "", "-f"]).arg(sshd.path("open")).stdout(Stdio::null()).status().unwrap().success());
    assert!(Command::new("/usr/bin/ssh-add").arg("-q").arg(sshd.path("open")).env("SSH_AUTH_SOCK", &sock).status().unwrap().success());

    let mut by_path = sshd.spec();
    by_path.key_paths = vec![sshd.str("locked")];
    by_path.agent_socket = Some(sock.clone());
    let asker = Asker::yes();
    let first = sshd.try_connect(vec![by_path], asker.clone()).await;

    let mut by_agent = sshd.spec();
    by_agent.key_paths = vec![];
    by_agent.use_agent = true;
    by_agent.agent_socket = Some(sock);
    let second = sshd.try_connect(vec![by_agent], Asker::yes()).await;
    let _ = agent.kill();
    let _ = agent.wait();
    first.unwrap();
    second.unwrap();
    assert!(asker.prompts.lock().unwrap().is_empty());
}

#[tokio::test]
async fn failures_are_explained() {
    let sshd = Sshd::start();
    let mut spec = sshd.spec();
    spec.key_paths = vec![];
    let err = sshd.try_connect(vec![spec], Asker::yes()).await.err().unwrap();
    assert!(matches!(&err, SshError::AuthFailed { methods, .. } if methods == "publickey"), "{err}");

    let mut spec = sshd.spec();
    spec.port = free_port();
    let err = sshd.try_connect(vec![spec], Asker::yes()).await.err().unwrap();
    assert!(matches!(err, SshError::Unreachable { .. }), "{err}");
}

/// Serveur minimal pour les méthodes que sshd refuse sans root.
mod fake {
    use russh::server::{Auth, Config, Handler, Response, run_stream};
    use russh::{MethodKind, MethodSet};
    use std::sync::Arc;

    pub struct Fake;
    impl Handler for Fake {
        type Error = russh::Error;
        async fn auth_password(&mut self, _: &str, password: &str) -> Result<Auth, Self::Error> {
            Ok(if password == "bon" {
                Auth::Accept
            } else {
                // Comme sshd : un mot de passe refusé n'interdit pas d'en essayer un autre.
                Auth::Reject { proceed_with_methods: Some(MethodSet::from(&[MethodKind::Password][..])), partial_success: false }
            })
        }
        async fn auth_keyboard_interactive<'a>(&'a mut self, _: &str, _: &str, response: Option<Response<'a>>) -> Result<Auth, Self::Error> {
            let Some(mut response) = response else {
                return Ok(Auth::Partial {
                    name: "2FA".into(),
                    instructions: "Code à 6 chiffres".into(),
                    prompts: vec![("Code: ".into(), true)].into(),
                });
            };
            Ok(if response.next().as_deref() == Some(b"123456") { Auth::Accept } else { Auth::reject() })
        }
    }

    pub async fn serve(methods: &'static [MethodKind]) -> u16 {
        let mut config = Config::default();
        config.methods = MethodSet::from(methods);
        config.auth_rejection_time = std::time::Duration::from_millis(5);
        config.auth_rejection_time_initial = Some(std::time::Duration::ZERO);
        config.keys = vec![
            russh::keys::PrivateKey::random(&mut russh::keys::key::safe_rng(), russh::keys::Algorithm::Ed25519).unwrap(),
        ];
        let config = Arc::new(config);
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        tokio::spawn(async move {
            while let Ok((tcp, _)) = listener.accept().await {
                let config = config.clone();
                tokio::spawn(async move {
                    if let Ok(session) = run_stream(config, tcp, Fake).await {
                        let _ = session.await;
                    }
                });
            }
        });
        port
    }
}

async fn fake_connect(methods: &'static [russh::MethodKind], saved: Option<&str>, asker: Arc<Asker>) -> Result<Arc<Connection>, SshError> {
    let dir = tempfile::tempdir().unwrap();
    let spec = HostSpec {
        app_keys: vec![],
        host: "127.0.0.1".into(),
        port: fake::serve(methods).await,
        user: "moi".into(),
        key_paths: vec![],
        password: saved.map(Into::into),
        use_agent: false,
        agent_socket: Some("/nonexistent".into()),
        forward_agent: false,
        proxy_command: None,
    };
    let options = ConnectOptions {
        keepalive_secs: 0,
        known_hosts_path: Some(dir.path().join("kh").to_string_lossy().into_owned()),
    };
    connect(vec![spec], options, asker).await
}

#[tokio::test]
async fn password_saved_wrong_then_typed() {
    use russh::MethodKind::Password;
    let asker = Asker::yes();
    fake_connect(&[Password], Some("bon"), asker.clone()).await.unwrap();
    assert!(asker.prompts.lock().unwrap().is_empty());

    let asker = Asker::answering(&["bon"]);
    fake_connect(&[Password], Some("périmé"), asker.clone()).await.unwrap();
    assert!(asker.prompts.lock().unwrap()[0].retry);

    let err = fake_connect(&[Password], None, Asker::yes()).await.err().unwrap();
    assert!(matches!(err, SshError::Cancelled), "{err}");
}

#[tokio::test]
async fn two_factor_code_shows_the_server_question() {
    let asker = Asker::answering(&["000000", "123456"]);
    fake_connect(&[russh::MethodKind::KeyboardInteractive], None, asker.clone()).await.unwrap();
    let prompts = asker.prompts.lock().unwrap();
    assert_eq!(prompts.len(), 2);
    assert_eq!((prompts[0].kind, prompts[0].instructions.as_str()), (PromptKind::Challenge, "Code à 6 chiffres"));
    assert!(prompts[1].retry);
}

// ---- Rebond, commande, coupure ----

#[tokio::test]
async fn jump_host_and_proxy_command() {
    let sshd = Sshd::start();
    let jumped = sshd.try_connect(vec![sshd.spec(), sshd.spec()], Asker::yes()).await.unwrap();
    assert_eq!(jumped.exec("echo ok".into(), 5).await.unwrap().stdout, "ok\n");

    let mut spec = sshd.spec();
    spec.proxy_command = Some("/usr/bin/nc %h %p".into());
    let proxied = sshd.try_connect(vec![spec], Asker::yes()).await.unwrap();
    assert_eq!(proxied.exec("echo ok".into(), 5).await.unwrap().stdout, "ok\n");
}

#[tokio::test]
async fn exec_reports_output_code_and_timeout() {
    let sshd = Sshd::start();
    let c = sshd.connect().await;
    let out = c.clone().exec("echo a; echo b >&2; exit 3".into(), 5).await.unwrap();
    assert_eq!((out.stdout.as_str(), out.stderr.as_str(), out.exit_code), ("a\n", "b\n", Some(3)));
    assert!(c.clone().exec("sleep 5".into(), 1).await.is_err());
    assert!(c.ping().await.unwrap() < 1_000_000);
}

#[tokio::test]
async fn app_learns_that_the_connection_dropped() {
    let sshd = Sshd::start();
    let asker = Asker::yes();
    let c = sshd.try_connect(vec![sshd.spec()], asker.clone()).await.unwrap();
    let pid = c.clone().exec("echo $PPID".into(), 5).await.unwrap().stdout;
    let (rx, _) = open_terminal(&c, "cat").await;
    assert!(Command::new("/bin/kill").args(["-9", pid.trim()]).status().unwrap().success());
    assert_eq!(wait_exit(&rx), -1);
    tokio::time::sleep(Duration::from_millis(200)).await;
    assert_eq!(*asker.lost.lock().unwrap(), ["Connexion perdue"]);

    let asker = Asker::yes();
    let c = sshd.try_connect(vec![sshd.spec()], asker.clone()).await.unwrap();
    c.disconnect().await;
    tokio::time::sleep(Duration::from_millis(200)).await;
    assert_eq!(*asker.lost.lock().unwrap(), ["Connexion fermée"]);
}

// ---- Terminal ----

enum Event {
    Data(Vec<u8>),
    Exit(i32),
}

extern "C" fn on_data(ctx: *mut c_void, data: *const u8, len: usize) {
    let tx = unsafe { &*(ctx as *const mpsc::Sender<Event>) };
    let _ = tx.send(Event::Data(unsafe { std::slice::from_raw_parts(data, len) }.to_vec()));
}
extern "C" fn on_exit(ctx: *mut c_void, code: i32) {
    let tx = unsafe { Box::from_raw(ctx as *mut mpsc::Sender<Event>) };
    let _ = tx.send(Event::Exit(code));
}

async fn open_terminal(c: &Arc<Connection>, command: &str) -> (mpsc::Receiver<Event>, u64) {
    let size = TermSize { cols: 80, rows: 24, width_px: 0, height_px: 0 };
    let id = c.clone().open_shell(size, Some(command.into())).await.unwrap();
    let (tx, rx) = mpsc::channel();
    let ctx = Box::into_raw(Box::new(tx)) as *mut c_void;
    assert!(ayah_shell_attach(id, ctx, on_data, on_exit));
    assert!(!ayah_shell_attach(id, ctx, on_data, on_exit), "un seul branchement");
    (rx, id)
}

fn read_until(rx: &mpsc::Receiver<Event>, needle: &str) -> String {
    let mut text = String::new();
    while !text.contains(needle) {
        match rx.recv_timeout(Duration::from_secs(5)) {
            Ok(Event::Data(d)) => text.push_str(&String::from_utf8_lossy(&d)),
            Ok(Event::Exit(code)) => panic!("fin ({code}) avant {needle:?} : {text:?}"),
            Err(_) => panic!("rien reçu, attendu {needle:?} : {text:?}"),
        }
    }
    text
}

fn wait_exit(rx: &mpsc::Receiver<Event>) -> i32 {
    loop {
        match rx.recv_timeout(Duration::from_secs(5)).expect("pas de fin") {
            Event::Exit(code) => return code,
            Event::Data(_) => {}
        }
    }
}

fn type_text(id: u64, text: &str) {
    assert!(unsafe { ayah_shell_write(id, text.as_ptr(), text.len()) });
}

#[tokio::test]
async fn terminal_types_resizes_and_exits() {
    let sshd = Sshd::start();
    let c = sshd.connect().await;
    let (rx, id) = open_terminal(&c, "stty size; echo $TERM; read x; stty size; exit 7").await;
    let start = read_until(&rx, "xterm-256color");
    assert!(start.contains("24 80"), "{start:?}");
    ayah_shell_resize(id, 132, 50, 0, 0);
    type_text(id, "\n");
    read_until(&rx, "50 132");
    assert_eq!(wait_exit(&rx), 7);
    assert!(!unsafe { ayah_shell_write(id, b"x".as_ptr(), 1) }, "shell fermé");
}

#[tokio::test]
async fn shell_killed_by_a_signal_is_not_a_normal_exit() {
    let sshd = Sshd::start();
    let c = sshd.connect().await;
    let (rx, _) = open_terminal(&c, "kill -9 $$").await;
    assert_eq!(wait_exit(&rx), -1);
}

#[tokio::test]
async fn paused_terminal_stops_the_flood_then_resumes() {
    let sshd = Sshd::start();
    let c = sshd.connect().await;
    let (rx, id) = open_terminal(&c, "read x; head -c 30000000 /dev/zero | tr '\\0' a; echo FIN").await;
    ayah_shell_pause(id, true);
    type_text(id, "\n");
    std::thread::sleep(Duration::from_millis(500));
    let held: usize = rx.try_iter().map(|e| if let Event::Data(d) = e { d.len() } else { 0 }).sum();
    assert!(held < 1_000_000, "{held} octets reçus en pause");
    ayah_shell_pause(id, false);
    let start = Instant::now();
    let mut received = held;
    loop {
        match rx.recv_timeout(Duration::from_secs(5)).expect("débit bloqué") {
            Event::Data(d) => received += d.len(),
            Event::Exit(code) => break assert_eq!(code, 0),
        }
    }
    assert!(received >= 30_000_000, "{received}");
    println!("DÉBIT terminal : {:.0} Mo/s", 30.0 / start.elapsed().as_secs_f64());
}

/// Coût du moteur seul : frappe, SSH local, écho du terminal distant, rappel.
#[tokio::test]
async fn keystroke_echo_latency() {
    let sshd = Sshd::start();
    let c = sshd.connect().await;
    let (rx, id) = open_terminal(&c, "stty raw -echo; echo prêt; cat").await;
    read_until(&rx, "prêt");
    std::thread::sleep(Duration::from_millis(200));
    while rx.try_recv().is_ok() {}
    let mut times: Vec<u128> = (0..300)
        .map(|_| {
            let start = Instant::now();
            type_text(id, "a");
            read_until(&rx, "a");
            start.elapsed().as_micros()
        })
        .collect();
    times.sort();
    println!("LATENCE écho : médiane {} µs, p99 {} µs", times[150], times[297]);
    assert!(times[150] < 5_000, "médiane {} µs", times[150]);
    ayah_shell_close(id);
}

// ---- SFTP ----

struct Watcher(mpsc::Sender<Option<String>>, Mutex<(u64, u64)>);
impl TransferObserver for Watcher {
    fn progress(&self, done: u64, total: u64, _: String) {
        *self.1.lock().unwrap() = (done, total);
    }
    fn finished(&self, error: Option<String>) {
        let _ = self.0.send(error);
    }
}

fn watcher() -> (Arc<Watcher>, mpsc::Receiver<Option<String>>) {
    let (tx, rx) = mpsc::channel();
    (Arc::new(Watcher(tx, Mutex::default())), rx)
}

#[tokio::test]
async fn sftp_round_trip_with_folders_and_links() {
    let sshd = Sshd::start();
    let sftp = sshd.connect().await.open_sftp().await.unwrap();
    let (src, remote, back) = (sshd.path("src"), sshd.path("remote"), sshd.path("back"));
    for d in [&src.join("sub"), &remote, &back] {
        std::fs::create_dir_all(d).unwrap();
    }
    let big: Vec<u8> = (0..20_000_000u32).map(|i| (i.wrapping_mul(2654435761) >> 24) as u8).collect();
    std::fs::write(src.join("gros.bin"), &big).unwrap();
    std::fs::write(src.join("sub/été.txt"), "accents").unwrap();
    std::fs::write(src.join("vide"), "").unwrap();
    std::os::unix::fs::symlink(&src, src.join("boucle")).unwrap();

    let (w, done) = watcher();
    let started = Instant::now();
    let _t = sftp.upload(vec![src.to_string_lossy().into()], remote.to_string_lossy().into(), w.clone());
    assert_eq!(done.recv_timeout(Duration::from_secs(30)).unwrap(), None);
    println!("SFTP envoi : {:.0} Mo/s", 20.0 / started.elapsed().as_secs_f64());
    assert_eq!(*w.1.lock().unwrap(), (20_000_007, 20_000_007));

    let listed = sftp.clone().list(remote.join("src").to_string_lossy().into()).await.unwrap();
    let mut names: Vec<_> = listed.iter().map(|e| (e.name.as_str(), e.is_dir)).collect();
    names.sort();
    assert_eq!(names, [("gros.bin", false), ("sub", true), ("vide", false)]);

    std::os::unix::fs::symlink(&remote, remote.join("src/boucle")).unwrap();
    let (w, done) = watcher();
    let _t = sftp.download(vec![remote.join("src").to_string_lossy().into()], back.to_string_lossy().into(), w);
    assert_eq!(done.recv_timeout(Duration::from_secs(30)).unwrap(), None);
    assert!(std::fs::read(back.join("src/gros.bin")).unwrap() == big);
    assert_eq!(std::fs::read_to_string(back.join("src/sub/été.txt")).unwrap(), "accents");
    assert!(!back.join("src/boucle").exists());

    // Supprimer un dossier ne suit pas ses liens.
    std::os::unix::fs::symlink(&back, remote.join("src/vers-back")).unwrap();
    sftp.clone().remove(remote.join("src").to_string_lossy().into()).await.unwrap();
    assert!(!remote.join("src").exists() && back.join("src/gros.bin").exists());
}

#[tokio::test]
async fn sftp_failed_download_keeps_the_old_file() {
    let sshd = Sshd::start();
    let sftp = sshd.connect().await.open_sftp().await.unwrap();
    let (remote, local) = (sshd.path("r"), sshd.path("l"));
    std::fs::create_dir_all(&remote).unwrap();
    std::fs::create_dir_all(&local).unwrap();
    std::fs::write(remote.join("f"), "neuf").unwrap();
    std::fs::write(local.join("f"), "ancien").unwrap();
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(remote.join("f"), std::fs::Permissions::from_mode(0)).unwrap();
    let (w, done) = watcher();
    let _t = sftp.download(vec![remote.join("f").to_string_lossy().into()], local.to_string_lossy().into(), w);
    assert!(done.recv_timeout(Duration::from_secs(10)).unwrap().is_some());
    assert_eq!(std::fs::read_to_string(local.join("f")).unwrap(), "ancien");
    assert_eq!(std::fs::read_dir(&local).unwrap().count(), 1, "pas de fichier partiel");
}

// ---- Tunnels ----

async fn echo_server() -> u16 {
    let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = l.local_addr().unwrap().port();
    tokio::spawn(async move {
        while let Ok((mut s, _)) = l.accept().await {
            tokio::spawn(async move {
                let (mut r, mut w) = s.split();
                let _ = tokio::io::copy(&mut r, &mut w).await;
            });
        }
    });
    port
}

async fn check_echo(mut s: tokio::net::TcpStream) {
    s.write_all(b"bonjour").await.unwrap();
    let mut buf = [0u8; 7];
    tokio::time::timeout(Duration::from_secs(5), s.read_exact(&mut buf)).await.unwrap().unwrap();
    assert_eq!(&buf, b"bonjour");
}

#[tokio::test]
async fn tunnels_local_remote_and_socks() {
    let sshd = Sshd::start();
    let c = sshd.connect().await;
    let echo = echo_server().await;
    let spec = |kind| ForwardSpec {
        kind,
        bind_host: "127.0.0.1".into(),
        bind_port: 0,
        target_host: "127.0.0.1".into(),
        target_port: echo,
    };
    let dial = |port: u16| tokio::net::TcpStream::connect(("127.0.0.1", port));

    for kind in [ForwardKind::Local, ForwardKind::Remote] {
        let f = c.clone().start_forward(spec(kind)).await.unwrap();
        check_echo(dial(f.port()).await.unwrap()).await;
        assert_eq!((f.stats().bytes_up, f.stats().bytes_down), (7, 7), "{kind:?}");
        f.stop();
        tokio::time::sleep(Duration::from_millis(200)).await;
        assert!(dial(f.port()).await.is_err(), "{kind:?} doit être fermé");
    }

    let f = c.clone().start_forward(spec(ForwardKind::Socks)).await.unwrap();
    let mut s = dial(f.port()).await.unwrap();
    s.write_all(&[5, 1, 0]).await.unwrap();
    let mut two = [0u8; 2];
    s.read_exact(&mut two).await.unwrap();
    let mut req = vec![5, 1, 0, 3, 9];
    req.extend(b"localhost");
    req.extend(echo.to_be_bytes());
    s.write_all(&req).await.unwrap();
    let mut reply = [0u8; 10];
    s.read_exact(&mut reply).await.unwrap();
    assert_eq!(reply[1], 0);
    check_echo(s).await;

    let mut taken = spec(ForwardKind::Local);
    taken.bind_port = f.port();
    let err = c.start_forward(taken).await.err().unwrap();
    assert!(err.to_string().contains("déjà utilisé"), "{err}");
}

// ---- Clés et config ----

#[tokio::test]
async fn generated_key_is_installed_once_and_opens_a_session() {
    let sshd = Sshd::start();
    let c = sshd.connect().await;
    // Garde-fou : ne jamais écrire dans le vrai ~/.ssh pendant les tests.
    let home = c.clone().exec("printf %s \"$HOME\"".into(), 5).await.unwrap().stdout;
    assert_eq!(home, sshd.str("home"));

    let key = generate_key(sshd.str("neuve"), "issa's mac".into(), Some("secret".into())).unwrap();
    assert!(generate_key(sshd.str("neuve"), "x".into(), None).is_err(), "pas d'écrasement");
    assert_eq!(key.comment, "issa's mac");
    let auth = sshd.path("home/.ssh/authorized_keys");
    std::fs::create_dir_all(auth.parent().unwrap()).unwrap();
    std::fs::write(&auth, "ssh-ed25519 AAAA sans-retour").unwrap();
    assert!(c.clone().install_public_key(key.public_key.clone()).await.unwrap());
    assert!(!c.install_public_key(key.public_key.clone()).await.unwrap());
    assert_eq!(std::fs::read_to_string(&auth).unwrap(), format!("ssh-ed25519 AAAA sans-retour\n{}\n", key.public_key));

    std::fs::copy(&auth, sshd.path("authorized")).unwrap();
    let mut spec = sshd.spec();
    spec.key_paths = vec![key.path];
    sshd.try_connect(vec![spec], Asker::answering(&["secret"])).await.unwrap();
}

#[tokio::test]
async fn imports_ssh_config_with_include() {
    let dir = tempfile::tempdir().unwrap();
    let p = dir.path();
    std::fs::create_dir(p.join("d")).unwrap();
    std::fs::write(p.join("k"), "").unwrap();
    std::fs::write(p.join("d/a.conf"), format!("Host web\n  HostName 10.0.0.1\n  IdentityFile {}/k\n", p.display())).unwrap();
    std::fs::write(
        p.join("config"),
        format!("Include {}/d/*.conf\nHost db db2 !x\n  HostName=10.0.0.2\n  ProxyJump web\n  LocalForward 5432 localhost:5432\nHost *\n  User admin\n  Port 2222\n", p.display()),
    )
    .unwrap();
    let hosts = import_ssh_config(Some(p.join("config").to_string_lossy().into())).await.unwrap();
    let names: Vec<_> = hosts.iter().map(|h| h.alias.as_str()).collect();
    assert_eq!(names, ["web", "db", "db2"]);
    assert_eq!((hosts[1].host.as_str(), hosts[1].port, hosts[1].user.as_str()), ("10.0.0.2", 2222, "admin"));
    assert_eq!(hosts[1].jumps, ["web"]);
    assert_eq!(hosts[1].forwards[0].bind_port, 5432);
    assert_eq!(hosts[0].key_paths, [p.join("k").to_string_lossy()]);
}

// ---- Certificats de serveur ----

fn sign_host(sshd: &Sshd, extra: &[&str]) {
    let ok = Command::new("/usr/bin/ssh-keygen")
        .args(["-q", "-s", &sshd.str("ca"), "-I", "labo", "-h"])
        .args(extra)
        .arg(sshd.path("host.pub"))
        .status()
        .unwrap()
        .success();
    assert!(ok);
}

/// Relance sshd avec le certificat `host-cert.pub`.
fn restart_with_certificate(sshd: &mut Sshd) {
    let _ = sshd.child.kill();
    let _ = sshd.child.wait();
    let config = std::fs::read_to_string(sshd.path("sshd_config")).unwrap();
    if !config.contains("HostCertificate") {
        std::fs::write(sshd.path("sshd_config"), format!("HostCertificate {}\n{config}", sshd.str("host-cert.pub"))).unwrap();
    }
    sshd.child = Command::new("/usr/sbin/sshd")
        .args(["-D", "-e", "-f"])
        .arg(sshd.path("sshd_config"))
        .stderr(Stdio::from(std::fs::File::create(sshd.path("log")).unwrap()))
        .spawn()
        .unwrap();
    let start = Instant::now();
    while TcpStream::connect(("127.0.0.1", sshd.port)).is_err() {
        assert!(start.elapsed() < Duration::from_secs(5), "{}", sshd.log());
        std::thread::sleep(Duration::from_millis(20));
    }
}

#[tokio::test]
async fn trusted_authority_replaces_the_question() {
    let mut sshd = Sshd::start();
    keygen(&sshd.path("ca"), "");
    let known = Some(sshd.str("known_hosts"));
    let ca = std::fs::read_to_string(sshd.path("ca.pub")).unwrap();
    add_host_authority("127.0.0.*".into(), ca.clone(), known.clone()).unwrap();
    assert_eq!(list_host_authorities(known.clone())[0].hosts, "127.0.0.*");
    assert!(add_host_authority("".into(), ca.clone(), known.clone()).is_err());
    assert!(add_host_authority("*".into(), "pas une clé".into(), known.clone()).is_err());

    sign_host(&sshd, &["-n", "127.0.0.1", "-V", "-1h:+1h"]);
    restart_with_certificate(&mut sshd);
    let asker = Arc::new(Asker::default());
    sshd.try_connect(vec![sshd.spec()], asker.clone()).await.unwrap();
    assert!(asker.keys.lock().unwrap().is_empty(), "l'autorité suffit");

    // Certificat inutilisable : la question revient, avec la raison.
    for (options, reason) in [
        (["-n", "autre.exemple.com", "-V", "-1h:+1h"].as_slice(), "ne nomme pas"),
        (&["-n", "127.0.0.1", "-V", "-2h:-1h"], "expiré"),
        (&["-V", "-1h:+1h"], "ne nomme pas"),
    ] {
        sign_host(&sshd, options);
        restart_with_certificate(&mut sshd);
        let asker = Arc::new(Asker::default());
        let err = sshd.try_connect(vec![sshd.spec()], asker.clone()).await.err().unwrap();
        assert!(matches!(err, SshError::HostKeyRejected { .. }), "{err}");
        let keys = asker.keys.lock().unwrap();
        let problem = keys[0].certificate_problem.clone().unwrap();
        assert!(problem.contains(reason), "{problem}");
    }

    // Une autorité révoquée bloque, même si une ligne la dit de confiance.
    let text = std::fs::read_to_string(sshd.path("known_hosts")).unwrap();
    std::fs::write(sshd.path("known_hosts"), format!("{text}@revoked * {ca}")).unwrap();
    let err = sshd.try_connect(vec![sshd.spec()], Asker::yes()).await.err().unwrap();
    assert!(err.to_string().contains("révoquée"), "{err}");
}

#[tokio::test]
async fn certificate_from_another_authority_is_not_trusted() {
    let mut sshd = Sshd::start();
    keygen(&sshd.path("ca"), "");
    let other = std::fs::read_to_string(sshd.path("user.pub")).unwrap();
    add_host_authority("*".into(), other, Some(sshd.str("known_hosts"))).unwrap();
    sign_host(&sshd, &["-n", "127.0.0.1"]);
    restart_with_certificate(&mut sshd);
    let asker = Arc::new(Asker::default());
    assert!(sshd.try_connect(vec![sshd.spec()], asker.clone()).await.is_err());
    assert!(asker.keys.lock().unwrap()[0].certificate_problem.as_ref().unwrap().contains("autorité inconnue"));
}

// ---- Clés gardées ailleurs que dans un fichier ----

fn base64(bytes: &[u8]) -> String {
    const T: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::new();
    for c in bytes.chunks(3) {
        let n = (c[0] as u32) << 16 | (*c.get(1).unwrap_or(&0) as u32) << 8 | *c.get(2).unwrap_or(&0) as u32;
        for i in 0..4 {
            out.push(if i <= c.len() { T[(n >> (18 - 6 * i) & 63) as usize] as char } else { '=' });
        }
    }
    out
}

fn wire(parts: &[&[u8]]) -> Vec<u8> {
    parts.iter().flat_map(|p| [&(p.len() as u32).to_be_bytes()[..], p].concat()).collect()
}

fn authorize(sshd: &Sshd, line: &str) {
    let keys = std::fs::read_to_string(sshd.path("authorized")).unwrap();
    std::fs::write(sshd.path("authorized"), format!("{keys}{line}\n")).unwrap();
}

#[tokio::test]
async fn app_key_signs_and_a_refusal_falls_back_to_files() {
    let sshd = Sshd::start();
    // 24 clés : r ou s commence souvent par un bit à 1 ou un octet nul, deux cas à encoder à part.
    let first = p256::ecdsa::SigningKey::from_slice(&[7; 32]).unwrap();
    let point = first.verifying_key().to_sec1_point(false);
    let line = format!("ecdsa-sha2-nistp256 {}", base64(&wire(&[b"ecdsa-sha2-nistp256", b"nistp256", point.as_bytes()])));
    authorize(&sshd, &line);
    let mut spec = sshd.spec();
    spec.key_paths = vec![];
    spec.app_keys = vec![AppKey { id: "puce".into(), public_key: line }];
    for _ in 0..24 {
        let asker = Arc::new(Asker { accept: true, signer: Some(first.clone()), ..Default::default() });
        sshd.try_connect(vec![spec.clone()], asker).await.unwrap_or_else(|e| panic!("{e}\n{}", sshd.log()));
    }
    // Touch ID refusé : la connexion essaie la clé suivante.
    spec.key_paths = vec![sshd.str("user")];
    sshd.try_connect(vec![spec.clone()], Asker::yes()).await.unwrap();
    spec.key_paths = vec![];
    let err = sshd.try_connect(vec![spec], Asker::yes()).await.err().unwrap();
    assert!(matches!(err, SshError::AuthFailed { .. }), "{err}");
}

/// Imite une clé FIDO : le même format qu'une YubiKey, signé par logiciel.
#[tokio::test]
async fn hardware_key_signs_through_an_agent() {
    use p256::ecdsa::signature::Signer;
    let sshd = Sshd::start();
    let secret = p256::ecdsa::SigningKey::from_slice(&[9; 32]).unwrap();
    let point = secret.verifying_key().to_sec1_point(false);
    let kind = b"sk-ecdsa-sha2-nistp256@openssh.com";
    let blob = wire(&[kind, b"nistp256", point.as_bytes(), b"ssh:"]);
    authorize(&sshd, &format!("sk-ecdsa-sha2-nistp256@openssh.com {}", base64(&blob)));
    let socket = sshd.path("agent");
    let listener = tokio::net::UnixListener::bind(&socket).unwrap();
    tokio::spawn(async move {
        loop {
            let (mut s, _) = listener.accept().await.unwrap();
            let (blob, secret) = (blob.clone(), secret.clone());
            tokio::spawn(async move {
                while let Ok(len) = s.read_u32().await {
                    let mut request = vec![0; len as usize];
                    s.read_exact(&mut request).await.unwrap();
                    let answer = if request[0] == 11 {
                        [&[12, 0, 0, 0, 1][..], &wire(&[&blob, b"cle usb"])].concat()
                    } else {
                        let rest = &request[1 + 4 + blob.len()..];
                        let size = u32::from_be_bytes(rest[..4].try_into().unwrap()) as usize;
                        // authentificateur : sha256(application), présence, compteur, sha256(message)
                        let signed = [&sha256(b"ssh:")[..], &[1, 0, 0, 0, 5], &sha256(&rest[4..4 + size])].concat();
                        let sig: p256::ecdsa::Signature = secret.sign(&signed);
                        let bytes = sig.to_bytes();
                        let int = |b: &[u8]| if b[0] & 0x80 != 0 { [&[0], b].concat() } else { b.to_vec() };
                        let numbers = wire(&[&int(&bytes[..32]), &int(&bytes[32..])]);
                        let signature = [wire(&[kind, &numbers]), vec![1, 0, 0, 0, 5]].concat();
                        [&[14][..], &wire(&[&signature])].concat()
                    };
                    s.write_all(&wire(&[&answer])).await.unwrap();
                }
            });
        }
    });
    let mut spec = sshd.spec();
    spec.key_paths = vec![];
    spec.use_agent = true;
    spec.agent_socket = Some(socket.to_string_lossy().into());
    sshd.try_connect(vec![spec], Asker::yes()).await.unwrap_or_else(|e| panic!("{e}\n{}", sshd.log()));
}

fn sha256(data: &[u8]) -> Vec<u8> {
    use p256::ecdsa::signature::digest::Digest;
    sha2::Sha256::digest(data).to_vec()
}

// ---- Dossiers synchronisés ----

#[tokio::test]
async fn folder_sync_both_ways_then_nothing_to_do() {
    let sshd = Sshd::start();
    let sftp = sshd.connect().await.open_sftp().await.unwrap();
    let (local, remote) = (sshd.path("ici"), sshd.path("la-bas"));
    std::fs::create_dir_all(local.join("src/fond")).unwrap();
    std::fs::create_dir_all(local.join("node_modules/x")).unwrap();
    std::fs::create_dir_all(remote.join("vieux")).unwrap();
    std::fs::write(local.join("src/fond/été.txt"), "un").unwrap();
    std::fs::write(local.join("run.sh"), "#!/bin/sh").unwrap();
    std::fs::set_permissions(local.join("run.sh"), std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
    std::fs::write(remote.join("vieux/f"), "ancien").unwrap();
    let (l, r) = (local.to_string_lossy().to_string(), remote.to_string_lossy().to_string());
    let excludes = vec!["node_modules".to_string()];
    let run = async |to_server: bool, delete: bool| {
        let plan = sftp.clone().plan_sync(l.clone(), r.clone(), to_server, delete, excludes.clone()).await.unwrap();
        let (w, done) = watcher();
        let _t = sftp.run_sync(l.clone(), r.clone(), to_server, plan.actions.clone(), w);
        assert_eq!(done.recv_timeout(Duration::from_secs(10)).unwrap(), None);
        plan
    };
    let plan = run(true, true).await;
    assert_eq!(plan.actions.len(), 5, "{plan:?}");
    assert_eq!(std::fs::read_to_string(remote.join("src/fond/été.txt")).unwrap(), "un");
    assert!(!remote.join("node_modules").exists() && !remote.join("vieux").exists());
    let mode = std::os::unix::fs::PermissionsExt::mode(&std::fs::metadata(remote.join("run.sh")).unwrap().permissions());
    assert_eq!(mode & 0o777, 0o755);
    let plan = run(true, true).await;
    assert!(plan.actions.is_empty() && plan.same == 2, "{plan:?}");

    // Retour : le fichier modifié là-bas revient, et reste identique ensuite.
    std::fs::write(remote.join("run.sh"), "#!/bin/sh\nexit").unwrap();
    let plan = run(false, false).await;
    assert_eq!(plan.actions.len(), 1, "{plan:?}");
    assert_eq!(std::fs::read_to_string(local.join("run.sh")).unwrap(), "#!/bin/sh\nexit");
    assert!(run(false, false).await.actions.is_empty());

    // Un plan truqué ne sort pas du dossier.
    let (w, done) = watcher();
    let evil = SyncAction { kind: SyncKind::Delete, path: "../user".into(), is_dir: false, size: 0 };
    let _t = sftp.run_sync(l.clone(), r.clone(), true, vec![evil], w);
    assert!(done.recv_timeout(Duration::from_secs(10)).unwrap().unwrap().contains("refusé"));
    assert!(sshd.path("user").exists());
}
