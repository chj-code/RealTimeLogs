#define MyAppName "FlutterAppConsole"
#define MyAppExeName "FlutterAppConsole.exe"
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
PrivilegesRequired=lowest
OutputDir=..\..\build\windows\installer
OutputBaseFilename=FlutterAppConsole-windows-x64-setup
SetupIconFile=..\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\{#MyAppExeName}
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
ArchitecturesInstallIn64BitMode=x64compatible

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"

[Files]
Source: "..\..\build\windows\x64\runner\Release\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{autoprograms}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"
Name: "{autodesktop}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; Tasks: desktopicon

[Run]
Filename: "{app}\{#MyAppExeName}"; Description: "{cm:LaunchProgram,{#StringChange(MyAppName, '&', '&&')}}"; Flags: nowait postinstall skipifsilent

[Code]
const
  WebView2Key = 'Software\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}';
  WebView2Url = 'https://developer.microsoft.com/microsoft-edge/webview2/#download-section';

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

function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  ErrorCode: Integer;
begin
  Result := '';
  if HasWebView2 then Exit;
  Result := 'Microsoft Edge WebView2 Runtime is required. Install the Evergreen Runtime, then click Retry. For offline computers, use the Evergreen Standalone Installer.';
  { Silent installations must report the missing prerequisite, never open a browser. }
  if WizardSilent then Exit;
  if MsgBox(Result + #13#10 + #13#10 + 'Open the official Microsoft download page?',
      mbConfirmation, MB_YESNO) = IDYES then
  begin
    if not ShellExec('open', WebView2Url, '', '', SW_SHOWNORMAL, ewNoWait, ErrorCode) then
      MsgBox('Could not open the browser. Download WebView2 from:' + #13#10 + WebView2Url,
          mbError, MB_OK);
  end;
end;
