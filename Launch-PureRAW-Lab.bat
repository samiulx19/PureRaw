@echo off
setlocal
chcp 65001 >nul
set PYTHONUTF8=1
cd /d "%~dp0lab"

if not exist ".venv\Scripts\python.exe" (
    echo [PureRAW Lab] Virtual environment not found at lab\.venv.
    echo Creating Python 3.12 virtual environment and installing pinned dependencies...
    py -3.12 -m venv .venv
    if errorlevel 1 (
        echo Failed to create Python 3.12 venv. Ensure Python 3.12 is installed.
        pause
        exit /b 1
    )
    ".venv\Scripts\python.exe" -m pip install --upgrade pip
    ".venv\Scripts\python.exe" -m pip install -r requirements.txt
)

set STREAMLIT_BROWSER_GATHER_USAGE_STATS=false
set STREAMLIT_SERVER_ADDRESS=127.0.0.1
set STREAMLIT_SERVER_PORT=8501

echo.
echo ============================================================
echo   PureRAW Lab V0.7.2 - Local Desktop Imaging Laboratory
echo   Engines: Imaging Engine 2.0 (v2-r2 / v2-r1) + Legacy V0.6
echo   URL: http://127.0.0.1:8501  (localhost only, offline)
echo   Close this window or press Ctrl+C to stop the server.
echo ============================================================
echo.

".venv\Scripts\python.exe" -m streamlit run app.py --server.address 127.0.0.1 --server.port 8501 --browser.gatherUsageStats false
endlocal
