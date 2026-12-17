#!/usr/bin/env bash
# Installe le mécanisme "boutons reset / update" pour le robot Eurobot (Raspberry Pi 5).
#
# Usage :
#   sudo ./install-robot-buttons.sh --repo https://github.com/ORG/REPO.git [--dir /home/pi/robot] [--start]
#
#   --repo URL   dépôt GitHub à cloner (inutile si --dir contient déjà le dépôt)
#   --dir PATH   dossier du dépôt (défaut : ~/robot de l'utilisateur qui lance sudo)
#   --start      lance un premier "update" (pull + build + up) à la fin de l'installation
#
# Le script est ré-exécutable sans risque. La config (broches, durées) est dans
# /etc/robot-buttons.env : modifie-la puis `sudo systemctl restart robot-buttons`.
#
# Branchements (numérotation GPIO / numéro de pin physique du connecteur 40 broches) :
#   Bouton RESET  : GPIO17 (pin 11)  <->  GND (pin 9)
#   Bouton UPDATE : GPIO27 (pin 13)  <->  GND (pin 14)
#   LED (option)  : GPIO22 (pin 15) -> résistance 330 ohm -> anode ; cathode -> GND (pin 20)
# Pas de résistance externe pour les boutons (pull-up interne). Évite GPIO3 (pin 5) :
# c'est la broche de réveil de la Pi.

set -euo pipefail

# ---------- Valeurs par défaut (modifiables) ----------
PIN_RESET=17
PIN_UPDATE=27
PIN_LED=22          # 0 pour désactiver la LED
HOLD_RESET=1.0      # secondes d'appui pour déclencher le reset
HOLD_UPDATE=3.0     # secondes d'appui pour déclencher l'update

# ---------- Arguments ----------
REPO_URL="git@github.com:PrepaBas/Eirbot_3A_2027.git"
REPO_DIR= "/home/natch/Eirbot_2027/ros2_ws/"
START_NOW=1
while [ $# -gt 0 ]; do
  case "$1" in
    --repo)  REPO_URL="${2:?--repo demande une URL}"; shift 2 ;;
    --dir)   REPO_DIR="${2:?--dir demande un chemin}"; shift 2 ;;
    --start) START_NOW=1; shift ;;
    -h|--help) sed -n '2,19p' "$0"; exit 0 ;;
    *) echo "Option inconnue : $1" >&2; exit 2 ;;
  esac
done

# ---------- Vérifications ----------
if [ "$(id -u)" -ne 0 ]; then
  echo "Lance ce script avec sudo." >&2
  exit 1
fi

ROBOT_USER="${SUDO_USER:-}"
if [ -z "$ROBOT_USER" ] || [ "$ROBOT_USER" = "root" ]; then
  echo "Lance-le avec sudo depuis ton utilisateur normal (pas en root direct)." >&2
  exit 1
fi
ROBOT_HOME="$(getent passwd "$ROBOT_USER" | cut -d: -f6)"
REPO_DIR="${REPO_DIR:-$ROBOT_HOME/robot}"

if ! grep -q "Raspberry Pi 5" /proc/device-tree/model 2>/dev/null; then
  echo "Attention : ce n'est pas une Raspberry Pi 5 (le script devrait marcher quand même)."
fi

echo "==> Utilisateur : $ROBOT_USER | dépôt : $REPO_DIR"

# ---------- Paquets ----------
echo "==> Installation des paquets (git, gpiozero, lgpio)"
apt-get update -qq
apt-get install -y -qq git python3-gpiozero python3-lgpio curl ca-certificates

if ! command -v docker >/dev/null 2>&1; then
  echo "==> Installation de Docker"
  curl -fsSL https://get.docker.com | sh
fi
if ! docker compose version >/dev/null 2>&1; then
  echo "==> Installation du plugin docker compose"
  apt-get install -y -qq docker-compose-plugin
fi
systemctl enable --now docker

for grp in docker gpio; do
  if getent group "$grp" >/dev/null; then
    usermod -aG "$grp" "$ROBOT_USER"
  fi
done

# ---------- Dépôt ----------
if [ -d "$REPO_DIR/.git" ]; then
  echo "==> Dépôt déjà présent, on ne le clone pas"
else
  if [ -z "$REPO_URL" ]; then
    echo "Le dossier $REPO_DIR ne contient pas de dépôt : passe --repo URL." >&2
    exit 1
  fi
  echo "==> Clonage de $REPO_URL"
  sudo -u "$ROBOT_USER" git clone "$REPO_URL" "$REPO_DIR"
fi

# ---------- Fichier de configuration ----------
ENV_FILE=/etc/robot-buttons.env
if [ -f "$ENV_FILE" ]; then
  echo "==> $ENV_FILE existe déjà, conservé tel quel"
else
  echo "==> Création de $ENV_FILE"
  cat > "$ENV_FILE" <<EOF
REPO_DIR=$REPO_DIR
PIN_RESET=$PIN_RESET
PIN_UPDATE=$PIN_UPDATE
PIN_LED=$PIN_LED
HOLD_RESET=$HOLD_RESET
HOLD_UPDATE=$HOLD_UPDATE
EOF
fi

# ---------- Script d'action (reset / update) ----------
echo "==> Installation de /usr/local/bin/robot-run"
cat > /usr/local/bin/robot-run <<'EOF'
#!/usr/bin/env bash
# Usage : robot-run reset|update   (à lancer avec l'utilisateur du robot, sans sudo)
#   reset  : arrête puis relance le conteneur
#   update : git pull + docker compose build, puis arrête et relance le conteneur
# Code de sortie : 0 ok, 1 une étape a échoué (le conteneur est quand même relancé
# avec la dernière version qui fonctionne), 75 déjà en cours.
set -u
set -a; . /etc/robot-buttons.env; set +a

