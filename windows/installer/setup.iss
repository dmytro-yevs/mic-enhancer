; Setup program for one user. Only the VB-CABLE driver needs administrator rights; the app itself
; downloads and installs it (app/DriverSetup.cs). Built by build.ps1 -Installer.

#ifndef Version
  #error Pass /DVersion=MAJOR.MINOR.PATCH
#endif
#define App "Mic Enhancer"
#define Exe "Mic Enhancer.exe"

[Setup]
AppId={{B0C1B6A5-6D0B-4C0E-9C55-0F2B7C9B2E41}
AppName={#App}
AppVersion={#Version}
AppVerName={#App} {#Version}
AppPublisher={#App}
AppPublisherURL=https://github.com/dmytro-yevs/mic-enhancer
VersionInfoVersion={#Version}
DefaultDirName={autopf}\{#App}
DisableDirPage=yes
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
ArchitecturesAllowed=x64os
ArchitecturesInstallIn64BitMode=x64os
MinVersion=10.0.19041
LicenseFile=..\..\LICENSE.md
InfoBeforeFile=driver.txt
SetupIconFile=..\app\Assets\app.ico
UninstallDisplayIcon={app}\{#Exe}
WizardStyle=modern
Compression=lzma2/ultra64
SolidCompression=yes
CloseApplications=no
OutputDir=..\..\dist
OutputBaseFilename=MicEnhancer-Setup-v{#Version}-windows-x64

[InstallDelete]
Type: filesandordirs; Name: "{app}\*"

[Files]
Source: "..\build\publish\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs

[Icons]
Name: "{autoprograms}\{#App}"; Filename: "{app}\{#Exe}"

[Registry]
; The app adds this value for "Launch at login".
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: none; ValueName: "{#App}"; Flags: dontcreatekey uninsdeletevalue

[Run]
Filename: "{app}\{#Exe}"; Description: "{cm:LaunchProgram,{#App}}"; Flags: nowait postinstall skipifsilent

[Code]
const
  RestartNeeded = 2; { DriverSetup.RestartNeeded }

var
  DriverNeedsRestart: Boolean;

{ Runs the app with one command and returns its exit code, -1 when it could not start. }
function RunApp(Command: String; Elevated: Boolean): Integer;
var
  Started: Boolean;
begin
  if Elevated then
    Started := ShellExec('runas', ExpandConstant('{app}\{#Exe}'), Command, '', SW_HIDE, ewWaitUntilTerminated, Result)
  else
    Started := Exec(ExpandConstant('{app}\{#Exe}'), Command, '', SW_HIDE, ewWaitUntilTerminated, Result);
  if not Started then
    Result := -1;
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
begin
  if FileExists(ExpandConstant('{app}\{#Exe}')) then
  begin
    RunApp('--quit', False);
    Sleep(1000);
  end;
  Result := '';
end;

procedure CurStepChanged(CurStep: TSetupStep);
var
  Code: Integer;
begin
  if CurStep <> ssPostInstall then
    exit;
  if RunApp('--has-driver', False) = 0 then
    exit;
  WizardForm.StatusLabel.Caption := 'Installing the VB-CABLE audio driver...';
  Code := RunApp('--install-driver', True);
  Log(Format('Driver setup exit code: %d', [Code]));
  if Code = RestartNeeded then
    DriverNeedsRestart := True
  else if Code = -1 then
    SuppressibleMsgBox('The VB-CABLE audio driver was not installed, because administrator rights were not given. Enhanced Microphone is not available without it.' + #13#10#13#10 +
      'Run this setup again and confirm the Windows prompt.', mbError, MB_OK, IDOK)
  else if Code <> 0 then
    SuppressibleMsgBox('The VB-CABLE audio driver was not installed, so Enhanced Microphone is not available yet.' + #13#10#13#10 +
      'Check the internet connection and run this setup again. Details are in ' + ExpandConstant('{localappdata}\{#App}\log.txt') + '.', mbError, MB_OK, IDOK);
end;

function NeedRestart(): Boolean;
begin
  Result := DriverNeedsRestart;
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  Code: Integer;
begin
  if CurUninstallStep <> usUninstall then
    exit;
  RunApp('--quit', False);
  if RunApp('--owns-driver', False) = 0 then
  begin
    Code := RunApp('--uninstall-driver', True);
    if Code = RestartNeeded then
      DriverNeedsRestart := True
    else if Code <> 0 then
      SuppressibleMsgBox('The VB-CABLE audio driver could not be removed. You can remove it with its own setup from www.vb-cable.com.', mbError, MB_OK, IDOK);
  end;
  Sleep(1000);
end;

function UninstallNeedRestart(): Boolean;
begin
  Result := DriverNeedsRestart;
end;
