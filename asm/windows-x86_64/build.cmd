@echo off
rem Native Windows build of the x86-64 port.
rem Needs nasm and an LLVM install (lld-link, llvm-dlltool) on PATH.
rem With Visual Studio instead: replace lld-link with link and the generated
rem kernel32.lib with the SDK's (just "kernel32.lib").
cd /d "%~dp0"
if not exist build mkdir build
llvm-dlltool -m i386:x86-64 -d ..\kernel32.def -l build\kernel32.lib || exit /b 1
nasm -f win64 -o build\statusline.obj statusline.asm || exit /b 1
lld-link /nologo /machine:x64 /subsystem:console /entry:start /nodefaultlib ^
    /out:build\ongoings-status.exe build\statusline.obj build\kernel32.lib || exit /b 1
echo built %CD%\build\ongoings-status.exe