exec 9>/tmp/robot-run.lock
flock -n 9 || { echo "[robot-run] déjà en cours, appui ignoré"; exit 75; }

log() { echo "[robot-run] $*"; }
cd "$REPO_DIR" || { log "dossier $REPO_DIR introuvable"; exit 1; }
rc=0

case "${1:-reset}" in
  update)
    log "git pull"
    timeout 60 git pull --ff-only || { log "pull échoué, on garde la version actuelle"; rc=1; }
    log "docker compose build"
    docker compose build || { log "build échoué, on garde l'image précédente"; rc=1; }
    ;;
  reset) ;;
  *) echo "Usage : robot-run reset|update" >&2; exit 2 ;;
esac

log "arrêt du conteneur"
docker compose down || rc=1
log "lancement du conteneur"
docker compose up -d || rc=1

log "terminé (code $rc)"
exit $rc
EOF
chmod +x /usr/local/bin/robot-run

# ---------- Démon de boutons ----------
echo "==> Installation de /usr/local/bin/robot-buttons.py"
cat > /usr/local/bin/robot-buttons.py <<'EOF'
#!/usr/bin/env python3
"""Surveille deux boutons GPIO et lance robot-run reset / update."""
import os
import subprocess
import threading
import time
from signal import pause

# lgpio crée des fichiers temporaires (.lgd-nfy*) dans le dossier courant :
# il doit être accessible en écriture, d'où ce chdir avant l'import de gpiozero.
os.chdir(os.environ.get("RUNTIME_DIRECTORY", "/tmp"))

from gpiozero import LED, Button  # noqa: E402

RUN = "/usr/local/bin/robot-run"

PIN_RESET = int(os.environ.get("PIN_RESET", 17))
PIN_UPDATE = int(os.environ.get("PIN_UPDATE", 27))
PIN_LED = int(os.environ.get("PIN_LED", 0))
HOLD_RESET = float(os.environ.get("HOLD_RESET", 1.0))
HOLD_UPDATE = float(os.environ.get("HOLD_UPDATE", 3.0))

led = LED(PIN_LED) if PIN_LED else None
busy = threading.Lock()


def run(mode):
    if not busy.acquire(blocking=False):
        print(f"[buttons] action en cours, appui '{mode}' ignoré", flush=True)
        return
    try:
        print(f"[buttons] {mode}", flush=True)
        if led:
            led.blink(on_time=0.5, off_time=0.5)      # clignote : en cours
        rc = subprocess.call([RUN, mode])
        if led:
            if rc == 0:
                led.on()                               # fixe 3 s : succès
                time.sleep(3)
                led.off()
            elif rc == 75:
                led.off()
            else:
                led.blink(on_time=0.1, off_time=0.1)   # clignote vite 5 s : échec
                time.sleep(5)
                led.off()
        print(f"[buttons] {mode} terminé (code {rc})", flush=True)
    finally:
        busy.release()


def start(mode):
    threading.Thread(target=run, args=(mode,), daemon=True).start()


reset = Button(PIN_RESET, pull_up=True, bounce_time=0.05, hold_time=HOLD_RESET)
update = Button(PIN_UPDATE, pull_up=True, bounce_time=0.05, hold_time=HOLD_UPDATE)
reset.when_held = lambda: start("reset")
update.when_held = lambda: start("update")

print(f"[buttons] prêt : reset=GPIO{PIN_RESET} ({HOLD_RESET}s), "
      f"update=GPIO{PIN_UPDATE} ({HOLD_UPDATE}s), led={PIN_LED or 'aucune'}", flush=True)
if led:
    led.blink(on_time=0.15, off_time=0.15, n=2)       # 2 flashs au démarrage
pause()
EOF
chmod +x /usr/local/bin/robot-buttons.py

# ---------- Service systemd ----------
echo "==> Installation du service systemd robot-buttons"
cat > /etc/systemd/system/robot-buttons.service <<EOF
[Unit]
Description=Boutons robot (reset / update du conteneur)
After=docker.service network-online.target
Wants=network-online.target

[Service]
User=$ROBOT_USER
SupplementaryGroups=gpio docker
EnvironmentFile=$ENV_FILE
Environment=GPIOZERO_PIN_FACTORY=lgpio
RuntimeDirectory=robot-buttons
WorkingDirectory=/run/robot-buttons
ExecStart=/usr/bin/python3 -u /usr/local/bin/robot-buttons.py
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable robot-buttons.service
systemctl restart robot-buttons.service

# ---------- Premier lancement (optionnel) ----------
if [ "$START_NOW" -eq 1 ]; then
  echo "==> Premier lancement (update)"
  sudo -u "$ROBOT_USER" -g docker /usr/local/bin/robot-run update || true
fi

cat <<EOF

Installation terminée.

  Logs en direct      : journalctl -u robot-buttons -f
  État du service     : systemctl status robot-buttons
  Test sans bouton    : robot-run reset   |   robot-run update   (en tant que $ROBOT_USER)
  Changer les broches : sudo nano $ENV_FILE && sudo systemctl restart robot-buttons

Rappels :
  - Le docker-compose.yml du dépôt doit avoir 'restart: unless-stopped' pour que le
    conteneur redémarre tout seul au boot (après un premier 'docker compose up -d').
  - Dépôt privé : utilise une URL SSH avec une deploy key, ou un token, sinon le
    'git pull' des boutons échouera (pas de saisie de mot de passe possible).
  - Déconnecte/reconnecte ta session SSH pour que les groupes docker/gpio
    s'appliquent à ton shell (le service, lui, les a déjà).
EOF