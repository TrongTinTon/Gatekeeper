param(
    [string]$TaskName = "T4TEK Gatekeeper Controller Server"
)

$ErrorActionPreference = "Stop"

Write-Host "=== T4TEK Gatekeeper Controller - Uninstall Server Startup Task ==="

$existingTask = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if ($existingTask) {
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    Write-Host "DONE. Scheduled task removed: $TaskName"
} else {
    Write-Host "Scheduled task not found: $TaskName"
}
