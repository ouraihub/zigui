@echo off
setlocal EnableExtensions DisableDelayedExpansion
pushd "%~dp0.." || goto fail

set "required_version=0.17.1"
set "zig_path="
if defined ZIG_EXE (
    for %%I in ("%ZIG_EXE%") do set "zig_path=%%~fI"
) else (
    for /f "delims=" %%I in ('where.exe zig.exe 2^>nul') do if not defined zig_path set "zig_path=%%I"
)
if not defined zig_path goto no_zig
if not exist "%zig_path%" goto no_zig
set "zig_version="
for /f "delims=" %%V in ('call "%zig_path%" version ^|^| echo ZIG_VERSION_FAILED') do (
    if defined zig_version goto wrong_zig
    set "zig_version=%%V"
)
if not "%zig_version%"=="%required_version%" goto wrong_zig
set "release=-Dtarget=x86_64-windows-gnu -Doptimize=ReleaseSafe"
echo Zig %required_version%: "%zig_path%"
echo [1/2] Building and smoke-testing Windows x64 ReleaseSafe...
"%zig_path%" fmt --check build.zig app pkg/ui/src || goto fail_root
"%zig_path%" build %release% demo workbench -- --hidden-smoke || goto fail_root

echo [2/2] Installing release files to dist...
"%zig_path%" build %release% --prefix dist --prefix-exe-dir . install || goto fail_root
echo Demo: "%CD%\dist\demos\zigui-demo.exe"
echo Workbench: "%CD%\dist\autocode.exe"
echo Extensions: "%CD%\dist\autocode-extensions.exe"
popd
if /i not "%CI%"=="true" pause
exit /b 0

:no_zig
echo ERROR: Install Zig %required_version% on PATH or set ZIG_EXE to its absolute path. 1>&2
goto fail_root
:wrong_zig
echo ERROR: Expected Zig %required_version% from "%zig_path%". 1>&2
goto fail_root
:fail_root
popd
:fail
echo ERROR: Packaging failed. Review the output above and close any running dist executable. 1>&2
if /i not "%CI%"=="true" pause
exit /b 1
