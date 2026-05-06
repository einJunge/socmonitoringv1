@echo off
chcp 65001 > nul
title SOC Dashboard Server

echo.
echo  ============================================
echo     SOC Tool - Servidor
echo  ============================================
echo.

:: Verificar si existe .env
if not exist "%~dp0.env" (
    echo  Creando configuracion por defecto...
    (
        echo ADMIN_PASSWORD=admin123
        echo AGENT_SECRET=secret456
        echo PORT=9000
    ) > "%~dp0.env"
    echo  Edita el archivo .env para cambiar contrasenas.
    echo.
)

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0server.ps1"

pause
