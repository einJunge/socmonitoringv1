# SOC Agent - Windows (PowerShell nativo, sin dependencias)
# Uso: agent-windows.ps1 -Server http://IP:9000 -Secret secreto [-Name nombre] [-Interval 60]
param(
    [string]$Server   = $env:SOC_SERVER,
    [string]$Secret   = $env:SOC_SECRET,
    [string]$Name     = $env:SOC_NAME,
    [string]$Tags     = $env:SOC_TAGS,
    [int]$Interval    = 60
)

$ErrorActionPreference = "SilentlyContinue"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

if (-not $Server -or -not $Secret) {
    Write-Host "Uso: agent-windows.ps1 -Server http://HOST:9000 -Secret SECRETO [-Name NOMBRE] [-Tags tag1,tag2] [-Interval 60]"
    exit 1
}

$Server = $Server.TrimEnd('/')
if (-not $Name) { $Name = $env:COMPUTERNAME }

$AgentID = ""
$Token   = ""

function Write-Log([string]$msg) {
    Write-Host "  [$(Get-Date -Format 'HH:mm:ss')] $msg" -ForegroundColor Gray
}

# ── HTTP helpers ───────────────────────────────────────────────────────────────
function Invoke-SOC([string]$method, [string]$path, $body = $null) {
    $headers = @{ "Content-Type" = "application/json" }
    if ($Token) { $headers["Authorization"] = "Bearer $Token" }
    $uri  = "$Server$path"
    $json = if ($body) { ConvertTo-Json -InputObject $body -Depth 12 -Compress } else { $null }
    try {
        if ($json) {
            return Invoke-RestMethod -Uri $uri -Method $method -Headers $headers -Body $json -TimeoutSec 30
        } else {
            return Invoke-RestMethod -Uri $uri -Method $method -Headers $headers -TimeoutSec 30
        }
    } catch { return $null }
}

function Send-Data([string]$type, $data) {
    Invoke-SOC "POST" "/api/data" @{ type = $type; data = $data } | Out-Null
}

# ── Registro ───────────────────────────────────────────────────────────────────
function Register {
    $ip = ""
    try {
        $ip = (Invoke-WebRequest "https://api.ipify.org" -UseBasicParsing -TimeoutSec 5).Content.Trim()
    } catch {
        $ip = (Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.IPAddress -ne "127.0.0.1" } | Select-Object -First 1).IPAddress
    }

    $tagList = @()
    if ($Tags) { $tagList = $Tags -split "," | ForEach-Object { $_.Trim() } }

    $resp = Invoke-SOC "POST" "/api/register" @{
        name     = $Name
        os       = "windows"
        arch     = $env:PROCESSOR_ARCHITECTURE
        hostname = $env:COMPUTERNAME
        ip       = "$ip"
        tags     = $tagList
        secret   = $Secret
    }
    return $resp
}

# ── Recoleccion ────────────────────────────────────────────────────────────────
function Get-SysInfo {
    $os   = Get-WmiObject Win32_OperatingSystem
    $cpu  = Get-WmiObject Win32_Processor | Select-Object -First 1
    $disk = Get-WmiObject Win32_LogicalDisk -Filter "DeviceID='C:'"
    $cs   = Get-WmiObject Win32_ComputerSystem
    $uptime = [long]((Get-Date) - $os.ConvertToDateTime($os.LastBootUpTime)).TotalSeconds
    $ramTotal = [long]($cs.TotalPhysicalMemory)
    $ramFree  = [long]($os.FreePhysicalMemory) * 1024
    return @{
        hostname   = $env:COMPUTERNAME
        os         = $os.Caption
        arch       = $env:PROCESSOR_ARCHITECTURE
        cpu_model  = $cpu.Name
        cpu_cores  = [int]$cpu.NumberOfCores
        ram_total  = $ramTotal
        ram_used   = $ramTotal - $ramFree
        disk_total = [long]$disk.Size
        disk_used  = [long]($disk.Size - $disk.FreeSpace)
        uptime     = $uptime
        at         = (Get-Date -Format "o")
    }
}

function Get-Processes {
    return @(Get-Process | ForEach-Object {
        @{
            pid     = [int]$_.Id
            ppid    = 0
            name    = $_.ProcessName
            user    = ""
            status  = "running"
            memory  = [long]$_.WorkingSet64
            cmdline = try { "$($_.MainWindowTitle)" } catch { "" }
        }
    })
}

