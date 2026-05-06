#!/bin/bash
# SOC Agent - Linux (bash + curl nativos, sin dependencias)
# Uso: ./agent-linux.sh -s http://IP:9000 -k secreto [-n nombre] [-t tag1,tag2] [-i 60]

SERVER=""
SECRET=""
NAME=""
TAGS=""
INTERVAL=60

while [[ $# -gt 0 ]]; do
    case $1 in
        -s|--server)   SERVER="$2";   shift 2 ;;
        -k|--secret)   SECRET="$2";   shift 2 ;;
        -n|--name)     NAME="$2";     shift 2 ;;
        -t|--tags)     TAGS="$2";     shift 2 ;;
        -i|--interval) INTERVAL="$2"; shift 2 ;;
        *) shift ;;
    esac
done

# Variables de entorno como fallback
[ -z "$SERVER" ]   && SERVER="${SOC_SERVER}"
[ -z "$SECRET" ]   && SECRET="${SOC_SECRET}"
[ -z "$NAME"   ]   && NAME="${SOC_NAME}"
[ -z "$TAGS"   ]   && TAGS="${SOC_TAGS}"

if [ -z "$SERVER" ] || [ -z "$SECRET" ]; then
    echo "Uso: agent-linux.sh -s http://HOST:9000 -k SECRETO [-n NOMBRE] [-t tag1,tag2] [-i 60]"
    exit 1
fi

SERVER="${SERVER%/}"
[ -z "$NAME" ] && NAME="$(hostname)"

AGENT_ID=""
TOKEN=""

log() { echo "  [$(date '+%H:%M:%S')] $1"; }

# ── HTTP helper ────────────────────────────────────────────────────────────────
soc_post() {
    local path="$1"
    local body="$2"
    local auth_header=""
    [ -n "$TOKEN" ] && auth_header="-H \"Authorization: Bearer $TOKEN\""
    eval curl -s -X POST "$SERVER$path" \
        -H "Content-Type: application/json" \
        $auth_header \
        --data "$body" \
        --max-time 30 2>/dev/null
}

soc_get() {
    local path="$1"
    local auth_header=""
    [ -n "$TOKEN" ] && auth_header="-H \"Authorization: Bearer $TOKEN\""
    eval curl -s -X GET "$SERVER$path" \
        -H "Content-Type: application/json" \
        $auth_header \
        --max-time 30 2>/dev/null
}

send_data() {
    local type="$1"
    local data="$2"
    local body
    body=$(printf '{"type":"%s","data":%s}' "$type" "$data")
    soc_post "/api/data" "$body" > /dev/null 2>&1
}

# ── JSON builder helpers ───────────────────────────────────────────────────────
json_str() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/}"
    printf '"%s"' "$s"
}

json_num() { printf '%s' "${1:-0}"; }

