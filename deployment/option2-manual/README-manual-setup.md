# Option 2 (fully manual) - set up the server by hand, without `setup_server.sh`

This guide replaces **Part F step 3** of [README.md](README.md) (`bash deployment/ec2/setup_server.sh`).
You type every command yourself and see what each one does. The end result is the same server the script builds.

**Where you should be before starting** (from the main Option 2 guide):

- Parts A-E done: key pair, security group (`banking-crag-sg`: SSH 22 from My IP, HTTP 80 from Anywhere), `t3.micro` Ubuntu 24.04 instance, logged in with PuTTY as `ubuntu`.
- Part F steps 1-2 done: the repo is cloned to `/home/ubuntu/banking-crag` and `app/.env` is filled in.

> **How to read the commands:** copy one grey block at a time, paste it into PuTTY with a **right-click**, press **Enter**. Lines starting with `#` are comments; bash ignores them.

---

## First, the big picture: how does `http://<public-ip>` reach Streamlit?

![Request flow](../aws-request-flow.png)

Four things must all be true for your browser to reach the app:

| # | Layer | What it does | What you set up |
|---|---|---|---|
| 1 | **Public IPv4 + Internet Gateway** | The public IP (e.g. `13.233.10.20`) is not on the server itself. The default VPC's Internet Gateway translates it 1:1 to the instance's **private IP** (e.g. `172.31.5.10`) and forwards the packet. | Part D: *Auto-assign public IP = Enable* (default VPC already has the gateway) |
| 2 | **Security group** | A firewall in front of the instance. It lets a packet in only if a rule matches its **port** and **source**. Everything else is silently dropped. Replies to allowed requests always go back out (the security group is *stateful*). | Part C: allow 80 (and 22 from your IP) |
| 3 | **A process listening on that port, on all interfaces** | Linux hands the packet to whichever program is listening on that port. It must listen on `0.0.0.0` (all network cards). A program listening only on `127.0.0.1` can't be reached from outside. | Step 7 / Step 8 below: `--server.address 0.0.0.0 --server.port ...` |
| 4 | **The app itself** | Streamlit runs `streamlit_app.py`, which calls EURI, Qdrant Cloud and LangSmith over **outbound HTTPS (443)**. Outbound traffic is allowed by default. | Steps 3-6 below |

In short: **browser → public IP → Internet Gateway → private IP → security group (port allowed?) → Linux → the process listening on that port → Streamlit.** The reply goes back the same way.

---

## Step 1 - Look at your server (2 minutes, nothing changes)

```bash
whoami                         # ubuntu
hostname -I                    # the PRIVATE IP (172.31.x.x): the only address the server knows
TOKEN=$(curl -s -m 5 -X PUT http://169.254.169.254/latest/api/token -H "X-aws-ec2-metadata-token-ttl-seconds: 60")
curl -s -m 5 -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/public-ipv4; echo
```

The last command asks AWS's *instance metadata service* for the **public** IP. Notice it's **not** in `hostname -I`: the public IP lives in AWS's network (layer 1 above), not on the machine. Write it down; you'll type it into the browser.

## Step 2 - Lock down the secrets file

```bash
cd ~/banking-crag
chmod 600 app/.env             # only the ubuntu user can read the API keys
ls -l app/.env                 # should start with -rw-------
```

## Step 3 - Update the package list and install the OS tools

```bash
sudo apt-get update
sudo apt-get install -y python3-venv python3-pip git curl
python3 --version              # Python 3.12.x on Ubuntu 24.04
```

- `apt-get update` refreshes Ubuntu's list of available packages (it doesn't install anything).
- `python3-venv` lets us create an isolated Python environment; `python3-pip` installs Python packages; `git` and `curl` are for code and quick HTTP checks.
- *(Optional)* `sudo apt-get upgrade -y` installs security updates for everything. If a purple "Daemons using outdated libraries" screen appears, press **Enter** to accept.

## Step 4 - Add swap memory (t3.micro has only 1 GiB RAM)

