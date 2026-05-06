# SOC Server - PowerShell nativo, sin dependencias
param(
    [string]$AdminPassword = "",
    [string]$AgentSecret   = "",
    [string]$Port          = "9000"
)

$ErrorActionPreference = "Continue"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding          = [System.Text.Encoding]::UTF8

# Cargar .env si existe
$envFile = Join-Path $PSScriptRoot ".env"
if (Test-Path $envFile) {
    Get-Content $envFile | ForEach-Object {
        if ($_ -match '^\s*([^#=\s][^=]*)=(.*)$') {
            [Environment]::SetEnvironmentVariable($matches[1].Trim(), $matches[2].Trim().Trim('"'), "Process")
        }
    }
}

if (-not $AdminPassword) { $AdminPassword = if ($env:ADMIN_PASSWORD) { $env:ADMIN_PASSWORD } else { "admin123" } }
if (-not $AgentSecret)   { $AgentSecret   = if ($env:AGENT_SECRET)   { $env:AGENT_SECRET   } else { "secret456" } }
if (-not $Port)          { $Port          = if ($env:PORT)            { $env:PORT            } else { "9000" } }

$STATIC = Join-Path $PSScriptRoot "static"

# ── Estado en memoria ──────────────────────────────────────────────────────────
$agents   = @{}
$commands = @{}
$alerts   = [System.Collections.ArrayList]::new()

# ── Helpers ────────────────────────────────────────────────────────────────────
function New-Token {
    $b = [byte[]]::new(24)
    [System.Security.Cryptography.RNGCryptoServiceProvider]::new().GetBytes($b)
    return ([Convert]::ToBase64String($b)) -replace '[/+=]', ''
}

function New-ID {
    return [Guid]::NewGuid().ToString("N").Substring(0, 10)
}

function Read-Body([System.Net.HttpListenerRequest]$req) {
    $r = [System.IO.StreamReader]::new($req.InputStream, [Text.Encoding]::UTF8)
    $raw = $r.ReadToEnd()
    $r.Close()
    try { return $raw | ConvertFrom-Json } catch { return $null }
}

function Send-Json($ctx, $data, [int]$code = 200) {
    $json = ConvertTo-Json -InputObject $data -Depth 12 -Compress
    if (-not $json) { $json = "[]" }
    $bytes = [Text.Encoding]::UTF8.GetBytes($json)
    $ctx.Response.StatusCode      = $code
    $ctx.Response.ContentType     = "application/json; charset=utf-8"
    $ctx.Response.ContentLength64 = $bytes.Length
    $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $ctx.Response.OutputStream.Close()
}

function Send-File($ctx, [string]$path) {
    $bytes = [IO.File]::ReadAllBytes($path)
    $ctx.Response.StatusCode      = 200
    $ctx.Response.ContentType     = "text/html; charset=utf-8"
    $ctx.Response.ContentLength64 = $bytes.Length
    $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $ctx.Response.OutputStream.Close()
}

function Send-Err($ctx, [int]$code, [string]$msg) {
    $bytes = [Text.Encoding]::UTF8.GetBytes($msg)
    $ctx.Response.StatusCode      = $code
    $ctx.Response.ContentLength64 = $bytes.Length
    $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $ctx.Response.OutputStream.Close()
}

function Get-Agent($req) {
    $auth = $req.Headers["Authorization"] -replace "^Bearer ", ""
    if (-not $auth) { return $null }
    return $agents.Values | Where-Object { $_.token -eq $auth } | Select-Object -First 1
}

function Test-Admin($req) {
    $auth = $req.Headers["Authorization"] -replace "^Bearer ", ""
    return $auth -eq $AdminPassword
}

function TS { return (Get-Date).ToString("o") }

# ── Handlers ───────────────────────────────────────────────────────────────────

function hRegister($ctx) {
    $b = Read-Body $ctx.Request
    if (-not $b -or "$($b.secret)" -ne $AgentSecret) { Send-Err $ctx 401 "Unauthorized"; return }

    $host_ = "$($b.hostname)"
    $existing = $agents.Values | Where-Object { $_.hostname -eq $host_ } | Select-Object -First 1
    if ($existing) {
        $existing.last_seen = TS
        $existing.online    = $true
        $existing.ip        = "$($b.ip)"
        Write-Host "  [RE-REG] $($existing.name)" -ForegroundColor Cyan
        Send-Json $ctx @{ agent_id = $existing.id; token = $existing.token }
        return
    }

    $id = New-ID
    $a  = @{
        id        = $id
        name      = if ($b.name) { "$($b.name)" } else { $host_ }
        os        = "$($b.os)"
        arch      = "$($b.arch)"
        hostname  = $host_
        ip        = "$($b.ip)"
        tags      = @($b.tags | Where-Object { $_ })
        token     = New-Token
        last_seen = TS
        online    = $true
        sysinfo   = $null
        processes = @()
        network   = @()
        users     = @()
        logs      = @()
    }
    $agents[$id] = $a
    Write-Host "  [NEW] $($a.name) | $($a.os) | $($a.ip)" -ForegroundColor Green
    Send-Json $ctx @{ agent_id = $id; token = $a.token }
}

