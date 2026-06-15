param(
    [string]$AppDir = "C:\T4TEKAttendanceGateway",
    [string]$ExeName = "T4TEK.EntryControl.LocalFirst.exe",
    [string]$TaskName = "T4TEK Gatekeeper Controller Server",
    [int]$ApiPort = 6000,
    [int]$StartupDelaySeconds = 60
)

$ErrorActionPreference = "Stop"

Write-Host "=== T4TEK Gatekeeper Controller - Install Server Startup Task ==="
Write-Host "Mode: server box, local API only. No URL ACL and no Windows Firewall rule will be created."

$exePath = Join-Path $AppDir $ExeName
if (!(Test-Path $exePath)) {
    Write-Host "ERROR: Cannot find exe file:"
    Write-Host "  $exePath"
    Write-Host ""
    Write-Host "Please copy the published/build output folder to $AppDir first."
    exit 1
}

$logsDir = Join-Path $AppDir "logs"
if (!(Test-Path $logsDir)) {
    New-Item -ItemType Directory -Path $logsDir | Out-Null
}

# Remove legacy user-logon auto-start values. These old HKCU Run values make the
# Controller start only when an interactive user session is opened, for example
# after UltraViewer login. The server-box controller must not depend on user login.
try {
    $runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
    $runValueNames = @(
        'T4TEK Gatekeeper Controller',
        'T4TEK Attendance Gateway Controller'
    )
    foreach ($runValueName in $runValueNames) {
        try { Remove-ItemProperty -Path $runKey -Name $runValueName -ErrorAction SilentlyContinue } catch {}
    }
} catch {
    Write-Host 'HKCU Run cleanup skipped or not required.'
}

# Local-only design:
# - Controller Local API must bind to 127.0.0.1 only.
# - Odoo/Server is reached by outbound calls from the Controller.
# - No inbound LAN access is required.
# Therefore this installer intentionally does not create URL ACL entries or firewall inbound rules.

$existingTask = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if ($existingTask) {
    Write-Host "Existing scheduled task found. Stopping and replacing: $TaskName"
    try {
        Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 3
    } catch {
        Write-Host "Existing task may not be running. Continue..."
    }
}

# Remove legacy task names to avoid the old Attendance Gateway task continuing to run
# a stale executable after the product name changed to T4TEK Gatekeeper.
$legacyTaskNames = @(
    "T4TEK Attendance Gateway Controller Server",
    "T4TEK Attendance Gateway Controller"
)
foreach ($legacyName in $legacyTaskNames) {
    if ($legacyName -ieq $TaskName) { continue }
    $legacyTask = Get-ScheduledTask -TaskName $legacyName -ErrorAction SilentlyContinue
    if ($legacyTask) {
        Write-Host "Removing legacy scheduled task: $legacyName"
        try { Stop-ScheduledTask -TaskName $legacyName -ErrorAction SilentlyContinue; Start-Sleep -Seconds 2 } catch {}
        try { Unregister-ScheduledTask -TaskName $legacyName -Confirm:$false -ErrorAction SilentlyContinue } catch {}
    }
}

# Clean old server-mode processes before replacing the task. This prevents an
# older build/source folder from keeping TCP 6000 or the old .exe locked.
Write-Host "Stopping old Controller server processes if any..."
try {
    $currentPid = $PID
    $serverProcs = Get-CimInstance Win32_Process | Where-Object {
        $_.Name -ieq $ExeName -and
        $_.ProcessId -ne $currentPid -and
        $_.CommandLine -match '(?i)--server'
    }
    foreach ($p in $serverProcs) {
        try {
            Write-Host "  Stopping PID $($p.ProcessId): $($p.ExecutablePath)"
            Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop
        } catch { }
    }

    $listeners = Get-NetTCPConnection -LocalPort $ApiPort -State Listen -ErrorAction SilentlyContinue
    foreach ($c in $listeners) {
        $p = Get-Process -Id $c.OwningProcess -ErrorAction SilentlyContinue
        $wp = Get-CimInstance Win32_Process -Filter ('ProcessId=' + $c.OwningProcess) -ErrorAction SilentlyContinue
        if ($p -and ($p.ProcessName -match 'T4TEK|EntryControl|LocalFirst') -and $wp -and ($wp.CommandLine -match '(?i)--server')) {
            try {
                Write-Host "  Stopping API owner PID $($p.Id): $($p.ProcessName)"
                Stop-Process -Id $p.Id -Force -ErrorAction Stop
            } catch { }
        } elseif ($p -and ($p.ProcessName -match 'T4TEK|EntryControl|LocalFirst')) {
            Write-Host "  API port owner PID $($p.Id) is not server mode; skip to avoid closing UI."
        }
    }
} catch {
    Write-Host "Old process cleanup skipped or not required."
}

if ($existingTask) {
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
}

# Server-box mode: run when Windows starts, before any interactive user logon.
# The controller itself waits/retries for PostgreSQL readiness before starting workers.
$action = New-ScheduledTaskAction `
    -Execute $exePath `
    -Argument "--server" `
    -WorkingDirectory $AppDir

$trigger = New-ScheduledTaskTrigger -AtStartup
$trigger.Delay = "PT${StartupDelaySeconds}S"

$principal = New-ScheduledTaskPrincipal `
    -UserId "SYSTEM" `
    -LogonType ServiceAccount `
    -RunLevel Highest

$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -StartWhenAvailable `
    -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit (New-TimeSpan -Days 0) `
    -RestartCount 999 `
    -RestartInterval (New-TimeSpan -Minutes 1)

Register-ScheduledTask `
    -TaskName $TaskName `
    -Action $action `
    -Trigger $trigger `
    -Principal $principal `
    -Settings $settings | Out-Null

Write-Host ""
Write-Host "DONE. Scheduled task created:"
Write-Host "  Task Name : $TaskName"
Write-Host "  Exe       : $exePath"
Write-Host "  Args      : --server"
Write-Host "  Start In  : $AppDir"
Write-Host "  Start     : At Windows startup, delay $StartupDelaySeconds seconds"
Write-Host "  Run As    : SYSTEM"
Write-Host "  API       : http://127.0.0.1:$ApiPort/api/local/health"
Write-Host "  Network   : local-only; no URL ACL/firewall rule created"
Write-Host ""
Write-Host "You can test now with:"
Write-Host "  Start-ScheduledTask -TaskName `"$TaskName`""
Write-Host ""
Write-Host "Check task:"
Write-Host "  schtasks /Query /TN `"$TaskName`" /V /FO LIST"
Write-Host ""
Write-Host "Check API locally:"
Write-Host "  Invoke-RestMethod -Uri `"http://127.0.0.1:$ApiPort/api/local/health`" -Headers @{ `"X-Api-Key`" = `"dev-secret-key`" }"
