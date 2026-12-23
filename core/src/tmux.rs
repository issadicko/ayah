//! Shell qui survit à une coupure, grâce à tmux sur le serveur.
//!
//! Ayah parle à tmux en « mode contrôle » (`tmux -C`). tmux envoie alors les
//! octets bruts du programme au lieu de redessiner l'écran : l'historique du
//! terminal reste complet, même quand un programme écrit très vite.
//!
//! Ayah a son propre serveur tmux (`-L ayah`) et n'en lit aucun fichier de
//! réglages. Les sessions et le `~/.tmux.conf` de l'utilisateur restent intacts.

use crate::conn::Connection;
use crate::shell::TermSize;
use crate::{SshError, on_rt};
use std::sync::Arc;

/// Le mode contrôle demande `send-keys -H`, arrivé avec tmux 3.0.
const SETUP: &str = r#"PATH="$PATH:/usr/local/bin:/opt/homebrew/bin"; export PATH; N="{name}"; D="$HOME/.cache/ayah"; mkdir -p "$D"; T="tmux -u -L ayah -f /dev/null""#;

/// Arrête les clients tmux restés orphelins après une coupure brutale.
///
/// tmux 3.5a garde un tel client en attente. Quand la dernière session finit, le
/// serveur tmux l'attend sans fin et refuse toute nouvelle session. Chaque
/// client laisse donc un fichier `client.<pid>`. On vérifie que le processus est
/// bien un tmux d'Ayah, sans parent, avant de l'arrêter.
const ORPHANS: &str = concat!(
    r#"P=$(ps -eo pid=,ppid=,args= 2>/dev/null || ps -o pid,ppid,args); K="""#,
    r#"; for F in "$D"/client.*; do [ -e "$F" ] || continue; I="${F##*.}""#,
    r#"; L=$(echo "$P" | while read -r a b c; do if [ "$a" = "$I" ]; then echo "$b $c"; fi; done)"#,
    r#"; case "$L" in "1 tmux -u -L ayah "*) kill -9 "$I"; K=1; rm -f "$F";; *"tmux -u -L ayah "*) ;; *) rm -f "$F";; esac; done"#,
    r#"; if [ -n "$K" ]; then sleep 0.2; fi"#
);

#[derive(Debug, Clone, uniffi::Enum)]
pub enum PersistentShell {
    /// `resumed` : la session existait déjà.
    Open { id: u64, resumed: bool },
    /// Le serveur n'a pas tmux, ou une version trop ancienne.
    Unavailable { reason: String },
}

/// Le nom entre dans des commandes : on n'accepte que lettres, chiffres et tirets.
pub(crate) fn check_name(name: &str) -> Result<(), SshError> {
    if !name.is_empty() && name.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-') {
        Ok(())
    } else {
        Err(SshError::other("nom de session refusé"))
    }
}

/// Le shell de connexion peut être fish ou csh : le script passe entier à
/// `/bin/sh`, entre apostrophes, et n'en contient aucune.
fn wrap(script: String) -> String {
    debug_assert!(!script.contains('\''));
    format!("exec /bin/sh -c '{script}'")
}

