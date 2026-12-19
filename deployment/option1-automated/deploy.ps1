<#
.SYNOPSIS
  Provisions a free-tier EC2 instance and deploys the Banking CRAG Streamlit app to it.

.DESCRIPTION
  1. Checks tools, config, app\.env and your AWS credentials.
  2. Provisions (re-uses anything that already exists, so it is safe to re-run):
       default VPC -> key pair -> security group (80 for the app, 22 for your IP only)
       -> one Ubuntu 24.04 EC2 instance (t3.micro, 16 GB gp3, IMDSv2, standard CPU credits).
  3. Deploys over SSH: copies app\.env + bootstrap.sh, clones your Git repo on the server,
     runs deployment/ec2/setup_server.sh (venv, systemd service on port 80, live smoke test).
  4. Checks http://<public-ip>/_stcore/health from your machine and prints the app URL.

.EXAMPLE
  .\deploy.ps1                 # first deploy, or provision + redeploy
  .\deploy.ps1 -DeployOnly     # after pushing code changes: update the existing server only
  .\deploy.ps1 -ProvisionOnly  # create the AWS resources but don't deploy yet
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = '',     # default: config.psd1 next to this script
    [switch]$ProvisionOnly,
    [switch]$DeployOnly,
    [string]$TargetHost = ''      # advanced: deploy to this host instead of the instance found by tag
)

# Windows PowerShell 5.1 can leave $PSScriptRoot empty inside param() defaults, so resolve the
# script folder here (after param) and use $here everywhere.
$here = $PSScriptRoot
if (-not $here) { $here = Split-Path -Parent $MyInvocation.MyCommand.Path }
if (-not $ConfigPath) { $ConfigPath = Join-Path $here 'config.psd1' }

. (Join-Path $here 'common.ps1')

$cfg = Read-Config $ConfigPath
$stateDir = Get-StateDir
$keyName = "$($cfg.NamePrefix)-key"
$keyPath = Join-Path $stateDir "$keyName.pem"
$sgName = "$($cfg.NamePrefix)-sg"
$appName = "$($cfg.NamePrefix)-app"
$repoRoot = (Resolve-Path (Join-Path $here '..\..')).Path

# ------------------------------------------------------------------ 0. prerequisites
Write-Step '0. Checking prerequisites'
foreach ($tool in 'ssh', 'scp') {
    if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
        throw "$tool not found. Enable Windows 'OpenSSH Client': Settings > System > Optional features > Add a feature > OpenSSH Client."
    }
}
$envFile = Join-Path $here $cfg.AppEnvFile
if (-not (Test-Path -LiteralPath $envFile)) {
    throw "App secrets file not found: $envFile`nCopy app\.env.example to app\.env and fill in your EURI / Qdrant / LangSmith values."
}
$envText = Get-Content -LiteralPath $envFile -Raw
if ($envText -notmatch '(?m)^EURI_API_KEY=\S+') { throw "EURI_API_KEY is empty in $envFile" }
if ($envText -notmatch '(?m)^QDRANT_URL=\S+') { Write-Note 'QDRANT_URL is empty in app\.env: the server will use in-memory Qdrant (data lost on restart).' }
$tokenFile = ''
if ($cfg.GitTokenFile) {
    $tokenFile = Join-Path $here $cfg.GitTokenFile
    if (-not (Test-Path -LiteralPath $tokenFile)) { $tokenFile = $cfg.GitTokenFile }
    if (-not (Test-Path -LiteralPath $tokenFile)) { throw "GitTokenFile not found: $($cfg.GitTokenFile)" }
}
Write-Ok "ssh/scp found, app secrets: $envFile"

Initialize-AwsCredentials -Cfg $cfg

