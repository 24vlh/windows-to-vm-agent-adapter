@echo off
setlocal
if "%~1"=="" (
  echo Supply a private output directory outside the checkout.
  exit /b 2
)
set "out=%~f1"
if not exist "%out%\" mkdir "%out%" || exit /b 1
set "near=%TEMP%"
set "TEMP=%out%"
set "TMP=%out%"
set "framework=%SystemRoot%\Microsoft.NET\Framework64\v4.0.30319"
set "ps=%SystemRoot%\Microsoft.NET\assembly\GAC_MSIL\System.Management.Automation\v4.0_3.0.0.0__31bf3856ad364e35\System.Management.Automation.dll"
set "src=%~dp0..\src"
"%framework%\csc.exe" /nologo /target:exe /platform:x64 /warnaserror+ /out:"%out%\Interop.exe" "%~dp0Interop.cs"
if errorlevel 1 exit /b 1
"%out%\Interop.exe" "%out%"
if errorlevel 1 exit /b 1
"%framework%\csc.exe" /nologo /target:winexe /platform:x64 /warnaserror+ /optimize+ /out:"%out%\Helper.exe" ^
 /link:"%out%\Interop.UIAutomationClient.dll" /reference:System.Drawing.dll /reference:System.Web.Extensions.dll ^
 /reference:System.IO.Compression.dll /reference:System.IO.Compression.FileSystem.dll ^
 "%~dp0..\guest\Helper.cs" "%~dp0..\guest\Native.cs" "%~dp0..\guest\Screen.cs" "%~dp0..\guest\Input.cs" "%~dp0..\guest\Jobs.cs"
if errorlevel 1 exit /b 1
set "refs=/reference:"%ps%" /reference:System.Security.dll /reference:System.Web.Extensions.dll"
set "refs=%refs% /reference:System.ServiceProcess.dll /reference:System.IO.Compression.dll /reference:System.IO.Compression.FileSystem.dll"
set "refs=%refs% /reference:System.Core.dll /reference:Microsoft.CSharp.dll /reference:System.Drawing.dll /reference:System.Windows.Forms.dll"
rem One list of scripts and sources for both programs.
set "scripts="
for %%n in (State HyperV Guest Lifecycle Exchange Desktop Helper Free Controller) do call :script %%n
set "code="%~dp0Engine.cs" "%~dp0Machines.cs" "%~dp0Line.cs" "%~dp0Settings.cs" "%~dp0HostMemory.cs" "%~dp0Client.cs" "%~dp0Protocol.cs" "%~dp0Channel.cs" "%~dp0Broker.cs" "%~dp0Rights.cs" "%~dp0Tools.cs" "%~dp0Plan.cs""
rem cvm.exe is the installed program: the service, the client and the tools.
"%framework%\csc.exe" /nologo /target:exe /platform:x64 /warnaserror+ /optimize+ /out:"%out%\cvm.exe" %refs% %scripts% ^
 /resource:"%out%\Helper.exe",Helper.exe /resource:"%~dp0Tools.json",Tools.json %code%
if errorlevel 1 exit /b 1
rem WindowsToVmAgentAdapter.exe is the window in the Start menu. It carries the Linux part.
"%framework%\csc.exe" /nologo /target:winexe /platform:x64 /warnaserror+ /optimize+ /main:WindowsToVm.Program /win32icon:"%~dp0Adapter.ico" /resource:"%~dp0Adapter.ico",Adapter.ico /out:"%out%\WindowsToVmAgentAdapter.exe" %refs% %scripts% ^
 /resource:"%~dp0Prepare.ps1",Prepare.ps1 /resource:"%~dp0Linux.py",Linux.py ^
 /resource:"%~dp0..\cvm",cvm /resource:"%src%\client.py",src/client.py /resource:"%src%\names.py",src/names.py ^
 %code% "%~dp0Window.cs" "%~dp0Free.cs" "%~dp0Setup.cs" "%~dp0NewMachine.cs" "%~dp0Linux.cs" "%~dp0Approval.cs" "%~dp0Main.cs" "%~dp0Web.cs" "%~dp0Product.cs" "%~dp0Program.cs"
if errorlevel 1 exit /b 1
rem WindowsToVmAgentAdapter.msi is the setup. Windows Installer does everything that it needs.
"%framework%\csc.exe" /nologo /target:exe /platform:x64 /warnaserror+ /out:"%out%\Package.exe" "%~dp0Package.cs"
if errorlevel 1 exit /b 1
"%out%\Package.exe" "%out%" "%~dp0Adapter.ico" "%near%"
exit /b %errorlevel%

:script
set "scripts=%scripts% /resource:"%src%\%1.ps1",%1.ps1"
exit /b 0
