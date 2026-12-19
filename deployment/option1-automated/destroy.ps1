<#
.SYNOPSIS
  Deletes everything deploy.ps1 created: the EC2 instance (and its disk), the security group and the key pair.
  Your Qdrant Cloud collection, LangSmith traces and Git repo are NOT touched.

.EXAMPLE
  .\destroy.ps1          # asks for confirmation
  .\destroy.ps1 -Force   # no prompt
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = '',     # default: config.psd1 next to this script
    [switch]$Force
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
$sgName = "$($cfg.NamePrefix)-sg"

Initialize-AwsCredentials -Cfg $cfg

$instances = Get-AppInstances -Cfg $cfg
$sgIds = @(Invoke-Aws -Arguments @('ec2', 'describe-security-groups', '--filters', "Name=group-name,Values=$sgName",
    '--query', 'SecurityGroups[].GroupId') | Where-Object { $_ })
$key = Invoke-Aws -AllowFail -Arguments @('ec2', 'describe-key-pairs', '--key-names', $keyName)

Write-Step "This will permanently delete in $($cfg.Region):"
foreach ($i in $instances) { Write-Host "    - EC2 instance $($i.InstanceId) ($($i.State.Name)) and its disk" }
foreach ($g in $sgIds) { Write-Host "    - security group $g ($sgName)" }
if ($key) { Write-Host "    - key pair $keyName (and the local private key)" }
if ($instances.Count -eq 0 -and $sgIds.Count -eq 0 -and -not $key) { Write-Ok 'Nothing to delete.'; return }

if (-not $Force) {
    $answer = Read-Host "`n    Type DELETE to confirm"
    if ($answer -ne 'DELETE') { Write-Note 'Cancelled. Nothing was deleted.'; return }
}

if ($instances.Count -gt 0) {
    $ids = @($instances | ForEach-Object { $_.InstanceId })
    Invoke-Aws -Arguments (@('ec2', 'terminate-instances', '--instance-ids') + $ids) | Out-Null
    Write-Host '    Terminating instance(s), waiting until they are gone...'
    Invoke-Aws -Arguments (@('ec2', 'wait', 'instance-terminated', '--instance-ids') + $ids) | Out-Null
    Write-Ok "Terminated: $($ids -join ', ')"
}

foreach ($g in $sgIds) {
    # The group can only be deleted once no network interface uses it any more.
    $deleted = $false
    for ($attempt = 1; $attempt -le 12 -and -not $deleted; $attempt++) {
        $r = Invoke-Aws -AllowFail -Arguments @('ec2', 'delete-security-group', '--group-id', $g)
        if ($script:LastAwsError -notmatch 'DependencyViolation') { $deleted = $true } else { Start-Sleep -Seconds 10 }
    }
    if ($script:LastAwsError -and $script:LastAwsError -notmatch 'InvalidGroup.NotFound') {
        Write-Note "Couldn't delete security group ${g}: $($script:LastAwsError.Trim())"
    } else { Write-Ok "Deleted security group $g" }
}

if ($key) {
    Invoke-Aws -Arguments @('ec2', 'delete-key-pair', '--key-name', $keyName) | Out-Null
    Write-Ok "Deleted key pair $keyName"
}
Remove-Item -LiteralPath (Join-Path $stateDir "$keyName.pem") -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath (Join-Path $stateDir 'deployment.json') -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath (Join-Path $stateDir 'known_hosts') -Force -ErrorAction SilentlyContinue

Write-Host "`nAll AWS resources created by deploy.ps1 are deleted. No further EC2 charges from this project." -ForegroundColor Green
