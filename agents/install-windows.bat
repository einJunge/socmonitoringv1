@echo off
chcp 65001 > nul
title SOC Agent - Instalador Windows

echo.
echo  ============================================
echo     SOC Agent - Instalacion Windows
echo  ============================================
echo.

:: Parametros requeridos
set /p SOC_SERVER="Servidor SOC (ej: http://192.168.1.10:9000): "
set /p SOC_SECRET="Secreto del agente: "
set /p SOC_NAME="Nombre del agente (Enter = nombre del PC): "
set /p SOC_TAGS="Tags opcionales (ej: servidor,produccion): "
set /p SOC_INTERVAL="Intervalo en segundos (Enter = 60): "

if "%SOC_NAME%"==""     set SOC_NAME=%COMPUTERNAME%
if "%SOC_INTERVAL%"=="" set SOC_INTERVAL=60

:: Directorio de instalacion
set INSTALL_DIR=%ProgramData%\SOCAgent
if not exist "%INSTALL_DIR%" mkdir "%INSTALL_DIR%"

:: Copiar agente
echo  Copiando agente a %INSTALL_DIR%...
copy /Y "%~dp0agent-windows.ps1" "%INSTALL_DIR%\agent-windows.ps1" > nul
if %errorlevel% neq 0 (
    echo  [ERROR] No se pudo copiar el agente. Ejecuta como administrador.
    pause
    exit /b 1
)

:: Crear script de arranque con parametros
echo $ErrorActionPreference = "SilentlyContinue" > "%INSTALL_DIR%\run.ps1"
echo Set-Location "%INSTALL_DIR%" >> "%INSTALL_DIR%\run.ps1"
echo . "%INSTALL_DIR%\agent-windows.ps1" -Server "%SOC_SERVER%" -Secret "%SOC_SECRET%" -Name "%SOC_NAME%" -Tags "%SOC_TAGS%" -Interval %SOC_INTERVAL% >> "%INSTALL_DIR%\run.ps1"

:: Crear tarea programada para arranque automatico
echo  Creando tarea programada...
schtasks /delete /tn "SOCAgent" /f > nul 2>&1
schtasks /create ^
  /tn "SOCAgent" ^
  /tr "powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File \"%INSTALL_DIR%\run.ps1\"" ^
  /sc ONSTART ^
  /ru SYSTEM ^
  /rl HIGHEST ^
  /f > nul

if %errorlevel% neq 0 (
    echo  [WARN] No se pudo crear tarea. Intentando con usuario actual...
    schtasks /create ^
      /tn "SOCAgent" ^
      /tr "powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File \"%INSTALL_DIR%\run.ps1\"" ^
      /sc ONLOGON ^
      /f > nul
)

:: Iniciar agente ahora
echo  Iniciando agente...
schtasks /run /tn "SOCAgent" > nul 2>&1

echo.
echo  ============================================
echo     Instalacion completada
echo  ============================================
echo.
echo  Directorio : %INSTALL_DIR%
echo  Servidor   : %SOC_SERVER%
echo  Nombre     : %SOC_NAME%
echo.
echo  El agente se iniciara automaticamente con Windows.
echo  Para desinstalarlo: desinstall-windows.bat
echo.
pause
