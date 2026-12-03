@echo off
rem Double-click or run:  both-tun-vpn.cmd
rem Makes Clash TUN and the Tongji MotionPro VPN work at the same time.
setlocal
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0both-tun-vpn.ps1" %*
echo.
pause
endlocal
