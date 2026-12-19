# Option 2 - Manual deployment (AWS console + PuTTY)

You create each AWS resource by hand in the AWS console, log in to the server with **PuTTY**, and run one setup script.
Total time: about 30-40 minutes the first time.

**What you'll create (the bare minimum):**

| # | AWS resource | Why | Cost on free tier |
|---|---|---|---|
| 1 | Key pair (`.ppk`) | lets PuTTY log in | free |
| 2 | Security group | firewall: port 80 (app) for everyone, port 22 (SSH) for your IP only | free |
| 3 | EC2 instance: Ubuntu 24.04, `t3.micro`, 16 GB gp3 | runs the app | free (750 h/month) |

It uses the **default VPC** that every AWS account has, plus the instance's own public IP (no Elastic IP, load balancer or NAT gateway).

Before you start, push this repo to GitHub (see the root `README.md`) and have your EURI, Qdrant Cloud and LangSmith keys ready.

---

## Part A - Prepare the AWS account (one time)

1. Sign in at https://console.aws.amazon.com. Preferably use an **IAM user with admin or EC2 access**, not the root user.
2. **Pick a region** (top-right corner), e.g. **Asia Pacific (Mumbai) ap-south-1**. Create **everything below in this same region**.
3. *(Recommended, free)* **Billing and Cost Management > Budgets > Create budget > Use a template > Zero spend budget**, with your email. You get an email if anything ever starts costing money.

## Part B - Create a key pair for PuTTY

1. Open **EC2** > left menu **Network & Security > Key Pairs** > **Create key pair**.
2. Name: `banking-crag-key` · Key pair type: **RSA** · Private key file format: **.ppk** (for PuTTY).
3. **Create key pair**. The browser downloads `banking-crag-key.ppk`. Keep it safe: AWS can't give it to you again.

## Part C - Create the security group

1. **EC2 > Network & Security > Security Groups > Create security group**.
2. Name: `banking-crag-sg` · Description: `Banking CRAG app` · VPC: the **default** VPC.
3. **Inbound rules > Add rule** twice:

| Type | Port | Source | Description |
|---|---|---|---|
| SSH | 22 | **My IP** | PuTTY from my PC only |
| HTTP | 80 | **Anywhere-IPv4** (0.0.0.0/0) | the web app |

4. Leave **Outbound rules** as they are (all traffic) > **Create security group**.

## Part D - Launch the EC2 instance

**EC2 > Instances > Launch instances**, then fill in:

| Section | Value |
|---|---|
| Name | `banking-crag-app` |
| Application and OS Images | **Ubuntu** > **Ubuntu Server 24.04 LTS (HVM), SSD Volume Type** (shows *Free tier eligible*), Architecture **64-bit (x86)** |
| Instance type | **t3.micro** (shows *Free tier eligible*). Older accounts may also see t2.micro as eligible; t3.micro works for both. |
| Key pair (login) | `banking-crag-key` |
| Network settings > **Edit** | VPC: default · Subnet: *No preference* · **Auto-assign public IP: Enable** · Firewall: **Select existing security group** > `banking-crag-sg` |
| Configure storage | **16** GiB **gp3** |
| Advanced details | **Credit specification: Standard** (stops t3 "unlimited" burst charges) · **Metadata version: V2 only (token required)** |

Click **Launch instance**, then **View all instances**. Wait until **Instance state = Running** and **Status check = 2/2 checks passed** (2-4 minutes).
Select the instance and copy its **Public IPv4 address** (e.g. `13.233.10.20`).

## Part E - Log in with PuTTY

1. Install PuTTY from https://www.putty.org (includes PuTTYgen).
2. Open **PuTTY**:
   - **Session > Host Name:** `ubuntu@<Public IPv4 address>` · Port `22` · Connection type **SSH**
   - **Connection > SSH > Auth > Credentials > Private key file for authentication:** **Browse** > `banking-crag-key.ppk`
   - Back to **Session**: type `banking-crag` under *Saved Sessions* > **Save** (next time just double-click it)
3. Click **Open** > **Accept** the host-key warning (first connection only).
4. You should see a prompt like `ubuntu@ip-172-31-...:~$`.

> Downloaded a `.pem` instead? Open **PuTTYgen** > **Load** the `.pem` (choose *All files*) > **Save private key** as `.ppk`.

