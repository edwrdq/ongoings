@echo off
rem Native Windows build of the ARM64 port (run it on any Windows machine;
rem cross-building from x64 works too). Needs an LLVM install on PATH
rem (clang, lld-link, llvm-dlltool), e.g. from llvm-mingw or the LLVM
rem installer. With the Windows SDK you can link with its kernel32.lib.
cd /d "%~dp0"
if not exist build mkdir build
llvm-dlltool -m arm64 -d ..\kernel32.def -l build\kernel32.lib || exit /b 1
clang --target=aarch64-pc-windows-msvc -c -o build\statusline.obj statusline.s || exit /b 1
lld-link /nologo /machine:arm64 /subsystem:console /entry:start /nodefaultlib ^
    /out:build\ongoings-status.exe build\statusline.obj build\kernel32.lib || exit /b 1
echo built %CD%\build\ongoings-status.exe
