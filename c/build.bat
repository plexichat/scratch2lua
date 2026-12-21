@echo off
setlocal
if "%CC%"=="" set CC=gcc
if not exist bin mkdir bin
echo Building bin\slc.exe with %CC%
%CC% -std=c11 -O2 -Wall -Wextra -o bin\slc.exe src\*.c
if errorlevel 1 (
  echo Build failed.
  exit /b 1
)
echo Built bin\slc.exe
endlocal