function hHeartbeat($ctx) {
    $a = Get-Agent $ctx.Request
    if (-not $a) { Send-Err $ctx 401 "Unauthorized"; return }
    $a.last_seen = TS
    $a.online    = $true
    $ctx.Response.StatusCode = 204
    $ctx.Response.OutputStream.Close()
}

function hData($ctx) {
    $a = Get-Agent $ctx.Request
    if (-not $a) { Send-Err $ctx 401 "Unauthorized"; return }
    $b = Read-Body $ctx.Request
    if (-not $b) { Send-Err $ctx 400 "Bad Request"; return }
    $a.last_seen = TS

    $type = "$($b.type)"
    if     ($type -eq "sysinfo")   { $a.sysinfo   = $b.data }
    elseif ($type -eq "processes") { $a.processes = $b.data }
    elseif ($type -eq "network")   { $a.network   = $b.data }
    elseif ($type -eq "users")     { $a.users     = $b.data }
    elseif ($type -eq "logs")      { $a.logs      = $b.data }
    elseif ($type -eq "alert") {
        $al = $b.data
        $al | Add-Member -Force NoteProperty id         (New-ID)
        $al | Add-Member -Force NoteProperty agent_id   $a.id
        $al | Add-Member -Force NoteProperty agent_name $a.name
        $al | Add-Member -Force NoteProperty at         (TS)
        $al | Add-Member -Force NoteProperty acked      $false
        [void]$alerts.Add($al)
        Write-Host "  [ALERT] $($al.severity) | $($a.name): $($al.message)" -ForegroundColor Red
    }
    $ctx.Response.StatusCode = 204
    $ctx.Response.OutputStream.Close()
}

function hCommands($ctx) {
    $a = Get-Agent $ctx.Request
    if (-not $a) { Send-Err $ctx 401 "Unauthorized"; return }
    $pending = @($commands.Values | Where-Object { $_.agent_id -eq $a.id -and $_.status -eq "pending" })
    foreach ($c in $pending) { $c.status = "running" }
    Send-Json $ctx $pending
}

function hResult($ctx) {
    $a = Get-Agent $ctx.Request
    if (-not $a) { Send-Err $ctx 401 "Unauthorized"; return }
    $b = Read-Body $ctx.Request
    if (-not $b) { Send-Err $ctx 400 "Bad Request"; return }
    $cid = "$($b.cmd_id)"
    if ($commands.ContainsKey($cid)) {
        $c = $commands[$cid]
        if ($b.error -and "$($b.error)" -ne "") {
            $c.status = "error"
            $c.output = "$($b.error)"
        } else {
            $c.status = "done"
            $c.output = "$($b.output)"
        }
        $c.updated_at = TS
    }
    $ctx.Response.StatusCode = 204
    $ctx.Response.OutputStream.Close()
}

function hAgents($ctx) {
    if (-not (Test-Admin $ctx.Request)) { Send-Err $ctx 401 "Unauthorized"; return }
    foreach ($a in $agents.Values) {
        $a.online = ((Get-Date) - [DateTime]::Parse($a.last_seen)).TotalSeconds -lt 90
    }
    Send-Json $ctx @($agents.Values)
}

function hAgent($ctx) {
    if (-not (Test-Admin $ctx.Request)) { Send-Err $ctx 401 "Unauthorized"; return }
    $id = $ctx.Request.QueryString["id"]
    if (-not $agents.ContainsKey($id)) { Send-Err $ctx 404 "Not Found"; return }
    $a = $agents[$id]
    $a.online = ((Get-Date) - [DateTime]::Parse($a.last_seen)).TotalSeconds -lt 90
    Send-Json $ctx $a
}

function hSendCmd($ctx) {
    if (-not (Test-Admin $ctx.Request)) { Send-Err $ctx 401 "Unauthorized"; return }
    $b = Read-Body $ctx.Request
    if (-not $b -or -not $b.input) { Send-Err $ctx 400 "Bad Request"; return }
    $cid = New-ID
    $c = @{
        id         = $cid
        agent_id   = "$($b.agent_id)"
        type       = if ($b.type) { "$($b.type)" } else { "shell" }
        input      = "$($b.input)"
        output     = ""
        status     = "pending"
        created_at = TS
        updated_at = TS
    }
    $commands[$cid] = $c
    Write-Host "  [CMD] $($b.agent_id) -> $($b.input)" -ForegroundColor Yellow
    Send-Json $ctx $c
}

function hGetCmd($ctx) {
    if (-not (Test-Admin $ctx.Request)) { Send-Err $ctx 401 "Unauthorized"; return }
    $id = $ctx.Request.QueryString["id"]
    if (-not $commands.ContainsKey($id)) { Send-Err $ctx 404 "Not Found"; return }
    Send-Json $ctx $commands[$id]
}

