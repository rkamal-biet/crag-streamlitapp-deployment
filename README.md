# Banking CRAG - Streamlit app on AWS EC2 (free tier)

A **Corrective RAG (CRAG)** banking-policy assistant (EURI models + Qdrant Cloud + LangGraph + LangSmith), served as a **Streamlit** app on **one free-tier EC2 instance**.

**Flow:** Question → Retrieve → Grade Documents → Correct/Rewrite → Retrieve Again → Generate → Validate

## Repository layout

```
banking-crag/
├── notebook/                         # the teaching notebook (source of truth)
│   ├── Banking_CRAG_EURI_Qdrant.ipynb
│   └── .env.example
├── app/                              # the Streamlit app, exactly as the notebook's section 19 writes it
│   ├── crag_pipeline.py              # CRAG pipeline (byte-for-byte from the notebook)
│   ├── streamlit_app.py              # UI (byte-for-byte from the notebook)
│   ├── requirements.txt              # same pinned versions as the notebook's install cell
│   ├── requirements-dev.txt          # + pytest
│   ├── .env.example
│   └── tests/                        # offline tests (no keys needed)
└── deployment/
    ├── ec2/                          # server-side files used by BOTH options
    │   ├── setup_server.sh           # packages, swap, venv, systemd service on port 80, smoke test
    │   ├── bootstrap.sh              # clone/update repo + install app/.env (used by Option 1)
    │   ├── banking-crag.service      # systemd unit template
    │   └── smoke_test.py             # live check against EURI + Qdrant + LangSmith
    ├── option1-automated/            # Windows PowerShell: provision + deploy in one command
    │   └── README.md
    └── option2-manual/               # AWS console + PuTTY, step by step
        └── README.md
```

The app is **not re-written**: `app/crag_pipeline.py` and `app/streamlit_app.py` are exactly what the notebook's `%%writefile` cells produce, and `app/tests/test_notebook_parity.py` fails if they ever drift.

## Run it locally (development)

```
cd app
python -m venv .venv
.venv\Scripts\activate                 # macOS/Linux: source .venv/bin/activate
pip install -r requirements-dev.txt
copy .env.example .env                 # macOS/Linux: cp .env.example .env   -> fill in your keys
streamlit run streamlit_app.py         # http://localhost:8501
pytest                                 # offline tests: notebook parity, CRAG routing, UI
```

Use a **fresh virtual environment**. An environment that also has the old LangChain 0.3.x packages gets downgraded and LangSmith tracing fails (the app detects this and tells you).
Leave `QDRANT_URL` empty for an in-memory Qdrant in local development.

## Deploy to AWS (production)

Both options produce the same server: **Ubuntu 24.04 on t3.micro**, the app running as a `systemd` service on **port 80** (auto-restart, starts on boot), reachable at `http://<public-ip>`.

| | Option 1 - Automated | Option 2 - Manual |
|---|---|---|
| You do | fill 2 config files, run `deploy.cmd` | click through the AWS console, log in with PuTTY, run 1 script |
| AWS resources | key pair, security group, EC2 instance (default VPC) | same |
| Time | ~10 min | ~30-40 min |
| Guide | [deployment/option1-automated/README.md](deployment/option1-automated/README.md) | [deployment/option2-manual/README.md](deployment/option2-manual/README.md) |

**Cost:** on the AWS free tier the instance, its 16 GB disk and its public IPv4 address stay free while you run **one** instance. Delete everything when you're done (`destroy.cmd`, or Option 2 Part H).

## Before your first push to GitHub

```
git init -b main
git add .
git status        # make sure NO .env, .pem, .ppk or config.psd1 file is listed
git commit -m "Banking CRAG app"
git remote add origin https://github.com/<your-user>/<your-repo>.git
git push -u origin main
```

`.gitignore` keeps secrets out; `.gitattributes` keeps the Linux scripts with LF line endings even when you clone on Windows.
