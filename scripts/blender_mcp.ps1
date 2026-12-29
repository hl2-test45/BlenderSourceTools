<#
.SYNOPSIS
    Starts, stops or shows the Podman containers behind the Blender MCP server.

.DESCRIPTION
    Two kinds of container are involved, both built from mcp/Containerfile:

    blender-relay   One long-running container. It forwards port 9876 from the
                    isolated "blender-only" network to Blender on Windows. This
                    is what "start" brings up.
    blender-mcp     The MCP server itself. It talks over stdin/stdout, so the
                    MCP client (Claude Code) launches one per session with
                    "podman run". "start" only prepares what they need.

    "start" also starts the Podman machine and creates missing images and
    networks. "stop" stops the relay and every blender-mcp container, which
    disconnects the MCP sessions using them. The Podman machine and unrelated
    containers are left running.

.PARAMETER Action
    start, stop, restart or status. Defaults to status.

.PARAMETER Rebuild
    With start or restart: rebuild both images even if they already exist.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\scripts\blender_mcp.ps1 start

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\scripts\blender_mcp.ps1 stop
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet("start", "stop", "restart", "status")]
    [string]$Action = "status",
    [switch]$Rebuild
)

$ErrorActionPreference = "Stop"

$relayName = "blender-relay"
$relayImage = "localhost/blender-relay"
$mcpImage = "localhost/blender-mcp"
$innerNetwork = "blender-only"
$outerNetwork = "blender-out"
$subnet = "10.89.77.0/24"
# Must match BLENDER_HOST in mcp/Containerfile.
$relayIp = "10.89.77.2"
# Addresses handed out automatically. Must not contain $relayIp, otherwise an
# MCP container started before the relay can take its address.
$dynamicRange = "10.89.77.128/25"
$blenderPort = 9876
# Mounted as /tmp by the MCP client configuration; podman needs it to exist.
$sharedDir = "C:\tmp"

$containerfile = Join-Path (Split-Path -Parent $PSScriptRoot) "mcp\Containerfile"

$command = Get-Command podman.exe -ErrorAction SilentlyContinue
$podman = if ($command) { $command.Source } else { Join-Path $env:LOCALAPPDATA "Programs\Podman\podman.exe" }
if (-not (Test-Path $podman)) {
    throw "podman.exe was not found. Install Podman Desktop and let it set up Podman."
}

function Invoke-Podman {
    # Runs podman and returns its output lines, or throws if it fails.
    param([string[]]$Arguments)
    # Windows PowerShell turns redirected stderr into terminating errors under "Stop".
    $ErrorActionPreference = "Continue"
    $output = & $podman $Arguments 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "podman $($Arguments -join ' ') failed:`n$(($output | ForEach-Object { "$_" }) -join "`n")"
    }
    $output | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] }
}

function Test-Podman {
    # For "exists" commands: exit code 0 is yes, 1 is no.
    param([string[]]$Arguments)
    & $podman $Arguments | Out-Null
    if ($LASTEXITCODE -gt 1) { throw "podman $($Arguments -join ' ') failed with exit code $LASTEXITCODE" }
    return $LASTEXITCODE -eq 0
}

function Test-MachineRunning {
    return "$(Invoke-Podman @('machine', 'inspect', '--format', '{{.State}}'))" -eq "running"
}

function Test-RelayRunning {
    return [bool](Invoke-Podman @("ps", "-q", "--filter", "name=^$relayName$"))
}

function Get-McpContainers {
    if (-not (Test-Podman @("image", "exists", $mcpImage))) { return }
    Invoke-Podman @("ps", "-q", "--filter", "ancestor=$mcpImage")
}

function Initialize-Images {
    foreach ($image in @(@{ Name = $relayImage; Target = "relay" }, @{ Name = $mcpImage; Target = "mcp" })) {
        if (-not $Rebuild -and (Test-Podman @("image", "exists", $image.Name))) { continue }
        Write-Host "Building $($image.Name)..."
        & $podman build --target $image.Target -t $image.Name -f $containerfile (Split-Path -Parent $containerfile)
        if ($LASTEXITCODE -ne 0) { throw "Building $($image.Name) failed with exit code $LASTEXITCODE" }
    }
}

function Initialize-Networks {
    if (-not (Test-Podman @("network", "exists", $outerNetwork))) {
        Invoke-Podman @("network", "create", $outerNetwork) | Out-Null
        Write-Host "Created network $outerNetwork"
    }

    if (Test-Podman @("network", "exists", $innerNetwork)) {
        $info = (Invoke-Podman @("network", "inspect", $innerNetwork)) -join "`n" | ConvertFrom-Json
        if ($info.subnets[0].PSObject.Properties["lease_range"]) { return }

        # Networks created without a range can give the relay's address away.
        $users = @(Invoke-Podman @("ps", "-a", "--filter", "network=$innerNetwork", "--format", "{{.Names}}"))
        if ($users) {
            throw "Network $innerNetwork must be recreated to reserve $relayIp for the relay, but it is in use by: $($users -join ', '). Run this script with 'restart' (this disconnects current MCP sessions)."
        }
        Invoke-Podman @("network", "rm", $innerNetwork) | Out-Null
    }
    Invoke-Podman @("network", "create", "--internal", "--disable-dns", "--subnet", $subnet, "--ip-range", $dynamicRange, $innerNetwork) | Out-Null
    Write-Host "Created network $innerNetwork"
}