function hAlerts($ctx) {
    if (-not (Test-Admin $ctx.Request)) { Send-Err $ctx 401 "Unauthorized"; return }
    Send-Json $ctx @($alerts)
}

function hAck($ctx) {
    if (-not (Test-Admin $ctx.Request)) { Send-Err $ctx 401 "Unauthorized"; return }
    $id = $ctx.Request.QueryString["id"]
    $al = $alerts | Where-Object { $_.id -eq $id } | Select-Object -First 1
    if ($al) { $al.acked = $true }
    $ctx.Response.StatusCode = 204
    $ctx.Response.OutputStream.Close()
}

function Handle-Request($ctx) {
    $path = $ctx.Request.Url.LocalPath.TrimEnd('/')
    $m    = $ctx.Request.HttpMethod

    if     ($path -eq "/api/register"  -and $m -eq "POST") { hRegister  $ctx }
    elseif ($path -eq "/api/heartbeat" -and $m -eq "POST") { hHeartbeat $ctx }
    elseif ($path -eq "/api/data"      -and $m -eq "POST") { hData      $ctx }
    elseif ($path -eq "/api/commands"  -and $m -eq "GET")  { hCommands  $ctx }
    elseif ($path -eq "/api/result"    -and $m -eq "POST") { hResult    $ctx }
    elseif ($path -eq "/api/agents"    -and $m -eq "GET")  { hAgents    $ctx }
    elseif ($path -eq "/api/agent"     -and $m -eq "GET")  { hAgent     $ctx }
    elseif ($path -eq "/api/cmd"       -and $m -eq "POST") { hSendCmd   $ctx }
    elseif ($path -eq "/api/cmd"       -and $m -eq "GET")  { hGetCmd    $ctx }
    elseif ($path -eq "/api/alerts"    -and $m -eq "GET")  { hAlerts    $ctx }
    elseif ($path -eq "/api/ack"       -and $m -eq "POST") { hAck       $ctx }
    else {
        $f = Join-Path $STATIC "index.html"
        if (Test-Path $f) { Send-File $ctx $f }
        else { Send-Err $ctx 404 "Not found" }
    }
}

# ── Iniciar servidor ───────────────────────────────────────────────────────────
$LocalIP = (Get-NetIPAddress -AddressFamily IPv4 |
    Where-Object { $_.IPAddress -ne "127.0.0.1" -and $_.PrefixOrigin -ne "WellKnown" } |
    Select-Object -First 1).IPAddress
if (-not $LocalIP) { $LocalIP = "127.0.0.1" }

$listener = [Net.HttpListener]::new()
$listener.Prefixes.Add("http://localhost:$Port/")
try {
    $listener.Prefixes.Add("http://${LocalIP}:$Port/")
} catch {}

try { $listener.Start() }
catch {
    Write-Host "[ERROR] Puerto $Port en uso o sin permisos. Prueba ejecutar como Administrador." -ForegroundColor Red
    Read-Host "Enter para salir"
    exit 1
}

Write-Host ""
Write-Host "  ==========================================" -ForegroundColor Cyan
Write-Host "     SOC Dashboard - Listo" -ForegroundColor White
Write-Host "  ==========================================" -ForegroundColor Cyan
Write-Host ""
Write-Host "  Dashboard : http://localhost:$Port" -ForegroundColor Green
Write-Host "  Red local : http://${LocalIP}:$Port" -ForegroundColor Green
Write-Host ""
Write-Host "  Admin     : $AdminPassword" -ForegroundColor Yellow
Write-Host "  Secreto   : $AgentSecret" -ForegroundColor Yellow
Write-Host ""
Write-Host "  Agente Windows (esta maquina):" -ForegroundColor Cyan
Write-Host "    .\agents\agent-windows.ps1 -Server http://localhost:$Port -Secret $AgentSecret" -ForegroundColor DarkGray
Write-Host ""
Write-Host "  Agente Windows (otra maquina):" -ForegroundColor Cyan
Write-Host "    .\agents\agent-windows.ps1 -Server http://${LocalIP}:$Port -Secret $AgentSecret" -ForegroundColor DarkGray
Write-Host ""
Write-Host "  Agente Linux:" -ForegroundColor Cyan
Write-Host "    ./agents/agent-linux.sh -s http://${LocalIP}:$Port -k $AgentSecret" -ForegroundColor DarkGray
Write-Host ""
Write-Host "  [Ctrl+C para detener]" -ForegroundColor DarkGray
Write-Host ""

Start-Process "http://localhost:$Port"

while ($listener.IsListening) {
    try {
        $ctx = $listener.GetContext()
        Handle-Request $ctx
    } catch {
        if ($listener.IsListening) {
            Write-Host "  [ERR] $_" -ForegroundColor DarkRed
        }
    }
}
$listener.Stop()
