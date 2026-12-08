@echo off
chcp 936 >nul 2>nul
setlocal EnableDelayedExpansion
cd /d "%~dp0"

set "ROOT=%CD%"
set "PY=%ROOT%\.venv\Scripts\python.exe"
REM 让 Python 输出与控制台代码页一致，避免中文提示乱码
set "PYTHONIOENCODING=gbk"

echo ================================================
echo   辰光 Agent 平台 - 一键启动
echo   数据库: SQLite    缓存: fakeredis  (无需 Docker)
echo ================================================
echo.

REM ==================== 1. Python 环境 ====================
echo [1/5] 检查 Python 环境 ...
set "SYS_PY="
where python >nul 2>&1
if not errorlevel 1 (
    set "SYS_PY=python"
) else (
    where py >nul 2>&1
    if not errorlevel 1 set "SYS_PY=py -3"
)

if not defined SYS_PY (
    echo.
    echo [错误] 未检测到 Python。请安装 Python 3.10 及以上版本，
    echo        安装时务必勾选 "Add Python to PATH"。
    echo.
    pause
    exit /b 1
)

if not exist "%PY%" (
    echo       首次运行，正在创建虚拟环境 .venv ...
    %SYS_PY% -m venv .venv
    if errorlevel 1 (
        echo.
        echo [错误] 虚拟环境创建失败，请确认 Python 安装完整。
        pause
        exit /b 1
    )
    echo       虚拟环境创建完成
) else (
    echo       虚拟环境已就绪
)

REM ==================== 2. 后端依赖 ====================
echo [2/5] 检查后端依赖 ...
"%PY%" -c "import fastapi, uvicorn, aiosqlite, fakeredis, alembic, sqlalchemy" >nul 2>&1
if errorlevel 1 (
    echo       正在安装后端依赖，首次运行可能需要几分钟 ...
    "%PY%" -m pip install -r requirements.txt
    if errorlevel 1 (
        echo.
        echo [错误] 依赖安装失败。可尝试切换国内镜像源后重试：
        echo        pip config set global.index-url https://pypi.tuna.tsinghua.edu.cn/simple
        echo.
        pause
        exit /b 1
    )
)
echo       依赖检查通过

REM ==================== 3. 数据库 ====================
echo [3/5] 准备数据库 ...
"%PY%" bootstrap_db.py
if errorlevel 1 (
    echo.
    echo [错误] 数据库初始化失败，请查看上方日志。
    pause
    exit /b 1
)

REM ==================== 4. 前端依赖 ====================
echo [4/5] 检查前端依赖 ...

REM ---- Node.js / npm 检测（兼容未加入 PATH 的 Node 安装位置）----
set "NPM="
where npm.cmd >nul 2>&1
if not errorlevel 1 set "NPM=npm.cmd"
if not defined NPM if exist "%ProgramFiles%\nodejs\npm.cmd" set "NPM=%ProgramFiles%\nodejs\npm.cmd"
if not defined NPM if exist "%ProgramFiles(x86)%\nodejs\npm.cmd" set "NPM=%ProgramFiles(x86)%\nodejs\npm.cmd"
if not defined NPM (
    for %%D in (C D E F G H) do if not defined NPM if exist "%%~z:\npm.cmd" set "NPM=%%~z:\npm.cmd"
)
if not defined NPM (
    for %%D in (C D E F G H) do if not defined NPM if exist "%%~z:\nodejs\npm.cmd" set "NPM=%%~z:\nodejs\npm.cmd"
)
if not defined NPM (
    for %%D in (C D E F G H) do if not defined NPM if exist "%%~z:\Program Files\nodejs\npm.cmd" set "NPM=%%~z:\Program Files\nodejs\npm.cmd"
)
if not defined NPM (
    echo.
    echo [错误] 未找到 npm：Node.js 未安装，或安装目录不在 PATH 中。
    echo        请安装 Node.js 18 及以上版本后重试: https://nodejs.org/zh-cn
    echo        若已安装但不在上述位置，请将 node 安装目录加入系统 PATH 后重新运行本脚本。
    pause
    exit /b 1
)
echo       使用 npm: !NPM!
if not exist "%ROOT%\app\node_modules" (
    echo       首次运行，正在安装 npm 依赖，请耐心等待 ...
    pushd "%ROOT%\app"
    call !NPM! install
    popd
    if errorlevel 1 (
        echo.
        echo [错误] npm 依赖安装失败，请确认已安装 Node.js 18 及以上版本。
        pause
        exit /b 1
    )
) else (
    echo       前端依赖已就绪
)

REM ==================== 5. 启动服务 ====================
echo [5/5] 启动服务 ...

call :port_busy 8080
if "!BUSY!"=="1" (
    echo       端口 8080 已被占用，跳过后端启动（可能已在运行）
) else (
    start "辰光Agent-后端 8080" cmd /k "cd /d ""%ROOT%"" && ""%PY%"" -m uvicorn src.main:app --host 127.0.0.1 --port 8080"
    echo       后端启动中 ...
)

call :port_busy 5173
if "!BUSY!"=="1" (
    echo       端口 5173 已被占用，跳过前端启动（可能已在运行）
) else (
    REM 注意: !NPM! 不加引号——带引号路径会使子 shell 重新解析 npm.cmd 内部
    REM       CALL 命令，导致其在当前目录查找 npm-prefix.js 而失败(MODULE_NOT_FOUND)
    start "辰光Agent-前端 5173" cmd /k "cd /d ""%ROOT%\app"" && !NPM! run dev"
    echo       前端启动中 ...
)

echo.
echo       等待服务就绪 ...
"%PY%" wait_ready.py 120
set "READY=!ERRORLEVEL!"

echo.
echo ================================================
echo   后端 API 文档: http://localhost:8080/docs
echo   健康检查:      http://localhost:8080/health
echo   前端界面:      http://localhost:5173
echo   默认账号:      admin / 123456
echo.
if "!READY!"=="0" (
    echo   启动完成，正在打开浏览器 ...
    start "" "http://localhost:5173"
) else (
    echo   部分服务未能就绪，请查看弹出的命令行窗口日志排查。
)
echo.
echo   停止服务：直接关闭对应的命令行窗口即可
echo ================================================
echo.
pause
exit /b 0

REM ==================== 子程序：检测端口占用 ====================
:port_busy
set "BUSY=0"
netstat -ano | findstr /R /C:":%~1 .*LISTENING" >nul 2>&1
if not errorlevel 1 set "BUSY=1"
exit /b 0
