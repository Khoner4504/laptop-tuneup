#!/bin/bash
# Builds dist/TuneUp.ps1 and dist/LaptopTuneUp.exe (run on Linux with mingw-w64, or in CI)
set -e
cd "$(dirname "$0")"
mkdir -p dist
cat core.ps1 modules/*.ps1 main.ps1 > dist/TuneUp.ps1
cp Gui.ps1 dist/Gui.ps1
cd launcher
x86_64-w64-mingw32-windres resources.rc -O coff -o resources.o
x86_64-w64-mingw32-gcc -O2 -municode -mwindows -o ../dist/LaptopTuneUp.exe launcher.c resources.o -lshell32 -s
echo built
