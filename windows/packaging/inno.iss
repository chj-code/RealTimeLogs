#include "..\..\build\windows\prerequisites\versions.iss"
#define MyAppName "调试工具"
#define MyAppExeName MyAppName + ".exe"
; Flutter writes pubspec.yaml version into the EXE. Always package that version.
#define MyAppExePath AddBackslash(SourcePath) + "..\..\build\windows\x64\runner\Release\" + MyAppExeName
#if !FileExists(MyAppExePath)
  #error "Build Windows Release before creating the installer."
#endif
#define MyAppVersion GetStringFileInfo(MyAppExePath, "ProductVersion")
#define MyAppFileVersion GetVersionNumbersString(MyAppExePath)

[Setup]
AppId=com.biqu.flutterAppConsole
AppName={#MyAppName}
AppVersion={#MyAppVersion}
VersionInfoVersion={#MyAppFileVersion}
DefaultDirName={autopf}\{#MyAppName}
DefaultGroupName={#MyAppName}
PrivilegesRequired=admin
OutputDir=..\..\build\windows\installer
OutputBaseFilename={#MyAppName}-windows-x64-setup
SetupIconFile=..\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\{#MyAppExeName}
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0.17763

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"

[InstallDelete]
Type: files; Name: "{autoprograms}\FlutterAppConsole.lnk"; Check: IsLegacyUpgrade
Type: files; Name: "{autodesktop}\FlutterAppConsole.lnk"; Check: IsLegacyUpgrade
Type: files; Name: "{app}\FlutterAppConsole.exe"; Check: IsLegacyUpgrade

[Files]
Source: "..\..\build\windows\x64\runner\Release\*"; DestDir: "{app}"; Excludes: "prerequisites\*,INSTALL_RUNTIME.cmd,FlutterAppConsole.exe"; Flags: ignoreversion recursesubdirs createallsubdirs

#ifdef Offline
Source: "..\..\build\windows\prerequisites\vc_redist.x64.exe"; Flags: dontcopy
#endif
Source: "..\..\build\windows\prerequisites\{#WebViewInstaller}"; Flags: dontcopy

[Icons]
Name: "{autoprograms}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"
Name: "{autodesktop}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; Tasks: desktopicon

[Run]
Filename: "{app}\{#MyAppExeName}"; Description: "{cm:LaunchProgram,{#StringChange(MyAppName, '&', '&&')}}"; Flags: nowait postinstall skipifsilent runasoriginaluser; Check: CanLaunchApp

[Code]
const
  WebView2Key = 'Software\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}';

var
  RuntimeRestartRequired: Boolean;

function IsLegacyUpgrade: Boolean;
var
  PreviousDir: String;
begin
  Result := RegQueryStringValue(HKLM64,
    'Software\Microsoft\Windows\CurrentVersion\Uninstall\com.biqu.flutterAppConsole_is1',
    'InstallLocation', PreviousDir) and
    (CompareText(AddBackslash(PreviousDir), AddBackslash(ExpandConstant('{app}'))) = 0) and
    FileExists(ExpandConstant('{app}\FlutterAppConsole.exe'));
end;

function HasWebView2Version(RootKey: Integer): Boolean;
var
  Version: String;
begin
  Result := RegQueryStringValue(RootKey, WebView2Key, 'pv', Version);
  if Result then
    Result := (Trim(Version) <> '') and (Version <> '0.0.0.0');
end;

function HasWebView2: Boolean;
begin
  { Microsoft documents HKLM's 32-bit view and the per-user key. }
  Result := HasWebView2Version(HKLM32) or HasWebView2Version(HKCU);
end;

#ifdef Offline
function VersionAtLeast(Actual, Required: String): Boolean;
var
  A, B, I, Dot: Integer;
  Part: String;
begin
  Result := False;
  for I := 1 to 4 do
  begin
    Dot := Pos('.', Actual);
    if Dot = 0 then Dot := Length(Actual) + 1;
    Part := Copy(Actual, 1, Dot - 1);
    A := StrToIntDef(Part, 0);
    Delete(Actual, 1, Dot);
    Dot := Pos('.', Required);
    if Dot = 0 then Dot := Length(Required) + 1;
    B := StrToIntDef(Copy(Required, 1, Dot - 1), 0);
    Delete(Required, 1, Dot);
    if A > B then begin Result := True; Exit; end;
    if A < B then Exit;
  end;
  Result := True;
end;

function HasVcRuntime: Boolean;
var
  Version: String;
begin
  Result := False;
  if RegQueryStringValue(HKLM32, 'SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\x64', 'Version', Version) or
     RegQueryStringValue(HKLM64, 'SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\x64', 'Version', Version) then
  begin
    if Copy(Version, 1, 1) = 'v' then Delete(Version, 1, 1);
    Result := VersionAtLeast(Version, '{#RequiredVcVersion}');
  end;
end;

#endif
function InstallRuntime(FileName, Arguments: String): String;
var
  Code: Integer;
begin
  Result := '';
  ExtractTemporaryFile(FileName);
  if not Exec(ExpandConstant('{tmp}\') + FileName, Arguments, '',
      SW_HIDE, ewWaitUntilTerminated, Code) then
  begin
    Result := 'Could not start ' + FileName + '. Error: ' + IntToStr(Code);
    Exit;
  end;
  if (Code = 3010) or (Code = 1641) then
    RuntimeRestartRequired := True
  else if Code <> 0 then
    Result := FileName + ' failed (exit ' + IntToStr(Code) + '). Please retry installation.';
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
begin
  Result := '';
#ifdef Offline
  if not HasVcRuntime then
  begin
    Result := InstallRuntime('vc_redist.x64.exe', '/install /quiet /norestart');
    if Result <> '' then Exit;
    if not RuntimeRestartRequired and not HasVcRuntime then
    begin
      Result := 'VC++ runtime version verification failed. Please repair the runtime and retry.';
      Exit;
    end;
  end;
#endif
  if not HasWebView2 then
  begin
    Result := InstallRuntime('{#WebViewInstaller}', '/silent /install');
#ifndef Offline
    if Result <> '' then
      Result := Result + ' Connect to the internet or use the offline setup.';
#endif
    if Result <> '' then Exit;
    if not RuntimeRestartRequired and not HasWebView2 then
    begin
      Result := 'WebView2 installation could not be verified. Please retry.';
      Exit;
    end;
  end;
  { Finish copying the application, then offer restart and suppress auto-launch. }
end;

function NeedRestart: Boolean;
begin
  Result := RuntimeRestartRequired;
end;

function CanLaunchApp: Boolean;
begin
  Result := not RuntimeRestartRequired;
end;
