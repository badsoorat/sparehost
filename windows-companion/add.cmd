@echo off
rem Typed into Windows' Run box by Sparehost: asks Windows for permission (its Yes or No question), then runs setup.cmd.
set N=SPAREHOST-COMPANION-
echo %N%ASKING > "%~1\companion\asking.txt"
powershell -NoProfile -WindowStyle Hidden -Command "Start-Process cmd.exe -Verb RunAs -WindowStyle Hidden -ArgumentList '/c %~1\companion\setup.cmd %~1'"
if errorlevel 1 echo %N%REFUSED > "%~1\companion\refused.txt"
