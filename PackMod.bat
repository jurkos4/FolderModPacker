@echo off
rem Double-click this. It packs the mod with the Brick Rigs ModKit and keeps every file, including .brv.
powershell -NoProfile -ExecutionPolicy Bypass -STA -File "%~dp0PackMod.ps1"
if errorlevel 1 pause
