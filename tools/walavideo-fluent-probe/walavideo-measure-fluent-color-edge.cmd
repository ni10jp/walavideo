@echo off
powershell.exe -NoProfile -Sta -ExecutionPolicy Bypass -File "%~dp0walavideo-measure-fluent.ps1" -ColorEdgeOnly -OutputDirectory "%~dp0walavideo-fluent-color-edge-measurements"
pause