# ------------------------------------------------------------------ 1. provision
function Invoke-Provision {
    Write-Step "1. Provisioning AWS resources in $($cfg.Region)"

    # Instance type: confirm it is free-tier eligible for THIS account (rules differ by account age).
    $eligible = Invoke-Aws -AllowFail -Arguments @('ec2', 'describe-instance-types',
        '--filters', 'Name=free-tier-eligible,Values=true', '--query', 'InstanceTypes[].InstanceType')
    if ($null -eq $eligible) {
        Write-Note "Couldn't check free-tier eligibility ($($script:LastAwsError.Trim())). Continuing with $($cfg.InstanceType)."
    } elseif (@($eligible) -contains $cfg.InstanceType) {
        Write-Ok "$($cfg.InstanceType) is free-tier eligible on this account."
    } else {
        Write-Note "$($cfg.InstanceType) is NOT free-tier eligible on this account (eligible: $(@($eligible) -join ', '))."
        $answer = Read-Host '    Continue anyway and accept possible charges? (yes/no)'
        if ($answer -ne 'yes') { throw 'Stopped. Set InstanceType in config.psd1 to one of the eligible types.' }
    }

    # AMI: latest official Ubuntu 24.04 LTS (published by Canonical) unless one is pinned in config.
    $ami = $cfg.AmiId
    if (-not $ami) {
        $param = Invoke-Aws -AllowFail -Arguments @('ssm', 'get-parameter', '--name',
            '/aws/service/canonical/ubuntu/server/24.04/stable/current/amd64/hvm/ebs-gp3/ami-id')
        if ($param) { $ami = $param.Parameter.Value }
        else {
            $ami = Invoke-Aws -Arguments @('ec2', 'describe-images', '--owners', '099720109477',
                '--filters', 'Name=name,Values=ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-server-*',
                '--query', 'sort_by(Images, &CreationDate)[-1].ImageId')
        }
        if (-not $ami) { throw "Couldn't find an Ubuntu 24.04 AMI in $($cfg.Region). Set AmiId in config.psd1." }
    }
    Write-Ok "AMI: $ami"

    # Default VPC (free). Created if the account has none.
    $vpcId = Invoke-Aws -Arguments @('ec2', 'describe-vpcs', '--filters', 'Name=isDefault,Values=true', '--query', 'Vpcs[0].VpcId')
    if (-not $vpcId) {
        Write-Note 'No default VPC in this region; creating one (free).'
        $vpcId = (Invoke-Aws -Arguments @('ec2', 'create-default-vpc')).Vpc.VpcId
    }
    Write-Ok "Default VPC: $vpcId"

    # Key pair (private key saved only on this machine, in .state\).
    $existingKey = Invoke-Aws -AllowFail -Arguments @('ec2', 'describe-key-pairs', '--key-names', $keyName)
    if ($existingKey) {
        if (-not (Test-Path -LiteralPath $keyPath)) {
            throw "Key pair '$keyName' exists in AWS but its private key isn't in $keyPath.`nRun .\destroy.ps1 (or delete the key pair in the EC2 console) and deploy again."
        }
        Write-Ok "Key pair: $keyName (re-used)"
    } else {
        $material = Invoke-Aws -Arguments @('ec2', 'create-key-pair', '--key-name', $keyName, '--key-type', 'rsa',
            '--key-format', 'pem', '--tag-specifications', "ResourceType=key-pair,Tags=[{Key=Project,Value=$($cfg.NamePrefix)}]",
            '--query', 'KeyMaterial')
        [System.IO.File]::WriteAllText($keyPath, ($material -replace "`r", '') + "`n")
        Write-Ok "Key pair: $keyName (created, private key saved to $keyPath)"
    }
    # OpenSSH refuses private keys that other users can read: keep access for you only.
    if (Test-OnWindows) {
        Invoke-Native -Exe 'icacls' -Arguments @($keyPath, '/inheritance:r', '/grant:r', "$($env:USERNAME):(F)") | Out-Null
    } else {
        & chmod 600 $keyPath
    }

    # Security group: app on 80 for AllowedHttpCidr, SSH on 22 for your IP only.
    $sgId = Invoke-Aws -Arguments @('ec2', 'describe-security-groups', '--filters', "Name=group-name,Values=$sgName",
        "Name=vpc-id,Values=$vpcId", '--query', 'SecurityGroups[0].GroupId')
    if (-not $sgId) {
        $sgId = (Invoke-Aws -Arguments @('ec2', 'create-security-group', '--group-name', $sgName, '--vpc-id', $vpcId,
            '--description', 'Banking CRAG Streamlit app: HTTP 80 + SSH 22 from deployer',
            '--tag-specifications', "ResourceType=security-group,Tags=[{Key=Name,Value=$sgName},{Key=Project,Value=$($cfg.NamePrefix)}]")).GroupId
        Write-Ok "Security group: $sgId (created)"
    } else {
        Write-Ok "Security group: $sgId (re-used)"
    }
    $sshCidr = $cfg.AllowedSshCidr
    if ($sshCidr -eq 'auto') {
        $myIp = (Invoke-RestMethod -Uri 'https://checkip.amazonaws.com' -TimeoutSec 15).ToString().Trim()
        $sshCidr = "$myIp/32"
    }
    foreach ($rule in @(@{ Port = 80; Cidr = $cfg.AllowedHttpCidr; Desc = 'app-http' }, @{ Port = 22; Cidr = $sshCidr; Desc = 'ssh-from-deployer' })) {
        $perm = "IpProtocol=tcp,FromPort=$($rule.Port),ToPort=$($rule.Port),IpRanges=[{CidrIp=$($rule.Cidr),Description=$($rule.Desc)}]"
        $added = Invoke-Aws -AllowFail -Arguments @('ec2', 'authorize-security-group-ingress', '--group-id', $sgId, '--ip-permissions', $perm)
        if ($added -or $script:LastAwsError -match 'Duplicate') { Write-Ok "Inbound port $($rule.Port) open for $($rule.Cidr)" }
        else { throw "Couldn't open port $($rule.Port):`n$($script:LastAwsError)" }
    }

    # The instance (one, tagged). Re-used if it exists; started if stopped.
    $instances = Get-AppInstances -Cfg $cfg
    if ($instances.Count -gt 0) {
        $inst = $instances[0]
        Write-Ok "Instance: $($inst.InstanceId) (re-used, $($inst.State.Name))"
        if ($inst.State.Name -in @('stopped', 'stopping')) {
            if ($inst.State.Name -eq 'stopping') { Invoke-Aws -Arguments @('ec2', 'wait', 'instance-stopped', '--instance-ids', $inst.InstanceId) | Out-Null }
            Invoke-Aws -Arguments @('ec2', 'start-instances', '--instance-ids', $inst.InstanceId) | Out-Null
            Write-Ok 'Starting it...'
        }
        $instanceId = $inst.InstanceId
    } else {
        $run = Invoke-Aws -Arguments @('ec2', 'run-instances',
            '--image-id', $ami,
            '--instance-type', $cfg.InstanceType,
            '--key-name', $keyName,
            '--security-group-ids', $sgId,
            '--count', '1',
            '--block-device-mappings', "DeviceName=/dev/sda1,Ebs={VolumeSize=$($cfg.VolumeSizeGb),VolumeType=gp3,DeleteOnTermination=true}",
            '--metadata-options', 'HttpTokens=required,HttpEndpoint=enabled',
            '--credit-specification', 'CpuCredits=standard',
            '--tag-specifications', "ResourceType=instance,Tags=[{Key=Name,Value=$appName},{Key=Project,Value=$($cfg.NamePrefix)}]",
            "ResourceType=volume,Tags=[{Key=Name,Value=$appName},{Key=Project,Value=$($cfg.NamePrefix)}]")
        $instanceId = $run.Instances[0].InstanceId
        Write-Ok "Instance: $instanceId (launched: $($cfg.InstanceType), $($cfg.VolumeSizeGb) GB gp3)"
    }

    Write-Host '    Waiting for the instance to pass its status checks (usually 2-4 minutes)...'
    Invoke-Aws -Arguments @('ec2', 'wait', 'instance-running', '--instance-ids', $instanceId) | Out-Null
    Invoke-Aws -Arguments @('ec2', 'wait', 'instance-status-ok', '--instance-ids', $instanceId) | Out-Null
    $ip = Invoke-Aws -Arguments @('ec2', 'describe-instances', '--instance-ids', $instanceId,
        '--query', 'Reservations[0].Instances[0].PublicIpAddress')
    if (-not $ip) { throw "Instance $instanceId has no public IP. Check that the default subnet auto-assigns public IPs." }
    Write-Ok "Instance ready. Public IP: $ip"

    $state = [ordered]@{ InstanceId = $instanceId; PublicIp = $ip; Region = $cfg.Region; SecurityGroupId = $sgId; KeyName = $keyName; UpdatedAt = (Get-Date).ToString('s') }
    ($state | ConvertTo-Json) | Set-Content -LiteralPath (Join-Path $stateDir 'deployment.json') -Encoding UTF8
    return $ip
}

