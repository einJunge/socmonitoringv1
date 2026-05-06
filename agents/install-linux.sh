#!/bin/bash
# SOC Agent - Instalador Linux
# Soporta: systemd, cron
# Uso: sudo ./install-linux.sh

set -e

echo ""
echo " ============================================"
echo "    SOC Agent - Instalacion Linux"
echo " ============================================"
echo ""

# Leer parametros
read -rp " Servidor SOC (ej: http://192.168.1.10:9000): " SOC_SERVER
read -rp " Secreto del agente: " SOC_SECRET
read -rp " Nombre del agente (Enter = hostname): " SOC_NAME
read -rp " Tags opcionales (ej: servidor,produccion): " SOC_TAGS
read -rp " Intervalo en segundos (Enter = 60): " SOC_INTERVAL

[ -z "$SOC_NAME"     ] && SOC_NAME="$(hostname)"
[ -z "$SOC_INTERVAL" ] && SOC_INTERVAL=60

INSTALL_DIR="/opt/soc-agent"
AGENT_SRC="$(dirname "$0")/agent-linux.sh"

# Verificar que el agente existe
if [ ! -f "$AGENT_SRC" ]; then
    echo " [ERROR] No se encontro agent-linux.sh en el mismo directorio."
    exit 1
fi

# Crear directorio e instalar
echo " Instalando en $INSTALL_DIR..."
mkdir -p "$INSTALL_DIR"
cp "$AGENT_SRC" "$INSTALL_DIR/agent.sh"
chmod +x "$INSTALL_DIR/agent.sh"

# Config
cat > "$INSTALL_DIR/config.env" <<EOF
SOC_SERVER=${SOC_SERVER}
SOC_SECRET=${SOC_SECRET}
SOC_NAME=${SOC_NAME}
SOC_TAGS=${SOC_TAGS}
SOC_INTERVAL=${SOC_INTERVAL}
EOF

chmod 600 "$INSTALL_DIR/config.env"

# Script de arranque
cat > "$INSTALL_DIR/run.sh" <<'EOF'
#!/bin/bash
cd /opt/soc-agent
. /opt/soc-agent/config.env
exec /opt/soc-agent/agent.sh \
    -s "$SOC_SERVER" \
    -k "$SOC_SECRET" \
    -n "$SOC_NAME" \
    -t "$SOC_TAGS" \
    -i "$SOC_INTERVAL" \
    >> /opt/soc-agent/agent.log 2>&1
EOF
chmod +x "$INSTALL_DIR/run.sh"

# ── Intentar systemd primero ───────────────────────────────────────
if command -v systemctl &>/dev/null && systemctl is-system-running &>/dev/null; then
    echo " Creando servicio systemd..."
    cat > /etc/systemd/system/soc-agent.service <<EOF
[Unit]
Description=SOC Agent
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=/opt/soc-agent/config.env
ExecStart=/opt/soc-agent/agent.sh -s \${SOC_SERVER} -k \${SOC_SECRET} -n \${SOC_NAME} -t \${SOC_TAGS} -i \${SOC_INTERVAL}
Restart=always
RestartSec=30
StandardOutput=append:/opt/soc-agent/agent.log
StandardError=append:/opt/soc-agent/agent.log

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable soc-agent
    systemctl start soc-agent

    echo ""
    echo " ============================================"
    echo "    Instalacion completada (systemd)"
    echo " ============================================"
    echo ""
    echo " Estado:     systemctl status soc-agent"
    echo " Logs:       journalctl -u soc-agent -f"
    echo " Detener:    systemctl stop soc-agent"
    echo " Desactivar: systemctl disable soc-agent"
    echo ""
    exit 0
fi

# ── Fallback: cron ────────────────────────────────────────────────
echo " systemd no disponible. Usando cron..."
(crontab -l 2>/dev/null | grep -v soc-agent; echo "@reboot /opt/soc-agent/run.sh") | crontab -

# Iniciar ahora en background
nohup "$INSTALL_DIR/run.sh" &

echo ""
echo " ============================================"
echo "    Instalacion completada (cron)"
echo " ============================================"
echo ""
echo " Log:         tail -f /opt/soc-agent/agent.log"
echo " Desinstalar: crontab -e (eliminar linea soc-agent)"
echo ""
