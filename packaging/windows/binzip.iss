; Binzip for Windows - Inno Setup script.
; Build: stage files with scripts\stage-windows.ps1 (dotnet publish), then
;   iscc packaging\windows\binzip.iss
; Per-user install (no administrator rights needed); Explorer menus are written to HKCU.

; The version comes from the VERSION file at the repository root, like every other platform.
#define VersionFile FileOpen(AddBackslash(SourcePath) + "..\..\VERSION")
#define AppVersion Trim(FileRead(VersionFile))
#expr FileClose(VersionFile)

#ifndef StageDir
  #define StageDir "..\..\dist\windows"
#endif

[Setup]
AppId={{6F1B3C4A-2E5D-4B8A-9C61-B1A2E9D0C0DE}
AppName=Binzip
AppVersion={#AppVersion}
AppPublisher=Binzip contributors
AppPublisherURL=https://github.com/sioaeko/Binzip
DefaultDirName={localappdata}\Programs\Binzip
DefaultGroupName=Binzip
PrivilegesRequired=lowest
OutputDir=..\..\dist
OutputBaseFilename=Binzip-{#AppVersion}-windows-x64-setup
Compression=lzma2/max
SolidCompression=yes
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0.17763
WizardStyle=modern
ChangesEnvironment=yes
SetupIconFile=..\..\assets\icons\ico\Binzip.ico
UninstallDisplayIcon={app}\Binzip.exe
LicenseFile=..\..\LICENSE

[Languages]
Name: "korean"; MessagesFile: "compiler:Languages\Korean.isl"
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "shell"; Description: "{cm:ShellTask}"; Flags: checkedonce
Name: "path"; Description: "{cm:PathTask}"; Flags: unchecked

[CustomMessages]
korean.ShellTask=탐색기 오른쪽 클릭 메뉴에 Binzip 추가
english.ShellTask=Add Binzip to the Explorer right-click menu
korean.PathTask=명령줄 도구(binzip)를 PATH에 추가
english.PathTask=Add the command line tool (binzip) to PATH

[InstallDelete]
; Runtime files of the 0.1 (Swift) builds; the current ones are installed right after.
Type: files; Name: "{app}\*.dll"
Type: files; Name: "{app}\Binzip.exe.manifest"
Type: files; Name: "{app}\cli\*.dll"

[Files]
; Binzip.exe with its self-contained .NET and Windows App SDK runtime, Assets\, cli\binzip.exe,
; LICENSE.txt and THIRD_PARTY_NOTICES.md.
Source: "{#StageDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{group}\Binzip"; Filename: "{app}\Binzip.exe"
Name: "{group}\{cm:UninstallProgram,Binzip}"; Filename: "{uninstallexe}"

[Registry]
Root: HKCU; Subkey: "Environment"; ValueType: expandsz; ValueName: "Path"; ValueData: "{olddata};{app}\cli"; \
  Tasks: path; Check: NeedsAddPath(ExpandConstant('{app}\cli'))

[Run]
Filename: "{app}\Binzip.exe"; Parameters: "--register"; Tasks: shell; Flags: runhidden
Filename: "{app}\Binzip.exe"; Description: "{cm:LaunchProgram,Binzip}"; Flags: nowait postinstall skipifsilent

[UninstallRun]
Filename: "{app}\Binzip.exe"; Parameters: "--unregister"; Flags: runhidden; RunOnceId: "BinzipUnregister"

[Code]
function NeedsAddPath(Dir: string): Boolean;
var
  Current: string;
begin
  if not RegQueryStringValue(HKCU, 'Environment', 'Path', Current) then
    Current := '';
  Result := Pos(';' + Uppercase(Dir) + ';', ';' + Uppercase(Current) + ';') = 0;
end;