## Part F - Deploy the app (on the server, in PuTTY)

Copy each block, right-click in PuTTY to paste, press Enter.

**1. Get the code**

```bash
git clone https://github.com/<your-user>/<your-repo>.git banking-crag
cd banking-crag
```
*Private repo:* Git asks for a username and password. Enter your GitHub username, and as the password a **GitHub token** with read-only *Contents* access (GitHub no longer accepts account passwords).

**2. Create the secrets file**

```bash
cp app/.env.example app/.env
nano app/.env
```
Fill in `EURI_API_KEY`, `QDRANT_URL`, `QDRANT_API_KEY`, `LANGSMITH_API_KEY` (keep `LANGSMITH_AGENT_ID=crag-agent-tracing` and `LANGSMITH_AGENT_ENVIRONMENT=production`). Write each value right after `=`, no comment after it.
Save in nano: **Ctrl+O**, **Enter**, then exit with **Ctrl+X**.

**3. Run the setup script**

```bash
bash deployment/ec2/setup_server.sh
```

It prints 7 steps (about 4-6 minutes on t3.micro):

```
==> 1/7 Checking app/.env                       file present, permissions locked to 600
==> 2/7 Installing OS packages                  python3-venv, git, curl
==> 3/7 Making sure there is swap space         adds 2 GiB swap (t3.micro has 1 GiB RAM)
==> 4/7 Creating the virtual environment        installs app/requirements.txt (same pins as the notebook)
==> 5/7 Validating app/.env                     the app's own config + LangSmith checks
==> 6/7 Installing and (re)starting the service systemd service "banking-crag" on port 80 + health check
==> 7/7 Live smoke test                         1 real question via EURI + Qdrant (+ LangSmith trace link)
Deployment complete.
  App URL : http://<public-ip>
```

**4. Open the app:** `http://<Public IPv4 address>` in your browser (http, not https).

## Part G - Operate the server

| Task | Command (in PuTTY) |
|---|---|
| App status | `sudo systemctl status banking-crag` |
| Live logs | `sudo journalctl -u banking-crag -f` (Ctrl+C to stop) |
| Restart the app | `sudo systemctl restart banking-crag` |
| Deploy new code after `git push` | `cd ~/banking-crag && git pull && bash deployment/ec2/setup_server.sh` |
| Change a key | `nano ~/banking-crag/app/.env`, then `sudo systemctl restart banking-crag` |
| Full production check (notebook's 3 tests) | `cd ~/banking-crag/app && ../.venv/bin/python ../deployment/ec2/smoke_test.py --full` |

The service starts automatically when the instance boots.
**Stopping** the instance (EC2 > Instance state > Stop) pauses it. On **Start** it gets a **new public IP**: update the PuTTY session's host name and use the new address in the browser.

## Part H - Delete everything (stop all charges)

In this order, in the same region:

1. **EC2 > Instances** > select `banking-crag-app` > **Instance state > Terminate (delete) instance** (its 16 GB disk is deleted with it). Wait for *Terminated*.
2. **EC2 > Security Groups** > `banking-crag-sg` > **Actions > Delete security groups**.
3. **EC2 > Key Pairs** > `banking-crag-key` > **Actions > Delete**, and delete the `.ppk` from your PC.

Your Qdrant Cloud collection, LangSmith traces and GitHub repo are not affected.

## Troubleshooting

| Symptom | Fix |
|---|---|
| PuTTY: *Connection timed out* | instance not running yet, wrong IP, or your IP changed: **Security group > Edit inbound rules > SSH > Source: My IP** |
| PuTTY: *No supported authentication methods* / *Server refused our key* | user must be `ubuntu`, and the `.ppk` must be set under *Connection > SSH > Auth > Credentials* |
| Script: `app/.env is missing` | do step F.2 |
| Script stops at **5/7** with a config error | the message names the bad value (e.g. LangSmith agent settings, old package versions); fix `app/.env`, re-run the script |
| Script stops at **7/7 smoke test** | the app runs, but a real call failed. The message shows EURI, Qdrant or LangSmith: check that key/URL |
| Browser can't open the app | use `http://`; security group must allow **HTTP 80** from Anywhere; check `sudo systemctl status banking-crag` |
