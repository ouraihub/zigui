@echo off
setlocal EnableExtensions DisableDelayedExpansion
pushd "%~dp0.." || goto fail

rem Keep dist, snapshots, and runtime logs.
if exist ".zig-cache\" (
    echo Removing .zig-cache...
    rd /s /q ".zig-cache" || goto fail_root
)
for %%D in ("zig-out\bin" "zig-out\acceptance-release\bin") do (
    for %%F in (zigui-demo.exe demo.pdb autocode.exe autocode.pdb) do (
        if exist "%%~D\%%F\" goto fail_root
        if exist "%%~D\%%F" (
            echo Removing "%%~D\%%F"...
            del /q "%%~D\%%F" || goto fail_root
            if exist "%%~D\%%F" goto fail_root
        )
    )
)
echo Cleanup complete. dist, snapshots, and runtime logs were kept.
popd
if /i not "%CI%"=="true" pause
exit /b 0

:fail_root
popd
:fail
echo ERROR: Cleanup stopped. Check permissions and close any running builds or executables. 1>&2
if /i not "%CI%"=="true" pause
exit /b 1