```bash
free -h                        # look at the "Swap:" line
```

If **Swap** shows `0B`, add a 2 GiB swap file (disk space used as overflow memory, so `pip install` doesn't run out of RAM):

```bash
sudo fallocate -l 2G /swapfile
sudo chmod 600 /swapfile
sudo mkswap /swapfile
sudo swapon /swapfile
echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab     # keep it after a reboot
free -h                        # Swap: 2.0Gi
```

## Step 5 - Create the virtual environment and install the dependencies

```bash
cd ~/banking-crag
python3 -m venv .venv                       # creates the folder .venv with its own Python + pip
source .venv/bin/activate                   # your prompt now starts with (.venv)
pip install --upgrade pip
pip install -r app/requirements.txt         # 3-5 minutes on t3.micro
python -c "import langchain_core, langsmith, streamlit; print('langchain-core', langchain_core.__version__, '| langsmith', langsmith.__version__, '| streamlit', streamlit.__version__)"
```

Expected last line: `langchain-core 1.9.5 | langsmith 0.18.0 | streamlit 1.68.0` (the same pins as the notebook).

## Step 6 - Check `app/.env` before starting anything

```bash
cd ~/banking-crag/app
python -c "import crag_pipeline as c; print('Config OK | Vector DB:', 'Qdrant Cloud' if c.QDRANT_URL else 'in-memory', '| LangSmith:', c.tracing_label())"
```

Expected: `Config OK | Vector DB: Qdrant Cloud | LangSmith: agent 'crag-agent-tracing' (production)`.
This imports the app's own configuration code, which checks the keys and the LangSmith settings **without calling any API**. If it prints an error instead, fix that line in `app/.env` (`nano app/.env`) and run it again.

Then ask one real question from the terminal. This proves EURI, Qdrant and LangSmith work **before** the web layer is involved:

```bash
python -c "import crag_pipeline as c; r, run_id = c.run_crag('I lost my ATM card. What should I do?'); print('\n'.join(r['route_taken'])); print('\nANSWER:', r['answer'][:400]); print('\nTrace ID:', run_id)"
```

The first run takes 20-60 seconds: it also creates and fills the Qdrant collection.

## Step 7 - Run Streamlit by hand on port 8501 (a quick test)

**7a. Open port 8501 in the security group** (AWS console, temporary):
**EC2 > Security Groups > `banking-crag-sg` > Inbound rules > Edit inbound rules > Add rule:** Type *Custom TCP*, Port *8501*, Source *My IP* > **Save rules**.

**7b. Start Streamlit in the foreground** (in PuTTY):

```bash
cd ~/banking-crag/app
streamlit run streamlit_app.py --server.port 8501 --server.address 0.0.0.0 --server.headless true
```

- `--server.port 8501` - the port Streamlit listens on (8501 is Streamlit's default).
- `--server.address 0.0.0.0` - listen on **all** network interfaces, so traffic arriving from outside reaches it (layer 3).
- `--server.headless true` - don't try to open a browser on the server.

**7c. Open `http://<public-ip>:8501`** in your browser. The app loads.

**7d. Look under the hood** (optional): open a **second PuTTY window** (right-click the PuTTY title bar > *Duplicate Session*) and run:

```bash
ss -ltnp | grep 8501                             # 0.0.0.0:8501 ... users:(("streamlit",...)) = listening on all interfaces
curl -s http://127.0.0.1:8501/_stcore/health; echo   # ok = Streamlit answers locally
```

**7e. See why this isn't enough for production:** go back to the first window and press **Ctrl+C**. Reload the browser: the site is gone. It also dies if you close PuTTY or the server reboots. Step 8 fixes all three.

**7f. Remove the temporary 8501 rule** in the security group (same screen as 7a > **Delete** the 8501 row > **Save rules**).

## Step 8 - Run it as a service on port 80 (production)

**Why port 80?** Browsers use port 80 for `http://` when you don't type a port, so users just open `http://<public-ip>`.
**Why a systemd service?** systemd is Linux's built-in process manager: it starts the app at boot, restarts it if it crashes, keeps it running after you log out, and collects its logs.
**Why not run as root?** Ports below 1024 normally need root. Instead we give this one service the single permission it needs (`CAP_NET_BIND_SERVICE`) and keep it running as the normal `ubuntu` user.

**8a. Create the service file** (paste the whole block at once):

```bash
sudo tee /etc/systemd/system/banking-crag.service > /dev/null <<'EOF'
[Unit]
Description=Banking CRAG Streamlit app
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=ubuntu
WorkingDirectory=/home/ubuntu/banking-crag/app
Environment=PYTHONUNBUFFERED=1
ExecStart=/home/ubuntu/banking-crag/.venv/bin/streamlit run streamlit_app.py --server.port 80 --server.address 0.0.0.0 --server.headless true --browser.gatherUsageStats false
Restart=always
RestartSec=5
AmbientCapabilities=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
```

| Line | Meaning |
|---|---|
| `User=ubuntu` | run as the normal user, not root |
| `WorkingDirectory=...app` | start inside `app/`, where `streamlit_app.py` and `.env` live |
| `ExecStart=.../.venv/bin/streamlit ...` | the same command as Step 7b, using the venv's Streamlit, on **port 80** |
| `Restart=always` | if it crashes, start it again after `RestartSec=5` seconds |
| `AmbientCapabilities=CAP_NET_BIND_SERVICE` | the one permission needed to listen on port 80 |
| `WantedBy=multi-user.target` | start at boot |

**8b. Load, enable and start it:**

```bash
sudo systemctl daemon-reload                     # read the new service file
sudo systemctl enable --now banking-crag         # start now AND at every boot
sudo systemctl status banking-crag --no-pager    # look for: Active: active (running)
```

**8c. Check it locally on the server:**

```bash
ss -ltnp | grep ':80 '                           # 0.0.0.0:80 = listening on all interfaces, port 80
curl -s http://127.0.0.1/_stcore/health; echo    # ok
```

**8d. Open `http://<public-ip>`** in your browser (`http`, no port number). Port 80 was already allowed in Part C.

Close PuTTY: the app keeps running. Reboot the instance: it comes back by itself.

---

## Day-2 commands

| Task | Command |
|---|---|
| Is it running? | `sudo systemctl status banking-crag --no-pager` |
| Live logs (Ctrl+C to stop) | `sudo journalctl -u banking-crag -f` |
| Restart (e.g. after editing `app/.env`) | `sudo systemctl restart banking-crag` |
| Deploy new code after `git push` | `cd ~/banking-crag && git pull && .venv/bin/pip install -r app/requirements.txt && sudo systemctl restart banking-crag` |
| Stop / start | `sudo systemctl stop banking-crag` / `sudo systemctl start banking-crag` |
| Remove the service | `sudo systemctl disable --now banking-crag && sudo rm /etc/systemd/system/banking-crag.service && sudo systemctl daemon-reload` |

## Troubleshooting - check from the inside out

When the browser can't open the app, test each layer from the server outwards. The first one that fails is the problem.

| Check (in PuTTY) | Good result | If it fails |
|---|---|---|
| `sudo systemctl status banking-crag --no-pager` | `active (running)` | `sudo journalctl -u banking-crag -n 50 --no-pager` shows the Python error (usually a value in `app/.env`) |
| `ss -ltnp \| grep ':80 '` | `0.0.0.0:80` | listening on `127.0.0.1` only? the `--server.address 0.0.0.0` flag is missing from `ExecStart` |
| `curl -s http://127.0.0.1/_stcore/health` | `ok` | the app is still starting (wait 10 s) or crashed (see logs) |
| From **your PC**: open `http://<public-ip>` | the app loads | security group has no **HTTP 80 / Anywhere** rule, you typed `https://`, or the public IP changed after a stop/start (Step 1 shows the current one) |
| App loads but answers fail | answer shown | run the Step 6 test question: the error names EURI, Qdrant or LangSmith |
