# Shared helpers for deploy.ps1 and destroy.ps1. Works in Windows PowerShell 5.1 and PowerShell 7.

$ErrorActionPreference = 'Stop'

# These come from PowerShell's standard Utility module. If it didn't load, the session inherited
# another PowerShell's module path (e.g. started from PowerShell 7): stop with a clear fix.
foreach ($needed in 'ConvertFrom-Json', 'ConvertTo-Json', 'Invoke-WebRequest', 'Invoke-RestMethod') {
    if (-not (Get-Command $needed -ErrorAction SilentlyContinue)) {
        throw "PowerShell cmdlet '$needed' is not available in this session. Run deploy.cmd / destroy.cmd (they reset the module path), or open 'Windows PowerShell' from the Start menu and run .\deploy.ps1 there."
    }
}
# Windows PowerShell 5.1 may default to old TLS versions; AWS endpoints need TLS 1.2+.
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

function Write-Step([string]$Message) { Write-Host "`n==> $Message" -ForegroundColor Cyan }
function Write-Ok([string]$Message)   { Write-Host "    $Message" -ForegroundColor Green }
function Write-Note([string]$Message) { Write-Host "    $Message" -ForegroundColor Yellow }

function Test-OnWindows {
    # $IsWindows doesn't exist in Windows PowerShell 5.1 (which only runs on Windows).
    return ($PSVersionTable.PSEdition -eq 'Desktop') -or ((Get-Variable IsWindows -ErrorAction SilentlyContinue) -and $IsWindows)
}

function Invoke-Native {
    # Runs an external program, returns its stdout, throws with stderr if it fails.
    # (Windows PowerShell 5.1 turns native stderr into errors when ErrorActionPreference=Stop,
    #  so we relax it only around the call and check the exit code ourselves.)
    param([string]$Exe, [string[]]$Arguments, [switch]$AllowFail)
    $errFile = [System.IO.Path]::GetTempFileName()
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $Exe @Arguments 2> $errFile
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previous
    }
    $err = (Get-Content -LiteralPath $errFile -Raw -ErrorAction SilentlyContinue)
    Remove-Item -LiteralPath $errFile -Force -ErrorAction SilentlyContinue
    if ($null -eq $err) { $err = '' }
    if ($code -ne 0 -and -not $AllowFail) {
        throw "'$Exe $($Arguments -join ' ')' failed (exit $code):`n$err"
    }
    return [pscustomobject]@{ Out = (($out | ForEach-Object { "$_" }) -join "`n"); Code = $code; Err = "$err" }
}

function Read-Config([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) {
        throw "Config file not found: $Path`nCopy config.example.psd1 to config.psd1 and fill it in."
    }
    # Parse the .psd1 as data only (no commands or variables allowed), without Import-PowerShellDataFile,
    # which is missing when Windows PowerShell inherits PowerShell 7's module path.
    $text = [System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $Path).Path)
    $block = [scriptblock]::Create($text)
    $block.CheckRestrictedLanguage([string[]]@(), [string[]]@(), $false)
    $cfg = & $block
    if ($cfg -isnot [hashtable]) { throw "$Path must contain a single @{ ... } block." }
    foreach ($key in 'AwsProfile', 'Region', 'InstanceType', 'NamePrefix', 'GitRepoUrl', 'GitBranch', 'AppEnvFile') {
        if (-not $cfg[$key]) { throw "config.psd1: '$key' is empty." }
    }
    if ($cfg.GitRepoUrl -like '*<your-user>*') { throw "config.psd1: set GitRepoUrl to your repository." }
    if (-not $cfg.VolumeSizeGb) { $cfg.VolumeSizeGb = 16 }
    if (-not $cfg.AllowedHttpCidr) { $cfg.AllowedHttpCidr = '0.0.0.0/0' }
    if (-not $cfg.AllowedSshCidr) { $cfg.AllowedSshCidr = 'auto' }
    return $cfg
}

# ---- AWS CLI wrapper: always our profile + region, JSON output parsed into objects ----
$script:AwsProfile = $null
$script:AwsRegion = $null
$script:LastAwsError = ''

function Invoke-Aws {
    # With -AllowFail a failed call returns $null and leaves the error text in $script:LastAwsError.
    param([string[]]$Arguments, [switch]$AllowFail)
    $all = $Arguments + @('--profile', $script:AwsProfile, '--region', $script:AwsRegion, '--output', 'json')
    $r = Invoke-Native -Exe 'aws' -Arguments $all -AllowFail:$AllowFail
    $script:LastAwsError = $r.Err
    if ($r.Code -ne 0) { return $null }
    if ($r.Out.Trim()) { return ($r.Out | ConvertFrom-Json) }
    return $null
}

function Initialize-AwsCredentials {
    param([hashtable]$Cfg)
    if (-not (Get-Command aws -ErrorAction SilentlyContinue)) {
        throw "AWS CLI not found. Install AWS CLI v2 from https://awscli.amazonaws.com/AWSCLIV2.msi, open a NEW terminal, and re-run."
    }
    $script:AwsProfile = $Cfg.AwsProfile
    $script:AwsRegion = $Cfg.Region

    # 'aws configure get' works in AWS CLI v1 and v2 (list-profiles is v2-only); exit code 1 = not set.
    $existingKeyId = Invoke-Native -Exe 'aws' -Arguments @('configure', 'get', 'aws_access_key_id', '--profile', $Cfg.AwsProfile) -AllowFail
    if ($existingKeyId.Code -ne 0 -or -not $existingKeyId.Out.Trim()) {
        Write-Note "AWS CLI profile '$($Cfg.AwsProfile)' doesn't exist yet. Enter the access key of an IAM user that may manage EC2."
        $keyId = Read-Host '    AWS Access Key ID'
        $secure = Read-Host '    AWS Secret Access Key' -AsSecureString
        $secret = [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure))
        Invoke-Native -Exe 'aws' -Arguments @('configure', 'set', 'aws_access_key_id', $keyId, '--profile', $Cfg.AwsProfile) | Out-Null
        Invoke-Native -Exe 'aws' -Arguments @('configure', 'set', 'aws_secret_access_key', $secret, '--profile', $Cfg.AwsProfile) | Out-Null
        Invoke-Native -Exe 'aws' -Arguments @('configure', 'set', 'region', $Cfg.Region, '--profile', $Cfg.AwsProfile) | Out-Null
        $secret = $null
        Write-Ok "Saved profile '$($Cfg.AwsProfile)' in your AWS CLI credentials file."
    }
    $id = Invoke-Aws -Arguments @('sts', 'get-caller-identity') -AllowFail
    if (-not $id) {
        throw "AWS rejected the credentials of profile '$($Cfg.AwsProfile)':`n$script:LastAwsError`nFix them with: aws configure --profile $($Cfg.AwsProfile)"
    }
    Write-Ok "Signed in to AWS account $($id.Account) as $($id.Arn) (region $($Cfg.Region))"
}

function Get-StateDir {
    $dir = Join-Path $script:here '.state'
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
    return $dir
}

function Get-AppInstances {
    # Instances this tool created that still exist (not terminated).
    param([hashtable]$Cfg)
    $res = Invoke-Aws -Arguments @('ec2', 'describe-instances',
        '--filters', "Name=tag:Name,Values=$($Cfg.NamePrefix)-app",
        'Name=instance-state-name,Values=pending,running,stopping,stopped',
        '--query', 'Reservations[].Instances[]')
    return @($res | Where-Object { $_ })
}
