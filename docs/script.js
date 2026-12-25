"use strict";
const $ = (id) => document.getElementById(id);

// ---- Coupure : le compteur du serveur avance toujours, celui du Mac s'arrête sans réseau.
{
  const TOTAL = 400, ROWS = 11;
  let server = 38, mac = 38, online = true, lateFrom = 0, lateTo = 0, visible = false;
  const line = (n) => {
    const row = document.createElement("div");
    row.textContent = `[${String(n).padStart(3)}/${TOTAL}] commande ${10400 + n * 7} importée`;
    if (n > lateFrom && n <= lateTo) row.className = "late";
    return row;
  };
  const draw = () => {
    $("lines").replaceChildren(...Array.from({ length: ROWS }, (_, i) => mac - ROWS + 1 + i).filter((n) => n > 0).map(line));
    $("server-count").textContent = `${server} / ${TOTAL}`;
    $("mac-count").textContent = `${mac} / ${TOTAL}`;
    $("server-bar").style.transform = `scaleX(${server / TOTAL})`;
    $("mac-bar").style.transform = `scaleX(${mac / TOTAL})`;
  };
  const say = (text) => { $("cut-note").textContent = text; };
  const start = "Le réseau marche : ton Mac affiche chaque ligne à son arrivée.";
  $("cut").onclick = () => {
    online = !online;
    $("lost").hidden = online;
    $("cut").textContent = online ? "Couper le réseau" : "Rétablir le réseau";
    if (online) {
      [lateFrom, lateTo, mac] = [mac, server, server];
      const missed = lateTo - lateFrom;
      say(missed > 1 ? `${missed} lignes sont arrivées pendant la coupure. Ayah vient de les afficher, en couleur.`
        : missed ? "1 ligne est arrivée pendant la coupure. Ayah vient de l'afficher, en couleur." : "Coupure trop courte : aucune ligne n'est arrivée.");
    } else say("Ton Mac ne reçoit plus rien. Sur le serveur, l'import continue.");
    draw();
  };
  new IntersectionObserver(([entry]) => { visible = entry.isIntersecting; }).observe($("lines"));
  setInterval(() => {
    if (!visible) return;
    if (server === TOTAL) {
      if (!online) return;
      server = mac = lateFrom = lateTo = 0; // L'import est fini : il recommence.
    }
    server += 1;
    if (online) mac = server;
    draw();
  }, 420);
  say(start);
  draw();
}

// ---- Écho : la même saisie, avec et sans attente
{
  const input = $("typed"), PROMPT = "$ ";
  let confirmed = "", example;
  const delay = () => Number(document.querySelector("#delays :checked").value);
  const caret = () => Object.assign(document.createElement("span"), { className: "caret" });
  const draw = () => {
    const text = input.value;
    let same = 0;
    while (same < text.length && text[same] === confirmed[same]) same++;
    $("slow").replaceChildren(PROMPT + confirmed, caret());
    $("fast").replaceChildren(PROMPT + text.slice(0, same), Object.assign(document.createElement("u"), { textContent: text.slice(same) }), caret());
  };
  const send = () => { const text = input.value; setTimeout(() => { confirmed = text; draw(); }, delay()); draw(); };
  input.oninput = () => { clearInterval(example); send(); };
  input.onfocus = () => { if (example) { clearInterval(example); example = null; input.value = ""; send(); } };
  // Un exemple se tape tout seul quand la démonstration arrive à l'écran.
  if (!matchMedia("(prefers-reduced-motion: reduce)").matches) {
    const text = "docker compose logs";
    new IntersectionObserver(([entry], observer) => {
      if (!entry.isIntersecting) return;
      observer.disconnect();
      if (input.value || document.activeElement === input) return;
      example = setInterval(() => {
        input.value = text.slice(0, input.value.length + 1);
        send();
        if (input.value === text) clearInterval(example);
      }, 110);
    }, { threshold: 0.8 }).observe($("fast"));
  }
  draw();
}
