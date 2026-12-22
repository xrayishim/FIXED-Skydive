@echo off
setlocal
cd /d "%~dp0"
where uv >nul 2>nul
if errorlevel 1 (
  echo uv was not found. Install it from https://docs.astral.sh/uv/getting-started/installation/
  echo Or download the Windows companion executable from the GitHub Actions artifact.
  pause
  exit /b 1
)
uv run --managed-python --python 3.12 --with-requirements requirements-runtime.txt app.py
if errorlevel 1 pause
