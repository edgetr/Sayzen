; Build with scripts/windows/build.ps1, Inno Setup 6.4+.
; Directive and command-line references: docs/WINDOWS-PORT.md, Shipping recipe.
#ifndef AppVersion
  #error AppVersion is required
#endif
#ifndef StageDir
  #error StageDir is required
#endif
#ifndef OutputDir
  #error OutputDir is required
#endif
[Setup]
AppId=Sayzen
AppName=Sayzen
AppVersion={#AppVersion}
AppPublisher=Edgetr
DefaultDirName={localappdata}\Programs\Sayzen
DisableDirPage=yes
DefaultGroupName=Sayzen
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
OutputDir={#OutputDir}
OutputBaseFilename=Sayzen-{#AppVersion}-setup
Compression=lzma2
SolidCompression=yes
CloseApplications=yes
RestartApplications=no
UninstallDisplayIcon={app}\Sayzen.exe
WizardStyle=modern

[Languages]
Name: "en"; MessagesFile: "compiler:Default.isl"

; Stage includes three shared speech cores, every MSVC x64 CPU variant, and Vulkan.
; build.ps1 requires all nine CPU variants and audits every PE before ISCC runs.
[Files]
Source: "{#StageDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{userprograms}\Sayzen"; Filename: "{app}\Sayzen.exe"

[Run]
; Explicit launch also works when Sayzen exited before Restart Manager saw it.
Filename: "{app}\Sayzen.exe"; Flags: nowait; Check: IsUpdate
Filename: "{app}\Sayzen.exe"; Flags: nowait postinstall skipifsilent; Check: NotUpdate

[Code]
function IsUpdate: Boolean;
var I: Integer;
begin
  Result := False;
  for I := 1 to ParamCount do
    if CompareText(ParamStr(I), '--sayzen-update') = 0 then Result := True;
end;

function NotUpdate: Boolean;
begin
  Result := not IsUpdate;
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
begin
  { Silent uninstall always preserves data. Never delete it during an upgrade. }
  if (CurUninstallStep = usPostUninstall) and not UninstallSilent then
    if MsgBox(CustomMessage('RemoveData'), mbConfirmation, MB_YESNO or MB_DEFBUTTON2) = IDYES then
      DelTree(ExpandConstant('{localappdata}\Sayzen'), True, True, True);
end;

#include MessagesFile
