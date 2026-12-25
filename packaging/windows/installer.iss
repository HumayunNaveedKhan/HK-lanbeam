; Built by .github/workflows/build.yml:  iscc /DSource=<bundle dir> /DOut=<dir> /DBase=<file name>
[Setup]
AppId={{6B0E2A53-7C1F-4B7C-9E53-2F0C7C4D9A11}
AppName=HK-LanBeam
AppVersion=1.0.0
AppPublisher=HS Solutions
AppCopyright=Copyright (C) 2026-27 HS Solutions. All rights reserved.
DefaultDirName={autopf}\HK-LanBeam
DisableProgramGroupPage=yes
LicenseFile=..\..\LICENSE
SetupIconFile=..\..\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\lanbeam.exe
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0
PrivilegesRequired=admin
CloseApplications=yes
WizardStyle=modern
Compression=lzma2
SolidCompression=yes
OutputDir={#Out}
OutputBaseFilename={#Base}

[Tasks]
Name: desktopicon; Description: "Create a desktop shortcut"

[Files]
Source: "{#Source}\*"; DestDir: "{app}"; Flags: recursesubdirs ignoreversion

[Icons]
Name: "{autoprograms}\HK-LanBeam"; Filename: "{app}\lanbeam.exe"
Name: "{autodesktop}\HK-LanBeam"; Filename: "{app}\lanbeam.exe"; Tasks: desktopicon

[Run]
; Other devices must be able to connect in. Private and domain networks only.
Filename: "{sys}\netsh.exe"; Parameters: "advfirewall firewall delete rule name=""HK-LanBeam"""; Flags: runhidden
Filename: "{sys}\netsh.exe"; Parameters: "advfirewall firewall add rule name=""HK-LanBeam"" dir=in action=allow program=""{app}\lanbeam.exe"" profile=private,domain"; Flags: runhidden; StatusMsg: "Allowing HK-LanBeam on private networks..."
Filename: "{app}\lanbeam.exe"; Description: "Open HK-LanBeam"; Flags: nowait postinstall skipifsilent runasoriginaluser

[UninstallRun]
Filename: "{sys}\netsh.exe"; Parameters: "advfirewall firewall delete rule name=""HK-LanBeam"""; Flags: runhidden; RunOnceId: "fw"
