; Build with Inno Setup 6.3+ from the verified contents of the portable ZIP.
#ifndef Payload
  #error Missing Payload
#endif
#ifndef AppVersion
  #error Missing AppVersion
#endif

[Setup]
AppId=dev.nexdesk.Twinsill
AppName=Twinsill
AppVersion={#AppVersion}
AppPublisher=Twinsill
AppPublisherURL=https://github.com/itrunswap/Twinsill
VersionInfoVersion={#AppVersion}.0
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=dialog
; Scope applies to files and shortcuts only. The receiver runs as the signed-in user.
DefaultDirName={autopf}\Twinsill
DisableProgramGroupPage=yes
SetupIconFile=..\..\apps\desktop\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\twinsill_desktop.exe
OutputBaseFilename=Twinsill-{#AppVersion}-Desktop-Windows-x64-Setup
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
RestartApplications=no

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked

[Files]
Source: "{#Payload}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{autoprograms}\Twinsill"; Filename: "{app}\twinsill_desktop.exe"; WorkingDir: "{app}"
Name: "{autodesktop}\Twinsill"; Filename: "{app}\twinsill_desktop.exe"; WorkingDir: "{app}"; Tasks: desktopicon
