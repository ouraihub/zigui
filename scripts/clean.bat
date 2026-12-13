@echo off
setlocal EnableExtensions DisableDelayedExpansion
set "clean_mode=%~1"
if not defined clean_mode set "clean_mode=full"
if not "%~2"=="" goto usage
if /i "%clean_mode%"=="none" exit /b 0
if /i not "%clean_mode%"=="light" if /i not "%clean_mode%"=="full" goto usage
pushd "%~dp0.." || goto fail

rem Zig's local cache contains both artifacts and their manifests. Remove them together.
call :check_directory ".zig-cache" || goto fail_root
if exist ".zig-cache\" (
    echo Removing .zig-cache...
    rd /s /q ".zig-cache" || goto fail_root
    if exist ".zig-cache\" goto fail_root
)
if /i "%clean_mode%"=="full" (
    call :remove_outputs "zig-out" || goto fail_root
    call :remove_outputs "zig-out\bin" || goto fail_root
    call :remove_outputs "zig-out\bin\demos" || goto fail_root
    call :remove_outputs "zig-out\demos" || goto fail_root
    call :remove_outputs "zig-out\acceptance-release" || goto fail_root
    call :remove_outputs "zig-out\acceptance-release\bin" || goto fail_root
)
echo Cleanup complete. dist, snapshots, and runtime logs were kept.
popd
if /i not "%CI%"=="true" pause
exit /b 0

:check_directory
for %%I in ("%~1") do set "attributes=%%~aI"
if not defined attributes exit /b 0
if /i "%attributes:l=%"=="%attributes%" exit /b 0
echo ERROR: Cleanup will not traverse the reparse point "%~1". 1>&2
exit /b 1

:remove_outputs
call :check_directory "%~1" || exit /b 1
if not exist "%~1\" exit /b 0
for %%F in (zigui-demo.exe zigui-demo.pdb demo.pdb autocode.exe autocode.pdb autocode-extensions.exe autocode-extensions.pdb) do (
    call :remove_file "%~1\%%F" || exit /b 1
)
exit /b 0

:remove_file
if exist "%~1\" exit /b 1
if not exist "%~1" exit /b 0
echo Removing "%~1"...
del /q "%~1" || exit /b 1
if exist "%~1" exit /b 1
exit /b 0

:usage
echo Usage: %~nx0 [none^|light^|full] 1>&2
exit /b 2

:fail_root
popd
:fail
echo ERROR: Cleanup stopped. Check permissions and close any running builds or executables. 1>&2
if /i not "%CI%"=="true" pause
exit /b 1
