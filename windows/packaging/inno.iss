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