# ------------------------------------------------------------------ 2. deploy
function Wait-ForPort([string]$HostName, [int]$Port, [int]$TimeoutSec) {
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        $client = New-Object System.Net.Sockets.TcpClient
        try {
            $task = $client.ConnectAsync($HostName, $Port)
            if ($task.Wait(3000) -and $client.Connected) { return $true }
        } catch { } finally { $client.Dispose() }
        Start-Sleep -Seconds 3
    }
    return $false
}

function Invoke-Deploy([string]$HostName) {
    Write-Step "2. Deploying to $HostName over SSH"
    if (-not (Test-Path -LiteralPath $keyPath)) { throw "Private key not found: $keyPath. Run .\deploy.ps1 without -DeployOnly first." }
    if (-not (Wait-ForPort -HostName $HostName -Port 22 -TimeoutSec 180)) { throw "SSH port 22 on $HostName isn't reachable. Is your current IP allowed? Re-run .\deploy.ps1 (it refreshes the rule)." }

    $sshOpts = @('-i', $keyPath, '-o', 'StrictHostKeyChecking=accept-new', '-o', "UserKnownHostsFile=$(Join-Path $stateDir 'known_hosts')",
                 '-o', 'ConnectTimeout=20', '-o', 'BatchMode=yes', '-o', 'ServerAliveInterval=30')
    $target = "ubuntu@$HostName"

    $files = @((Join-Path $repoRoot 'deployment\ec2\bootstrap.sh'), $envFile)
    $remoteArgs = "'$($cfg.GitRepoUrl)' '$($cfg.GitBranch)' /tmp/crag-app.env"
    Invoke-Native -Exe 'scp' -Arguments ($sshOpts + @($files[0], "${target}:/tmp/crag-bootstrap.sh")) | Out-Null
    Invoke-Native -Exe 'scp' -Arguments ($sshOpts + @($files[1], "${target}:/tmp/crag-app.env")) | Out-Null
    if ($tokenFile) {
        Invoke-Native -Exe 'scp' -Arguments ($sshOpts + @($tokenFile, "${target}:/tmp/crag-git-token")) | Out-Null
        $remoteArgs += ' /tmp/crag-git-token'
    }
    Write-Ok 'Copied bootstrap.sh and app\.env to the server (over SSH, never stored in AWS).'

    Write-Host '    Running the server setup (first run: ~3-6 minutes on t3.micro)...' -ForegroundColor Gray
    $remote = "chmod 600 /tmp/crag-app.env; sed -i 's/\r`$//' /tmp/crag-bootstrap.sh; bash /tmp/crag-bootstrap.sh $remoteArgs"
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { & ssh @sshOpts $target $remote; $code = $LASTEXITCODE } finally { $ErrorActionPreference = $previous }
    if ($code -ne 0) { throw "Server setup failed (exit $code). Read the messages above; fix and re-run: .\deploy.ps1 -DeployOnly" }

    Write-Step '3. Checking the app from this machine'
    $url = "http://$HostName"
    for ($i = 1; $i -le 20; $i++) {
        try {
            $health = Invoke-WebRequest -Uri "$url/_stcore/health" -UseBasicParsing -TimeoutSec 10
            if ($health.Content -match 'ok') { Write-Ok "Health check OK: $url/_stcore/health"; return $url }
        } catch { Start-Sleep -Seconds 5 }
    }
    throw "The server is set up but $url isn't reachable from here. Check the security group allows port 80 from your IP."
}