/// Commande qui rejoint la session ou la crée. Sa première ligne dit ce qui se passe :
/// `ayah new`, `ayah old`, ou `ayah none <raison>`.
pub(crate) fn attach_command(name: &str, startup: Option<&str>) -> String {
    // En octal, la commande de l'utilisateur traverse tous les shells sans échappement.
    let startup: String = startup.unwrap_or_default().bytes().map(|b| format!("\\0{b:03o}")).collect();
    let script = [
        &SETUP.replace("{name}", name),
        r#"command -v tmux >/dev/null 2>&1 || { echo "ayah none absent"; exit 0; }"#,
        r#"V=$(tmux -V); case "${V#tmux }" in 0*|1*|2*) echo "ayah none $V"; exit 0;; esac"#,
        // L'agent transféré change de socket à chaque connexion : un lien fixe suit la bonne.
        r#"if [ -n "$SSH_AUTH_SOCK" ]; then ln -sf "$SSH_AUTH_SOCK" "$D/$N"; SSH_AUTH_SOCK="$D/$N"; export SSH_AUTH_SOCK; fi"#,
        ORPHANS,
        r#"echo > "$D/client.$$""#,
        r#"S="${SHELL:-/bin/sh}""#,
        &format!(r#"C=$(printf %b "{startup}")"#),
        r#"if [ -n "$C" ]; then set -- "$S" -c "$C"; else set -- "$S" -l; fi"#,
        r#"if $T has-session -t "=$N" 2>/dev/null; then echo "ayah old"; else echo "ayah new"; fi"#,
        // Sans TMUX, l'utilisateur peut lancer son propre tmux dans la session.
        concat!(
            r#"exec $T -C start-server ";" set -g history-limit 20000 ";" set -g escape-time 0 ";" set -g default-terminal xterm-256color"#,
            r#" ";" set-environment -g COLORTERM truecolor"#,
            r#" ";" new-session -A -D -s "$N" env -u TMUX -u TMUX_PANE "$@""#
        ),
    ]
    .join("; ");
    wrap(script)
}

#[uniffi::export]
impl Connection {
    /// Termine une session et ses programmes.
    pub async fn end_persistent_shell(self: Arc<Self>, name: String) -> Result<(), SshError> {
        check_name(&name)?;
        let script = format!(r#"{}; rm -f "$D/$N"; $T kill-session -t "=$N""#, SETUP.replace("{name}", &name));
        on_rt(async move { self.exec(wrap(script), 10).await }).await.map(|_| ())
    }
}

/// Envoyé dès l'ouverture : taille, puis de quoi redessiner l'écran.
pub(crate) fn opening(name: &str, size: TermSize) -> String {
    let resize = resize(size);
    format!(
        "{resize}display-message -p -t ={name}: \"#{{cursor_x}}|#{{cursor_y}}|#{{pane_height}}|#{{alternate_on}}|#{{cursor_flag}}|\
         #{{keypad_cursor_flag}}|#{{keypad_flag}}|#{{mouse_standard_flag}}|#{{mouse_button_flag}}|#{{mouse_any_flag}}|#{{mouse_sgr_flag}}\"\n\
         capture-pane -p -e -q -S - -t ={name}:\n\
         capture-pane -a -p -e -q -t ={name}:\n"
    )
}
const OPENING_REPLIES: usize = 4;

pub(crate) fn resize(size: TermSize) -> String {
    format!("refresh-client -C {},{}\n", size.cols.max(1), size.rows.max(1))
}

pub(crate) fn input(name: &str, data: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(data.len() * 3 + 64);
    for chunk in data.chunks(1024) {
        out.extend(format!("send-keys -t ={name}: -H").bytes());
        for byte in chunk {
            out.extend(format!(" {byte:02x}").bytes());
        }
        out.push(b'\n');
    }
    out
}

/// Lit le mode contrôle et en tire les octets à afficher.
pub(crate) struct Control {
    line: Vec<u8>,
    /// Fin attendue du bloc en cours, puis son contenu.
    block: Option<(Vec<u8>, Vec<u8>)>,
    /// Réponses aux commandes d'ouverture. `None` une fois l'écran dessiné.
    replies: Option<Vec<Vec<u8>>>,
    resumed: bool,
}

impl Control {
    pub(crate) fn new(resumed: bool) -> Self {
        Control { line: Vec::new(), block: None, replies: Some(Vec::new()), resumed }
    }

    pub(crate) fn feed(&mut self, mut data: &[u8], out: &mut Vec<u8>) {
        while let Some(end) = data.iter().position(|b| *b == b'\n') {
            if self.line.is_empty() {
                self.take(&data[..end], out);
            } else {
                self.line.extend(&data[..end]);
                let line = std::mem::take(&mut self.line);
                self.take(&line, out);
            }
            data = &data[end + 1..];
        }
        self.line.extend(data);
    }

    fn take(&mut self, line: &[u8], out: &mut Vec<u8>) {
        if let Some((tail, content)) = &mut self.block {
            let ended = line.strip_prefix(b"%end").or(line.strip_prefix(b"%error"));
            if ended != Some(tail.as_slice()) {
                content.extend(line);
                content.push(b'\n');
                return;
            }
            let (tail, content) = self.block.take().unwrap();
            // Le dernier champ vaut 1 pour une réponse à l'une de nos commandes.
            if tail.ends_with(b" 1")
                && let Some(replies) = &mut self.replies
            {
                replies.push(content);
                if replies.len() == OPENING_REPLIES {
                    draw(self.replies.take().unwrap(), self.resumed, out);
                }
            }
        } else if let Some(tail) = line.strip_prefix(b"%begin") {
            self.block = Some((tail.to_vec(), Vec::new()));
        } else if let Some(rest) = line.strip_prefix(b"%output ")
            // Avant le premier dessin, la capture contient déjà cette sortie.
            && self.replies.is_none()
            && let Some(space) = rest.iter().position(|b| *b == b' ')
        {
            unescape(&rest[space + 1..], out);
        }
    }
}

/// tmux écrit `\ooo` pour les octets de contrôle et la barre oblique inverse.
fn unescape(data: &[u8], out: &mut Vec<u8>) {
    let mut i = 0;
    while i < data.len() {
        let octal = data.get(i + 1..i + 4).filter(|d| data[i] == b'\\' && d.iter().all(|c| (b'0'..=b'7').contains(c)));
        if let Some(d) = octal {
            out.push((d[0] - b'0') << 6 | (d[1] - b'0') << 3 | (d[2] - b'0'));
            i += 4;
        } else {
            out.push(data[i]);
            i += 1;
        }
    }
}

/// Redessine l'historique, l'écran, le curseur et les modes du programme en cours.
fn draw(replies: Vec<Vec<u8>>, resumed: bool, out: &mut Vec<u8>) {
    let state = String::from_utf8_lossy(&replies[1]).trim().to_string();
    let field: Vec<usize> = state.split('|').map(|v| v.parse().unwrap_or(0)).collect();
    let get = |i: usize| field.get(i).copied().unwrap_or(0);
    let on = |i: usize| get(i) == 1;
    let split = |text: &'_ [u8]| -> Vec<Vec<u8>> {
        text.strip_suffix(b"\n").unwrap_or(text).split(|b| *b == b'\n').map(<[u8]>::to_vec).collect()
    };
    let (x, y, height) = (get(0), get(1), get(2).max(1));
    let lines = split(&replies[2]);
    let history = lines.len().saturating_sub(height);
    let print = |lines: &[Vec<u8>], out: &mut Vec<u8>| out.extend(lines.join(&b"\r\n"[..]));

    if resumed {
        out.extend(b"\x1b[H\x1b[2J\x1b[3J");
    }
    if on(3) {
        // vim, htop… : l'écran normal attend derrière.
        let mut normal = lines[..history].to_vec();
        normal.extend(split(&replies[3]));
        while normal.last().is_some_and(Vec::is_empty) {
            normal.pop();
        }
        print(&normal, out);
        out.extend(b"\x1b[m\x1b[?1049h\x1b[H");
        print(&lines[history..], out);
        out.extend(format!("\x1b[m\x1b[{};{}H", y + 1, x + 1).bytes());
    } else {
        // Les lignes vides sous le curseur feraient défiler l'écran pour rien.
        let cursor = (history + y).min(lines.len() - 1);
        let last = lines.iter().rposition(|l| !l.is_empty()).unwrap_or(0).max(cursor);
        print(&lines[..=last], out);
        out.extend(b"\x1b[m\r");
        if last > cursor {
            out.extend(format!("\x1b[{}A", last - cursor).bytes());
        }
        if x > 0 {
            out.extend(format!("\x1b[{x}C").bytes());
        }
    }
    let modes = [(5, "\x1b[?1h"), (6, "\x1b="), (7, "\x1b[?1000h"), (8, "\x1b[?1002h"), (9, "\x1b[?1003h"), (10, "\x1b[?1006h")];
    for (index, sequence) in modes {
        if on(index) {
            out.extend(sequence.bytes());
        }
    }
    if field.len() > 4 && !on(4) {
        out.extend(b"\x1b[?25l");
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn play(resumed: bool, text: &str) -> String {
        // Octet par octet : une ligne peut arriver coupée n'importe où.
        let (mut control, mut out) = (Control::new(resumed), Vec::new());
        for byte in text.bytes() {
            control.feed(&[byte], &mut out);
        }
        String::from_utf8(out).unwrap()
    }

    fn reply(id: u32, body: &str) -> String {
        format!("%begin 9 {id} 1\n{body}%end 9 {id} 1\n")
    }

    #[test]
    fn output_starts_after_the_screen_is_drawn() {
        let opening = [reply(1, ""), reply(2, "2|1|3|0|1|0|0|0|0|0|0\n"), reply(3, "vieux\nun\n$ \n\n"), reply(4, "")].concat();
        let text = format!("%begin 9 0 0\n%end 9 0 0\n%output %0 perdu\n{opening}%output %0 \\033[1mé\\134n\\015\\012\n%exit\n");
        assert_eq!(play(false, &text), "vieux\r\nun\r\n$ \x1b[m\r\x1b[2C\x1b[1mé\\n\r\n");
        assert!(play(true, &text).starts_with("\x1b[H\x1b[2J\x1b[3J"));
    }

    #[test]
    fn a_captured_line_cannot_close_the_block() {
        let opening = [reply(1, ""), reply(2, "0|0|1|0|1\n"), reply(3, "%end 1 1 1\n"), reply(4, "")].concat();
        assert!(play(false, &opening).starts_with("%end 1 1 1"));
    }

    #[test]
    fn full_screen_program_comes_back_over_the_normal_screen() {
        let opening = [reply(1, ""), reply(2, "0|1|2|1|0|1|0|0|1|0|1\n"), reply(3, "h\nvim1\nvim2\n"), reply(4, "$ vim\n\n")].concat();
        assert_eq!(play(false, &opening), "h\r\n$ vim\x1b[m\x1b[?1049h\x1b[Hvim1\r\nvim2\x1b[m\x1b[2;1H\x1b[?1h\x1b[?1002h\x1b[?1006h\x1b[?25l");
    }

    #[test]
    fn names_and_input_are_safe() {
        assert!(check_name("ayah-0a1b").is_ok());
        for bad in ["", "a b", "a'b", "a;b", "$x", "É"] {
            assert!(check_name(bad).is_err());
        }
        assert_eq!(input("n", b"a\n\xc3"), b"send-keys -t =n: -H 61 0a c3\n");
        let command = attach_command("n", Some("echo 'l\\'été' \"$x\""));
        assert_eq!(command.matches('\'').count(), 2);
    }
}
