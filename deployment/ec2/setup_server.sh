#!/usr/bin/env bash
# Sets up (or updates) the Banking CRAG Streamlit app on an Ubuntu 24.04 EC2 instance.
#
# Run it from inside the cloned repo, as the normal login user (ubuntu), AFTER creating app/.env:
#     bash ~/banking-crag/deployment/ec2/setup_server.sh
#
# Safe to re-run (e.g. after `git pull`): it only changes what needs changing.
# Optional environment variables:
#     APP_PORT=80            port the app listens on (default 80)
#     SKIP_SMOKE_TEST=1      skip the live EURI/Qdrant/LangSmith check at the end
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
APP_DIR="$REPO_DIR/app"
VENV="$REPO_DIR/.venv"
APP_USER="$(id -un)"
APP_PORT="${APP_PORT:-80}"
SERVICE=banking-crag

step() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
fail() { printf '\n\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

[ "$APP_USER" != "root" ] || fail "Run this as the normal login user (ubuntu), not root. It uses sudo where needed."
[ -f "$APP_DIR/streamlit_app.py" ] || fail "Can't find $APP_DIR/streamlit_app.py. Run this script from inside the cloned repo."

# ---------------------------------------------------------------- 1. secrets file
step "1/7 Checking app/.env"
[ -f "$APP_DIR/.env" ] || fail "app/.env is missing. Create it first:
    cp $APP_DIR/.env.example $APP_DIR/.env && nano $APP_DIR/.env"
sed -i 's/\r$//' "$APP_DIR/.env"          # remove Windows line endings if the file came from Windows
chmod 600 "$APP_DIR/.env"                 # only the app user can read the keys
grep -q '^EURI_API_KEY=..*' "$APP_DIR/.env" || fail "EURI_API_KEY is empty in app/.env"
echo "app/.env found (permissions 600)."

# ---------------------------------------------------------------- 2. OS packages
step "2/7 Installing OS packages (python3-venv, git, curl)"
export DEBIAN_FRONTEND=noninteractive
sudo apt-get update -qq
sudo apt-get install -y -qq python3 python3-venv python3-pip git curl >/dev/null
python3 --version

# ---------------------------------------------------------------- 3. swap (t3.micro has 1 GiB RAM)
step "3/7 Making sure there is swap space"
if [ "$(swapon --show --noheadings | wc -l)" -eq 0 ]; then
  if sudo fallocate -l 2G /swapfile 2>/dev/null && sudo chmod 600 /swapfile \
     && sudo mkswap /swapfile >/dev/null && sudo swapon /swapfile 2>/dev/null; then
    grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab >/dev/null
    echo "Added a 2 GiB swap file."
  else
    sudo rm -f /swapfile 2>/dev/null || true
    echo "WARNING: could not add swap (continuing). pip install may be slow on 1 GiB RAM."
  fi
else
  echo "Swap already active."
fi

# ---------------------------------------------------------------- 4. Python environment
step "4/7 Creating the virtual environment and installing app/requirements.txt"
[ -x "$VENV/bin/python" ] || python3 -m venv "$VENV"
"$VENV/bin/pip" install --quiet --upgrade pip
"$VENV/bin/pip" install --quiet --no-cache-dir -r "$APP_DIR/requirements.txt"
"$VENV/bin/python" -c "import langchain_core, langsmith, streamlit; print('langchain-core', langchain_core.__version__, '| langsmith', langsmith.__version__, '| streamlit', streamlit.__version__)"

# ---------------------------------------------------------------- 5. config check (no network)
step "5/7 Validating app/.env with the app's own config checks"
( cd "$APP_DIR" && "$VENV/bin/python" -c "import crag_pipeline as c; print('Config OK. Vector DB:', 'Qdrant Cloud' if c.QDRANT_URL else 'in-memory', '| LangSmith:', c.tracing_label())" ) \
  || fail "app/.env has a problem (see the message above). Fix it, then re-run this script."

# ---------------------------------------------------------------- 6. systemd service
step "6/7 Installing and (re)starting the $SERVICE service on port $APP_PORT"
sed -e "s#__APP_USER__#$APP_USER#g" -e "s#__REPO_DIR__#$REPO_DIR#g" -e "s#__PORT__#$APP_PORT#g" \
    "$REPO_DIR/deployment/ec2/banking-crag.service" | sudo tee "/etc/systemd/system/$SERVICE.service" >/dev/null
sudo systemctl daemon-reload
sudo systemctl enable --quiet "$SERVICE"
sudo systemctl restart "$SERVICE"

echo -n "Waiting for the app to answer its health check"
for _ in $(seq 1 60); do
  if curl -sf "http://127.0.0.1:$APP_PORT/_stcore/health" >/dev/null; then echo " - OK"; break; fi
  echo -n "."; sleep 2
done
curl -sf "http://127.0.0.1:$APP_PORT/_stcore/health" >/dev/null \
  || fail "The app did not start. See: sudo journalctl -u $SERVICE -n 50 --no-pager"

# ---------------------------------------------------------------- 7. live smoke test
if [ "${SKIP_SMOKE_TEST:-0}" = "1" ]; then
  step "7/7 Smoke test skipped (SKIP_SMOKE_TEST=1)"
else
  step "7/7 Live smoke test: one real question through EURI + Qdrant (+ LangSmith)"
  ( cd "$APP_DIR" && "$VENV/bin/python" "$REPO_DIR/deployment/ec2/smoke_test.py" ) \
    || fail "Smoke test failed (see above). The service is running, but EURI/Qdrant/LangSmith calls are failing."
fi

# ---------------------------------------------------------------- done
PUBLIC_IP="$(TOKEN=$(curl -sf -m 2 -X PUT http://169.254.169.254/latest/api/token -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' 2>/dev/null) \
             && curl -sf -m 2 -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/public-ipv4 2>/dev/null || true)"
URL="http://${PUBLIC_IP:-<this-server-public-ip>}$( [ "$APP_PORT" = "80" ] || echo ":$APP_PORT" )"
printf '\n\033[1;32mDeployment complete.\033[0m\n  App URL : %s\n  Status  : sudo systemctl status %s\n  Logs    : sudo journalctl -u %s -f\n' "$URL" "$SERVICE" "$SERVICE"