# ------------------------------------------------------------------ run
if ($ProvisionOnly -and $DeployOnly) { throw 'Use -ProvisionOnly or -DeployOnly, not both.' }

$hostName = $TargetHost
if (-not $DeployOnly) {
    $hostName = Invoke-Provision
}
if ($ProvisionOnly) {
    Write-Host "`nProvisioning done. Deploy with: .\deploy.ps1 -DeployOnly" -ForegroundColor Green
    return
}
if (-not $hostName) {
    $instances = Get-AppInstances -Cfg $cfg
    if ($instances.Count -eq 0) { throw "No '$appName' instance found. Run .\deploy.ps1 without -DeployOnly." }
    $hostName = $instances[0].PublicIpAddress
    if (-not $hostName) { throw "Instance $($instances[0].InstanceId) is $($instances[0].State.Name) and has no public IP. Run .\deploy.ps1 to start it." }
}

$appUrl = Invoke-Deploy -HostName $hostName
Write-Host "`n============================================================" -ForegroundColor Green
Write-Host " Banking CRAG app is live:  $appUrl" -ForegroundColor Green
Write-Host " SSH (troubleshooting):     ssh -i `"$keyPath`" ubuntu@$hostName" -ForegroundColor Green
Write-Host " Update after a git push:   .\deploy.ps1 -DeployOnly" -ForegroundColor Green
Write-Host " Delete everything:         .\destroy.ps1" -ForegroundColor Green
Write-Host '============================================================' -ForegroundColor Green