function Start-BlenderMcp {
    if (-not (Test-MachineRunning)) {
        Write-Host "Starting the Podman machine..."
        & $podman machine start
        if ($LASTEXITCODE -ne 0) { throw "podman machine start failed with exit code $LASTEXITCODE" }
    }

    New-Item -ItemType Directory -Force -Path $sharedDir | Out-Null
    Initialize-Images

    if ((Test-RelayRunning) -and -not $Rebuild) {
        Write-Host "$relayName is already running."
    } else {
        if (Test-Podman @("container", "exists", $relayName)) {
            Invoke-Podman @("rm", "-f", "-t", "3", $relayName) | Out-Null
        }
        Initialize-Networks
        Invoke-Podman @(
            "run", "-d", "--name", $relayName,
            "--network", "${innerNetwork}:ip=$relayIp", "--network", $outerNetwork,
            "--read-only", "--cap-drop=ALL", "--security-opt=no-new-privileges",
            $relayImage
        ) | Out-Null
        Start-Sleep -Seconds 1
        if (-not (Test-RelayRunning)) {
            throw "$relayName exited right after starting. See: podman logs $relayName"
        }
        Write-Host "Started $relayName"
    }

    if (-not (Get-NetTCPConnection -LocalPort $blenderPort -State Listen -ErrorAction SilentlyContinue)) {
        Write-Host "Nothing is listening on port $blenderPort yet: open Blender and start the MCP server from the add-on's panel."
    }
}

function Stop-BlenderMcp {
    if (-not (Test-MachineRunning)) {
        Write-Host "The Podman machine is not running, so there is nothing to stop."
        return
    }

    $sessions = @(Get-McpContainers)
    if ($sessions) {
        # --ignore: these run with --rm and may vanish on their own meanwhile.
        Invoke-Podman (@("stop", "--ignore", "-t", "3") + $sessions) | Out-Null
        Write-Host "Stopped $($sessions.Count) MCP session container(s). Reconnect with /mcp in Claude Code after the next start."
    }
    if (Test-Podman @("container", "exists", $relayName)) {
        Invoke-Podman @("rm", "-f", "-t", "3", $relayName) | Out-Null
        Write-Host "Stopped $relayName"
    } else {
        Write-Host "$relayName is not running."
    }
}

function Show-Status {
    if (-not (Test-MachineRunning)) {
        Write-Host "Podman machine: stopped"
        return
    }
    $listening = [bool](Get-NetTCPConnection -LocalPort $blenderPort -State Listen -ErrorAction SilentlyContinue)
    Write-Host "Podman machine: running"
    Write-Host "Relay:          $(if (Test-RelayRunning) { 'running' } else { 'stopped' })"
    Write-Host "MCP sessions:   $(@(Get-McpContainers).Count)"
    Write-Host "Blender:        $(if ($listening) { "listening on port $blenderPort" } else { "not listening on port $blenderPort" })"
}

switch ($Action) {
    "start" { Start-BlenderMcp }
    "stop" { Stop-BlenderMcp }
    "restart" { Stop-BlenderMcp; Start-BlenderMcp }
    "status" { Show-Status }
}
