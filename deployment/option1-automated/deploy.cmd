@echo off
REM Double-click or run from a terminal. Passes any arguments on to deploy.ps1 (e.g. deploy.cmd -DeployOnly)
REM Start Windows PowerShell 5.1 with its OWN module path (a PowerShell 7 parent would otherwise
REM leak its modules into it and break built-in cmdlets). setlocal keeps this change local.
setlocal
set "PSModulePath="
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0deploy.ps1" %*
if "%~1"=="" pause