# ── Registro ───────────────────────────────────────────────────────────────────
register() {
    local ip
    ip=$(curl -s https://api.ipify.org --max-time 5 2>/dev/null) || true
    [ -z "$ip" ] && ip=$(hostname -I 2>/dev/null | awk '{print $1}')

    local arch
    arch=$(uname -m)

    local tag_json="[]"
    if [ -n "$TAGS" ]; then
        tag_json="["
        IFS=',' read -ra TAG_ARR <<< "$TAGS"
        local first=1
        for t in "${TAG_ARR[@]}"; do
            t="$(echo "$t" | xargs)"
            [ $first -eq 0 ] && tag_json+=","
            tag_json+="$(json_str "$t")"
            first=0
        done
        tag_json+="]"
    fi

    local body
    body=$(printf '{"name":%s,"os":"linux","arch":%s,"hostname":%s,"ip":%s,"tags":%s,"secret":%s}' \
        "$(json_str "$NAME")" \
        "$(json_str "$arch")" \
        "$(json_str "$(hostname)")" \
        "$(json_str "$ip")" \
        "$tag_json" \
        "$(json_str "$SECRET")")

    soc_post "/api/register" "$body"
}

# ── Recoleccion ────────────────────────────────────────────────────────────────
get_sysinfo() {
    local hostname os_name arch cpu_model cpu_cores
    local ram_total ram_free ram_used disk_total disk_used disk_free uptime_sec at

    hostname="$(hostname)"
    os_name=""
    [ -f /etc/os-release ] && os_name=$(. /etc/os-release && echo "$PRETTY_NAME")
    [ -z "$os_name" ] && os_name="$(uname -s) $(uname -r)"

    arch="$(uname -m)"
    cpu_model="$(grep -m1 'model name' /proc/cpuinfo 2>/dev/null | cut -d: -f2 | xargs)"
    [ -z "$cpu_model" ] && cpu_model="unknown"
    cpu_cores="$(grep -c '^processor' /proc/cpuinfo 2>/dev/null)"
    [ -z "$cpu_cores" ] && cpu_cores=0

    if [ -f /proc/meminfo ]; then
        ram_total=$(awk '/MemTotal/{print $2*1024}' /proc/meminfo)
        ram_free=$(awk '/MemAvailable/{print $2*1024}' /proc/meminfo)
        [ -z "$ram_free" ] && ram_free=$(awk '/MemFree/{print $2*1024}' /proc/meminfo)
    else
        ram_total=0; ram_free=0
    fi
    ram_used=$((ram_total - ram_free))

    local disk_info
    disk_info=$(df -k / 2>/dev/null | tail -1)
    disk_total=$(echo "$disk_info" | awk '{print $2*1024}')
    disk_used=$(echo "$disk_info" | awk '{print $3*1024}')
    disk_free=$(echo "$disk_info" | awk '{print $4*1024}')
    [ -z "$disk_total" ] && disk_total=0
    [ -z "$disk_used"  ] && disk_used=0

    uptime_sec=0
    [ -f /proc/uptime ] && uptime_sec=$(awk '{printf "%d", $1}' /proc/uptime)

    at="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"

    printf '{"hostname":%s,"os":%s,"arch":%s,"cpu_model":%s,"cpu_cores":%s,"ram_total":%s,"ram_used":%s,"disk_total":%s,"disk_used":%s,"uptime":%s,"at":%s}' \
        "$(json_str "$hostname")" \
        "$(json_str "$os_name")" \
        "$(json_str "$arch")" \
        "$(json_str "$cpu_model")" \
        "$(json_num "$cpu_cores")" \
        "$(json_num "$ram_total")" \
        "$(json_num "$ram_used")" \
        "$(json_num "$disk_total")" \
        "$(json_num "$disk_used")" \
        "$(json_num "$uptime_sec")" \
        "$(json_str "$at")"
}

get_processes() {
    local result="["
    local first=1
    while IFS= read -r line; do
        local pid ppid name stat mem user
        pid=$(echo "$line" | awk '{print $1}')
        ppid=$(echo "$line" | awk '{print $2}')
        stat=$(echo "$line" | awk '{print $3}')
        mem=$(echo "$line" | awk '{print $4*1024}')
        name=$(echo "$line" | awk '{print $5}' | xargs basename 2>/dev/null)
        user=$(echo "$line" | awk '{print $6}')

        [ $first -eq 0 ] && result+=","
        result+=$(printf '{"pid":%s,"ppid":%s,"name":%s,"user":%s,"status":%s,"memory":%s,"cmdline":""}' \
            "$(json_num "$pid")" \
            "$(json_num "$ppid")" \
            "$(json_str "$name")" \
            "$(json_str "$user")" \
            "$(json_str "$stat")" \
            "$(json_num "${mem:-0}")")
        first=0
    done < <(ps -eo pid,ppid,stat,rss,comm,user --no-headers 2>/dev/null | head -100)
    result+="]"
    echo "$result"
}

get_network() {
    local result="["
    local first=1

    if command -v ss &>/dev/null; then
        while IFS= read -r line; do
            local proto state local_addr remote_addr pid
            proto=$(echo "$line" | awk '{print $1}')
            state=$(echo "$line" | awk '{print $2}')
            local_addr=$(echo "$line" | awk '{print $5}')
            remote_addr=$(echo "$line" | awk '{print $6}')
            pid=$(echo "$line" | grep -oP 'pid=\K[0-9]+' | head -1)
            [ -z "$pid" ] && pid=0

            [ $first -eq 0 ] && result+=","
            result+=$(printf '{"protocol":%s,"local_addr":%s,"remote_addr":%s,"state":%s,"pid":%s}' \
                "$(json_str "${proto^^}")" \
                "$(json_str "$local_addr")" \
                "$(json_str "$remote_addr")" \
                "$(json_str "$state")" \
                "$(json_num "$pid")")
            first=0
        done < <(ss -tunp --no-header 2>/dev/null | head -200)
    elif command -v netstat &>/dev/null; then
        while IFS= read -r line; do
            local proto state local_addr remote_addr
            proto=$(echo "$line" | awk '{print $1}')
            local_addr=$(echo "$line" | awk '{print $4}')
            remote_addr=$(echo "$line" | awk '{print $5}')
            state=$(echo "$line" | awk '{print $6}')

            [ $first -eq 0 ] && result+=","
            result+=$(printf '{"protocol":%s,"local_addr":%s,"remote_addr":%s,"state":%s,"pid":0}' \
                "$(json_str "${proto^^}")" \
                "$(json_str "$local_addr")" \
                "$(json_str "$remote_addr")" \
                "$(json_str "$state")")
            first=0
        done < <(netstat -tn 2>/dev/null | tail -n +3 | head -200)
    fi

    result+="]"
    echo "$result"
}

get_users() {
    local result="["
    local first=1

    while IFS= read -r line; do
        local user tty from login_time
        user=$(echo "$line" | awk '{print $1}')
        tty=$(echo "$line" | awk '{print $2}')
        from=$(echo "$line" | awk '{print $3}')
        login_time=$(echo "$line" | awk '{print $4, $5}')

        [ -z "$user" ] && continue
        [ $first -eq 0 ] && result+=","
        result+=$(printf '{"user":%s,"from":%s,"login":%s}' \
            "$(json_str "$user")" \
            "$(json_str "$from")" \
            "$(json_str "$login_time")")
        first=0
    done < <(who 2>/dev/null)

    result+="]"
    echo "$result"
}

get_logs() {
    local result="["
    local first=1

    if command -v journalctl &>/dev/null; then
        while IFS= read -r line; do
            local at level source message
            at=$(echo "$line" | awk '{print $1}')
            level=$(echo "$line" | awk '{print $2}')
            source=$(echo "$line" | awk '{print $3}')
            message=$(echo "$line" | cut -d' ' -f4-)

            [ -z "$message" ] && continue
            [ $first -eq 0 ] && result+=","
            result+=$(printf '{"at":%s,"level":%s,"source":%s,"message":%s}' \
                "$(json_str "$at")" \
                "$(json_str "$level")" \
                "$(json_str "$source")" \
                "$(json_str "${message:0:200}")")
            first=0
        done < <(journalctl -p warning --no-pager -n 30 --output=short-iso 2>/dev/null | grep -v '^--' | head -30)
    elif [ -f /var/log/syslog ]; then
        while IFS= read -r line; do
            [ -z "$line" ] && continue
            [ $first -eq 0 ] && result+=","
            result+=$(printf '{"at":"","level":"warning","source":"syslog","message":%s}' \
                "$(json_str "${line:0:200}")")
            first=0
        done < <(grep -iE 'error|warn|fail|crit' /var/log/syslog 2>/dev/null | tail -30)
    fi

    result+="]"
    echo "$result"
}

# ── Comandos remotos ───────────────────────────────────────────────────────────
poll_commands() {
    local resp
    resp=$(soc_get "/api/commands")
    [ -z "$resp" ] && return

    # Parsear IDs y comandos (JSON simple sin jq)
    # Extraemos pares id/input usando grep y sed
    local ids inputs
    ids=$(echo "$resp" | grep -oP '"id"\s*:\s*"\K[^"]+')
    inputs=$(echo "$resp" | grep -oP '"input"\s*:\s*"\K[^"]+')

    local id_arr=()
    local in_arr=()
    while IFS= read -r line; do id_arr+=("$line"); done <<< "$ids"
    while IFS= read -r line; do in_arr+=("$line"); done <<< "$inputs"

    local count=${#id_arr[@]}
    for ((i=0; i<count; i++)); do
        local cmd_id="${id_arr[$i]}"
        local cmd_in="${in_arr[$i]}"
        [ -z "$cmd_id" ] && continue

        log "Ejecutando: $cmd_in"
        local out err_msg
        out=$(bash -c "$cmd_in" 2>&1)
        err_msg=""
        if [ $? -ne 0 ]; then
            err_msg="$out"
            out=""
        fi
        out="${out:0:50000}"

        local result_body
        result_body=$(printf '{"cmd_id":%s,"output":%s,"error":%s}' \
            "$(json_str "$cmd_id")" \
            "$(json_str "$out")" \
            "$(json_str "$err_msg")")
        soc_post "/api/result" "$result_body" > /dev/null 2>&1
    done
}

# ── Bucle principal ────────────────────────────────────────────────────────────
echo ""
echo "  SOC Agent Linux - $NAME"
echo "  Servidor: $SERVER"
echo ""

# Registro con reintentos
registered=0
while [ $registered -eq 0 ]; do
    log "Registrando con el servidor..."
    resp=$(register)

    AGENT_ID=$(echo "$resp" | grep -oP '"agent_id"\s*:\s*"\K[^"]+')
    TOKEN=$(echo "$resp" | grep -oP '"token"\s*:\s*"\K[^"]+')

    if [ -n "$AGENT_ID" ] && [ -n "$TOKEN" ]; then
        log "Registrado. ID=$AGENT_ID"
        registered=1
    else
        log "Fallo. Reintentando en 15s..."
        sleep 15
    fi
done

log "Iniciando recoleccion cada ${INTERVAL}s..."

while true; do
    soc_post "/api/heartbeat" '{}' > /dev/null 2>&1

    log "Recolectando sysinfo..."
    send_data "sysinfo" "$(get_sysinfo)"

    log "Recolectando procesos..."
    send_data "processes" "$(get_processes)"

    log "Recolectando red..."
    send_data "network" "$(get_network)"

    log "Recolectando usuarios..."
    send_data "users" "$(get_users)"

    log "Recolectando logs..."
    send_data "logs" "$(get_logs)"

    poll_commands

    log "OK. Proxima recoleccion en ${INTERVAL}s."
    sleep "$INTERVAL"
done
