; Built by build-installer.ps1, which stages everything in dist\stage first.
#ifndef AppVersion
  #define AppVersion "0.0.0-dev"
#endif
#ifndef FileVersion
  #define FileVersion "0.0.0.0"
#endif

[Setup]
AppId={{B4A1B14A-6E9D-4D0E-AF5B-8E64D90E2101}
AppName=JL Engine
AppVersion={#AppVersion}
AppVerName=JL Engine {#AppVersion}
AppPublisher=Jaden Lindenbach
AppPublisherURL=https://github.com/jaden688/JL_Engine-Glass
VersionInfoVersion={#FileVersion}
; Per person, no admin: the engine writes its own tools and settings, which Program Files forbids.
PrivilegesRequired=lowest
DefaultDirName={localappdata}\Programs\JL Engine
DisableProgramGroupPage=yes
DisableDirPage=auto
LicenseFile=..\..\LICENSE
SetupIconFile=jl-engine.ico
UninstallDisplayIcon={app}\JL Engine.exe
OutputDir=..\..\dist
OutputBaseFilename=JL-Engine-Setup-{#AppVersion}
Compression=lzma2/normal
SolidCompression=yes
LZMAUseSeparateProcess=yes
LZMANumBlockThreads=8
WizardStyle=modern
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
AppMutex=Local\JLEngineLauncher
MinVersion=10.0.17763

[Tasks]
Name: "desktopicon"; Description: "Create a desktop shortcut"

[InstallDelete]
; An update replaces the engine's own parts. Chats, keys and forged tools live elsewhere.
Type: filesandordirs; Name: "{app}\runtime"
Type: filesandordirs; Name: "{app}\depot"
Type: filesandordirs; Name: "{app}\python"
Type: filesandordirs; Name: "{app}\BYTE"
Type: filesandordirs; Name: "{app}\src"

[Files]
Source: "..\..\dist\stage\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{autoprograms}\JL Engine"; Filename: "{app}\JL Engine.exe"
Name: "{autodesktop}\JL Engine"; Filename: "{app}\JL Engine.exe"; Tasks: desktopicon

[Run]
Filename: "{app}\JL Engine.exe"; Parameters: "--prepare"; StatusMsg: "Warming up the engine. This takes a minute or two..."
Filename: "{app}\JL Engine.exe"; Description: "Start JL Engine"; Flags: postinstall nowait skipifsilent

[UninstallDelete]
Type: filesandordirs; Name: "{app}\runtime"
Type: filesandordirs; Name: "{app}\depot"
Type: filesandordirs; Name: "{app}\python"

[Code]
procedure CurUninstallStepChanged(Step: TUninstallStep);
begin
  if (Step = usPostUninstall) and not UninstallSilent then
    if MsgBox('Also delete your chats, API keys, browser logins and forged tools?', mbConfirmation, MB_YESNO or MB_DEFBUTTON2) = IDYES then
    begin
      DelTree(ExpandConstant('{localappdata}\JL Engine'), True, True, True);
      DelTree(ExpandConstant('{app}'), True, True, True);
    end;
end;
