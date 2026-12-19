@echo off
REM Deletes the AWS resources created by deploy.ps1 (asks for confirmation).
REM Start Windows PowerShell 5.1 with its OWN module path (a PowerShell 7 parent would otherwise
REM leak its modules into it and break built-in cmdlets). setlocal keeps this change local.
setlocal
set "PSModulePath="
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0destroy.ps1" %*
if "%~1"=="" pause
