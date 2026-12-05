@echo off
REM Intersect guest tools. Run as administrator, from any folder:
REM   install.cmd
REM Safe to run again: each step checks or replaces what is already in place.
REM Every step's errorlevel is written to the log. The script always exits 0, so a
REM failed step does not stop the others.
setlocal EnableExtensions
set "SRC=%~dp0"
set "DEST=%ProgramFiles%\Intersect"
set "LOGDIR=%ProgramData%\Intersect"
set "LOG=%LOGDIR%\guest-tools-install.log"

if not exist "%LOGDIR%\" mkdir "%LOGDIR%"
call :log "install.cmd start, source %SRC%"

REM 0. The steps below change the system, so they need an elevated prompt.
net session >nul 2>&1
if errorlevel 1 call :log "not elevated: the steps below will probably fail"

REM 1. Drivers: add viogpudo, vioser and viofs to the driver store and install them
REM    wherever they match a device. pnputil is safe to repeat.
call :pnp "%SRC%drivers\viogpudo\viogpudo.inf"
call :pnp "%SRC%drivers\vioser\vioser.inf"
call :pnp "%SRC%drivers\viofs\viofs.inf"

REM 1b. viogpudo: turn on the hardware cursor (HWCursor = 1 on its driver key) and restart
REM    the display device so the driver reads it. Logged as its own step.
call :hwcursor

REM 1c. Text Select: replace the monochrome I-beam with the colour one (cursors\intersect-ibeam.cur),
REM    so that viogpudo's hardware cursor is used over text fields. Set only where no pointer is set.
call :ibeam

REM 1d. Ethernet: set the USB NCM adapter description to Intersect Ethernet so Task Manager
REM    shows it instead of the inbox UsbNcm Host Device name.
call :ethernet_name

REM 2. WinFsp: install silently, unless the WinFsp launcher service is already there.
call :winfsp

REM 3. Shared folder: copy virtiofs.exe, then create or update the VirtioFsSvc service
REM    (tag share, mounted at Z:, case-insensitive) and start it.
if not exist "%DEST%\" mkdir "%DEST%"
copy /y "%SRC%drivers\viofs\virtiofs.exe" "%DEST%\virtiofs.exe" >nul
call :report "copy virtiofs.exe" %errorlevel%
call :virtiofs_service

REM 4. Clipboard: copy the agent, then create or replace the logon task that runs it
REM    hidden, with the highest rights (as the hand install did).
copy /y "%SRC%clipboard\secant-clipboard.ps1" "%DEST%\secant-clipboard.ps1" >nul
call :report "copy secant-clipboard.ps1" %errorlevel%
schtasks /Create /F /TN "Intersect Clipboard" /SC ONLOGON /RL HIGHEST /TR "powershell.exe -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File \"%DEST%\secant-clipboard.ps1\"" >nul
call :report "schtasks Intersect Clipboard" %errorlevel%

call :log "install.cmd end"
exit /b 0

REM ---- subroutines ----

:log
REM %~1: a plain message. Appends it, with a timestamp, to the log and shows it.
echo %date% %time% %~1>>"%LOG%"
echo %~1
goto :eof

:report
REM %~1: the step's name. %~2: its errorlevel.
if "%~2"=="0" call :log "%~1: ok"
if not "%~2"=="0" call :log "%~1: FAILED, errorlevel %~2"
goto :eof

:pnp
REM %~1: an INF file to add to the driver store and install where it matches.
pnputil /add-driver "%~1" /install >nul
call :report "pnputil %~nx1" %errorlevel%
goto :eof

:hwcursor
REM Runs display\enable-hwcursor.ps1. Exit code 1 when no viogpudo driver key is found.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%SRC%display\enable-hwcursor.ps1"
call :report "enable viogpudo HWCursor" %errorlevel%
goto :eof

:ibeam
REM Runs display\set-ibeam-cursor.ps1. Exit code 1 when a step failed.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%SRC%display\set-ibeam-cursor.ps1"
call :report "set colour I-beam cursor" %errorlevel%
goto :eof

:ethernet_name
REM Runs network\set-ethernet-name.ps1. Exit code 1 when no USB NCM driver key is found.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%SRC%network\set-ethernet-name.ps1"
call :report "set Intersect Ethernet name" %errorlevel%
goto :eof

:winfsp
REM Install WinFsp only when the WinFsp launcher service is missing.
sc query WinFsp.Launcher >nul 2>&1
if errorlevel 1 goto :winfsp_install
call :log "WinFsp already installed: skipped"
goto :eof

:winfsp_install
REM WinFsp is installed for every user, silently, without a restart.
msiexec /i "%SRC%winfsp\winfsp-2.2.26323.msi" /qn /norestart
call :report "install WinFsp 2.2.26323" %errorlevel%
goto :eof

:virtiofs_service
REM Create the service. If it already exists, sc create fails and the same settings are applied with sc config.
sc create VirtioFsSvc binPath= "\"%DEST%\virtiofs.exe\" -t share -m Z: -i" start= auto DisplayName= "Intersect VirtIO-FS" depend= "WinFsp.Launcher/VirtioFsDrv" >nul
if errorlevel 1 sc config VirtioFsSvc binPath= "\"%DEST%\virtiofs.exe\" -t share -m Z: -i" start= auto depend= "WinFsp.Launcher/VirtioFsDrv" >nul
call :report "configure VirtioFsSvc" %errorlevel%
REM Start the service unless it is already running.
sc query VirtioFsSvc | find "RUNNING" >nul
if errorlevel 1 sc start VirtioFsSvc >nul
call :report "start VirtioFsSvc" %errorlevel%
goto :eof