function Get-Network {
    $conns = [System.Collections.ArrayList]::new()
    try {
        Get-NetTCPConnection | ForEach-Object {
            [void]$conns.Add(@{
                protocol    = "TCP"
                local_addr  = "$($_.LocalAddress):$($_.LocalPort)"
                remote_addr = "$($_.RemoteAddress):$($_.RemotePort)"
                state       = "$($_.State)"
                pid         = [int]$_.OwningProcess
            })
        }
    } catch {}
    try {
        Get-NetUDPEndpoint | ForEach-Object {
            [void]$conns.Add(@{
                protocol    = "UDP"
                local_addr  = "$($_.LocalAddress):$($_.LocalPort)"
                remote_addr = "*"
                state       = "LISTEN"
                pid         = [int]$_.OwningProcess
            })
        }
    } catch {}
    return $conns.ToArray()
}

function Get-Users {
    $users = @()
    try {
        $raw = query user 2>$null
        if ($raw) {
            $raw | Select-Object -Skip 1 | ForEach-Object {
                $f = ($_ -replace '\s{2,}', '|').Trim().Split('|')
                if ($f.Count -ge 3) {
                    $users += @{
                        user  = $f[0] -replace '^>', ''
                        from  = "local"
                        login = if ($f.Count -ge 5) { "$($f[3]) $($f[4])" } else { "" }
                    }
                }
            }
        }
    } catch {}
    return $users
}

function Get-Logs {
    $logs = @()
    try {
        $events = Get-WinEvent -LogName System -MaxEvents 30 `
            -FilterXPath "*[System[(Level=1 or Level=2 or Level=3)]]"
        foreach ($e in $events) {
            $logs += @{
                at      = $e.TimeCreated.ToString("o")
                level   = $e.LevelDisplayName
                source  = $e.ProviderName
                message = ($e.Message -split "`n")[0].Trim()
            }
        }
    } catch {}
    return $logs
}

# ── Comandos remotos ───────────────────────────────────────────────────────────
function Poll-Commands {
    $cmds = Invoke-SOC "GET" "/api/commands"
    if (-not $cmds) { return }
    foreach ($c in $cmds) {
        Write-Log "Ejecutando: $($c.input)"
        $out = ""
        $err = ""
        try {
            $out = powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass `
                -Command $c.input 2>&1 | Out-String
            $out = $out.Trim()
            if ($out.Length -gt 50000) { $out = $out.Substring(0, 50000) + "`n...[truncado]" }
        } catch {
            $err = "$_"
        }
        Invoke-SOC "POST" "/api/result" @{
            cmd_id = $c.id
            output = $out
            error  = $err
        } | Out-Null
    }
}

# ── Bucle principal ────────────────────────────────────────────────────────────
Write-Host ""
Write-Host "  SOC Agent Windows - $Name" -ForegroundColor Cyan
Write-Host "  Servidor: $Server" -ForegroundColor Gray
Write-Host ""

# Registro con reintentos
$registered = $false
while (-not $registered) {
    Write-Log "Registrando con el servidor..."
    $resp = Register
    if ($resp -and $resp.agent_id) {
        $AgentID = $resp.agent_id
        $Token   = $resp.token
        Write-Log "Registrado. ID=$AgentID"
        $registered = $true
    } else {
        Write-Log "Fallo. Reintentando en 15s..."
        Start-Sleep 15
    }
}

Write-Log "Iniciando recoleccion cada ${Interval}s..."

while ($true) {
    try {
        # Heartbeat
        Invoke-SOC "POST" "/api/heartbeat" | Out-Null

        # Recolectar y enviar
        Write-Log "Recolectando sysinfo..."
        Send-Data "sysinfo"   (Get-SysInfo)
        Write-Log "Recolectando procesos..."
        Send-Data "processes" (Get-Processes)
        Write-Log "Recolectando red..."
        Send-Data "network"   (Get-Network)
        Write-Log "Recolectando usuarios..."
        Send-Data "users"     (Get-Users)
        Write-Log "Recolectando logs..."
        Send-Data "logs"      (Get-Logs)

        # Comandos pendientes
        Poll-Commands

        Write-Log "OK. Proxima recoleccion en ${Interval}s."
    } catch {
        Write-Log "[!] Error en bucle: $_"
    }
    Start-Sleep $Interval
}
