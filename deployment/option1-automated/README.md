# Option 1 - Automated deployment from Windows (PowerShell)

One command creates the AWS resources and deploys the app:

```
deploy.cmd
```

**What gets created (nothing else):**

| AWS resource | Name | Cost on free tier |
|---|---|---|
| EC2 instance, Ubuntu 24.04, `t3.micro`, 16 GB gp3 disk | `banking-crag-app` | free (750 h/month) |
| Security group: port 80 open to everyone, port 22 open to **your IP only** | `banking-crag-sg` | free |
| Key pair (private key kept only on your PC, in `.state\`) | `banking-crag-key` | free |
| Public IPv4 address of the instance (no Elastic IP) | - | free (750 h/month) |

It uses your account's **default VPC** (created automatically if missing). No load balancer, NAT gateway, Elastic IP, IAM role or extra service is created.

The app's secrets (`app\.env`) are copied to the server **over SSH**. They are never put in AWS user data, Git or the image.

---

## 1. One-time setup on your Windows PC

| Need | How |
|---|---|
| **Windows 10/11** with **Windows PowerShell 5.1** (built in) | nothing to install |
| **OpenSSH Client** (`ssh`, `scp`) | usually built in. Check: open PowerShell, type `ssh -V`. If missing: *Settings > System > Optional features > Add a feature > OpenSSH Client*. |
| **AWS CLI v2** | download and run https://awscli.amazonaws.com/AWSCLIV2.msi, then open a **new** terminal and check `aws --version` |
| **Git** | https://git-scm.com/download/win (to push this repo) |

### Create an AWS access key (don't use the root user)

1. AWS console > **IAM** > **Users** > **Create user**, e.g. `crag-deployer`.
2. **Attach policies directly** > `AmazonEC2FullAccess` (enough for everything this script does).
3. Open the user > **Security credentials** > **Create access key** > *Command Line Interface (CLI)* > copy the **Access key ID** and **Secret access key**.

The first run of `deploy.cmd` asks for these two values and stores them in your AWS CLI profile (`%USERPROFILE%\.aws\credentials`). You can also set it up yourself: `aws configure --profile crag-deploy`.

## 2. Push this repo to GitHub

```
cd <this-repo-folder>
git init -b main
git add .
git commit -m "Banking CRAG app"
git remote add origin https://github.com/<your-user>/<your-repo>.git
git push -u origin main
```

`.gitignore` already keeps `app\.env`, `config.psd1`, keys and `.state\` out of Git. Run `git status` before your first commit: **no `.env` file may appear in the list.**

**Private repo?** Create a GitHub *fine-grained token* with **read-only "Contents"** access to this repo only. Save it in a text file outside the repo (e.g. `C:\secrets\github-token.txt`) and set `GitTokenFile` in `config.psd1`. The token is sent to the server once, used as an HTTP header for `git clone`/`fetch`, and the file is deleted. It's never stored in the server's Git config.

## 3. Fill in the two config files

```
copy app\.env.example app\.env
notepad app\.env
```
Fill in `EURI_API_KEY`, `QDRANT_URL`, `QDRANT_API_KEY`, `LANGSMITH_API_KEY` (and keep `LANGSMITH_AGENT_ID=crag-agent-tracing`, `LANGSMITH_AGENT_ENVIRONMENT=production`). Write each value right after the `=` with no comment after it.

```
cd deployment\option1-automated
copy config.example.psd1 config.psd1
notepad config.psd1
```
Set at least `GitRepoUrl`. Defaults: region `ap-south-1` (Mumbai), `t3.micro`, 16 GB.

## 4. Deploy

From `deployment\option1-automated` (double-clicking `deploy.cmd` also works):

```
.\deploy.cmd
```

What you'll see (about 6-10 minutes the first time):

```
==> 0. Checking prerequisites            tools, app\.env, AWS sign-in
==> 1. Provisioning AWS resources        free-tier check, Ubuntu 24.04 AMI, default VPC,
                                         key pair, security group, EC2 instance, status checks
==> 2. Deploying over SSH                clone repo, install Python packages, systemd service,
                                         live smoke test (1 real question via EURI + Qdrant + LangSmith)
==> 3. Checking the app from this PC     http://<public-ip>/_stcore/health
 Banking CRAG app is live:  http://<public-ip>
```

Open the printed URL in your browser. The first question takes a little longer while the policies are indexed.

> If PowerShell says *"running scripts is disabled on this system"*, use `deploy.cmd` (it runs the script with `-ExecutionPolicy Bypass` for that one run only) instead of `deploy.ps1`.

## 5. Day-2 operations

| Task | Command (in `deployment\option1-automated`) |
|---|---|
| Deploy new code after `git push` | `.\deploy.cmd -DeployOnly` |
| Change `app\.env` values | edit `app\.env`, then `.\deploy.cmd -DeployOnly` |
| Your home/office IP changed (SSH blocked) | `.\deploy.cmd` (re-provisioning only refreshes the SSH rule; nothing is duplicated) |
| SSH into the server | the command printed at the end of the deploy (`ssh -i ...\.state\banking-crag-key.pem ubuntu@<ip>`) |
| App logs | on the server: `sudo journalctl -u banking-crag -f` |
| Restart the app | on the server: `sudo systemctl restart banking-crag` |
| Full production check with the notebook's 3 tests | on the server: `cd ~/banking-crag/app && ../.venv/bin/python ../deployment/ec2/smoke_test.py --full` |
| **Delete everything** (stop all charges) | `.\destroy.cmd` (type `DELETE` to confirm) |

Stopping the instance in the console pauses it. When you start it again it gets a **new public IP**: run `.\deploy.cmd` to refresh and print the new URL.

## 6. Troubleshooting

| Symptom | Fix |
|---|---|
| `... is not recognized` / `cmdlet ... is not available` (e.g. `Import-PowerShellDataFile`) | the session inherited PowerShell 7's module path. Always start with `deploy.cmd` / `destroy.cmd` (they reset it), or open **Windows PowerShell** from the Start menu and run `.\deploy.ps1` there |
| `AWS rejected the credentials` | wrong/disabled key: `aws configure --profile crag-deploy` |
| `t3.micro is NOT free-tier eligible on this account` | the script lists your eligible types; put one in `InstanceType` (pick a `.micro`/`.small`) |
| `Key pair ... exists in AWS but its private key isn't in .state` | you deleted `.state\`: run `.\destroy.cmd`, then deploy again |
| `SSH port 22 ... isn't reachable` | your IP changed or a corporate network blocks port 22: re-run `.\deploy.cmd`, or try another network |
| `Server setup failed` + `app/.env has a problem` | fix the value named in the message in `app\.env`, then `.\deploy.cmd -DeployOnly` |
| Setup fails at **7/7 smoke test** | the service runs, but a real call failed. The message shows which: EURI key/model, Qdrant URL/key, or LangSmith key/agent settings |
| Browser can't open the URL | use `http://` (not https); check `AllowedHttpCidr` in `config.psd1` |

## What the scripts do, file by file

| File | Role |
|---|---|
| `deploy.cmd` / `destroy.cmd` | double-click wrappers that run the `.ps1` files for one run without changing your execution policy |
| `deploy.ps1` | provision (idempotent) + deploy over SSH + external health check |
| `destroy.ps1` | terminate instance, delete security group and key pair, clean `.state\` |
| `common.ps1` | shared helpers (AWS CLI wrapper, credentials prompt) |
| `config.example.psd1` | settings template; your copy `config.psd1` is git-ignored |
| `..\ec2\bootstrap.sh` | runs on the server: clone/update repo, install `app/.env`, call `setup_server.sh` |
| `..\ec2\setup_server.sh` | runs on the server: packages, swap, venv, systemd service on port 80, smoke test |
