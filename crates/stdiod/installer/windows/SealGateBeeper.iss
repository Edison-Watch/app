; SealGate for Beeper - the Windows setup program.
;
; Installs the sealgate-stdiod daemon and a private Node runtime, then walks
; the person through what only they can do: approve this PC in the browser,
; sign in to Beeper, click Allow in Beeper. Each step is a
; `sealgate-stdiod setup ...` command (crates/sealgate-stdiod/src/setup); this
; script only asks for them in order and shows what they report.
;
; Built by build.ps1, which stages the files and passes the defines below.
; Each backend's copy is its own product: its own Add/Remove entry, install
; folder and stdiod install record (see Edition* below). An uninstaller always
; removes its whole entry, so one entry for two backends would leave the one
; the person keeps without an uninstaller.
;
; Updates: this setup installs only the daemon it carries (AppVersion), never
; one from the internet, and never over a NEWER daemon already installed - an
; older setup keeps the newer exe. It records itself as the daemon's source
; (install-receipt.json, source "windows-installer"). The exe is a plain file,
; so 'sealgate-stdiod update' or a newer setup program can each update it; the
; receipt says who did last. Copies installed before the copies became
; separate products share Programs\sealgate-stdiod with install-beeper.ps1.

; ExecAndCaptureOutput, which shows each step's output, arrived in 6.3.
#if Ver < EncodeVer(6, 3, 0)
  #error Inno Setup 6.3 or newer is required
#endif

#ifndef Backend
  #define Backend "https://beeper.sealgate.ai"
#endif
; The stdiod profile for this setup's sign-in. Empty: the one stdiod names
; for the backend (beeper.sealgate.ai -> beeper), which is the usual case.
#ifndef Profile
  #define Profile ""
#endif
#ifndef AppVersion
  #define AppVersion "0.0.0"
#endif

; The product each backend's copy is. EditionAppId must never change for a
; copy that shipped: Windows finds the installed copy to upgrade by it. The
; Beeper edition (and a local or custom build) keeps the AppId every copy used
; before the copies became separate products, so upgrades find their folder
; (Inno reuses the previous folder, Programs\sealgate-stdiod for them).
#if Pos("://dashboard.sealgate.ai", Backend) > 0
  #define EditionAppId "{{2E5DC6BF-53D5-42D7-B754-4A2E6A196E63}"
  #define EditionName "SealGate Gateway"
  #define EditionShort "SealGate Gateway"
  #define EditionDir "SealGate-Gateway"
  #define EditionInstaller "gateway-setup"
  #define EditionKey "{2E5DC6BF-53D5-42D7-B754-4A2E6A196E63}_is1"
  ; Before the copies became separate products, this copy installed under the
  ; Beeper edition's AppId: it takes that entry over (OldGatewayCopy).
  ; A Beeper edition from then under that AppId stops this setup until the
  ; Beeper setup updates it (OldBeeperCopy).
  #define TakesOverOldEntry
  #define EditionProfile "release"
#elif Pos("://demo-beeper-backend.up.railway.app", Backend) > 0
  #define EditionAppId "{{73EED543-7BFE-4FF7-9739-88F8F9F06E8A}"
  #define EditionName "SealGate Beeper for ChatGPT (demo)"
  #define EditionShort "SealGate ChatGPT (demo)"
  #define EditionDir "SealGate-ChatGPT-Demo"
  #define EditionInstaller "beeper-demo-setup"
  #define EditionKey "{73EED543-7BFE-4FF7-9739-88F8F9F06E8A}_is1"
#else
  #define EditionAppId "{{6F1E9B7C-2D4A-4E7B-9C3F-5A8D1B2E4C60}"
  #define EditionName "SealGate Beeper for ChatGPT"
  #define EditionShort "SealGate ChatGPT"
  #define EditionDir "SealGate-ChatGPT"
  #define EditionInstaller "beeper-setup"
  #define EditionKey "{6F1E9B7C-2D4A-4E7B-9C3F-5A8D1B2E4C60}_is1"
#endif
; The uninstall keys of every copy, to find the others (no trailing brace).
#define AllEditionKeys "{6F1E9B7C-2D4A-4E7B-9C3F-5A8D1B2E4C60}_is1,{2E5DC6BF-53D5-42D7-B754-4A2E6A196E63}_is1,{73EED543-7BFE-4FF7-9739-88F8F9F06E8A}_is1"
#define OldAppKey "{6F1E9B7C-2D4A-4E7B-9C3F-5A8D1B2E4C60}_is1"
; The numeric part of AppVersion (0.6.19 for 0.6.19-beta.3): Windows file
; versions take numbers only. build.ps1 passes it.
#ifndef FileVersion
  #define FileVersion "0.0.0"
#endif
#ifndef Stage
  #define Stage "stage"
#endif
#ifndef OutputName
  #define OutputName "SealGate-Beeper-Setup"
#endif
; build.ps1 -SignCommand: the setup, its uninstaller and the daemon are signed
; with the "sealgate" sign tool it passes to ISCC.
#ifdef Sign
  #define SignFlag " signonce"
#else
  #define SignFlag ""
#endif

[Setup]
AppId={#EditionAppId}
AppName={#EditionName}
AppVersion={#AppVersion}
VersionInfoVersion={#FileVersion}
VersionInfoTextVersion={#AppVersion}
VersionInfoProductTextVersion={#AppVersion}
AppPublisher=SealGate
AppPublisherURL=https://sealgate.ai
DefaultDirName={localappdata}\Programs\{#EditionDir}
DisableDirPage=yes
DisableProgramGroupPage=yes
DisableReadyPage=yes
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
OutputBaseFilename={#OutputName}
WizardStyle=modern
Compression=lzma2
SolidCompression=yes
ChangesEnvironment=yes
UninstallDisplayName={#EditionName}
UninstallDisplayIcon={app}\sealgate-stdiod.exe
#ifdef Sign
SignTool=sealgate
SignedUninstaller=yes
#endif
; Images from assets/make_images.py, one per DPI; Inno picks the closest.
DisableWelcomePage=no
SetupIconFile=assets\setup.ico
WizardImageFile=assets\banner-164.bmp,assets\banner-192.bmp,assets\banner-246.bmp,assets\banner-273.bmp,assets\banner-328.bmp,assets\banner-355.bmp,assets\banner-410.bmp
WizardSmallImageFile=assets\header-55.bmp,assets\header-64.bmp,assets\header-83.bmp,assets\header-92.bmp,assets\header-110.bmp,assets\header-119.bmp,assets\header-138.bmp

[Messages]
WelcomeLabel1=Welcome to {#EditionName}
WelcomeLabel2=This sets up SealGate on this computer and connects it to Beeper, so your AI assistant can read and send your messages safely.%n%nIt takes three short steps: sign in to SealGate, set up Beeper, and allow SealGate in Beeper.
; Inno adds this line under the welcome text; the buttons read Install and Exit.
ClickNext=Click Install to continue, or Exit to close Setup.

[Files]
; IsArm64 rather than the architecture filter: x64compatible also matches an
; ARM PC, which must get the native build.
; BundledDaemonWanted: never over a newer daemon (see the Updates note above).
Source: "{#Stage}\x64\sealgate-stdiod.exe"; DestDir: "{app}"; Check: (not IsArm64) and BundledDaemonWanted; Flags: ignoreversion{#SignFlag}
Source: "{#Stage}\arm64\sealgate-stdiod.exe"; DestDir: "{app}"; Check: IsArm64 and BundledDaemonWanted; Flags: ignoreversion{#SignFlag}
; The daemon looks for npx in <exe dir>\runtimes\node on its own.
Source: "{#Stage}\x64\node\*"; DestDir: "{app}\runtimes\node"; Check: not IsArm64; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "{#Stage}\arm64\node\*"; DestDir: "{app}\runtimes\node"; Check: IsArm64; Flags: ignoreversion recursesubdirs createallsubdirs

[Registry]
; `sealgate-stdiod` on the user's PATH, as the install script does.
Root: HKCU; Subkey: "Environment"; ValueType: expandsz; ValueName: "Path"; ValueData: "{olddata};{app}"; Check: NeedsAddPath(ExpandConstant('{app}'))

[UninstallDelete]
; The folder belongs to SealGate alone: also remove what this setup did not
; install itself (an earlier PowerShell install, files written at run time).
; The sign-in, logs and Beeper access live in the user's profile; the
; uninstaller removes them too unless the user keeps them (UninstallData).
Type: filesandordirs; Name: "{app}"

[Code]
const
  UNINSTALL_KEY = 'Software\Microsoft\Windows\CurrentVersion\Uninstall';
  { Set when this setup installed Beeper, so the uninstaller offers to remove
    it ticked. Removed with SealGate's settings. }
  SEALGATE_KEY = 'Software\SealGate\Beeper';
  INSTALLED_BEEPER = 'InstalledBeeper';
  EXIT_OK = 0;
  EXIT_NOT_YET = 2;
  EXIT_STOPPED = 130;
  { stdiod's record of this setup's install (install --installer). }
  INSTALLER_ID = '{#EditionInstaller}';
  { The steps that wait for the person, and so run in the background. }
  STEP_NONE = 0;
  STEP_LOGIN = 1;
  STEP_BEEPER = 2;
  STEP_APPROVE = 3;
  { Restarting Beeper: after its first-run setup (Beeper page), and before
    asking again after a missed Allow (Allow page). }
  STEP_RESTART = 4;
  STEP_RESTART_ALLOW = 5;
  { Waiting for an admin to approve Beeper in the dashboard. }
  STEP_WAIT_APPROVED = 6;
  APPROVE_TIMEOUT = 180;
  APPROVED_TIMEOUT = 900;
  EXIT_DECLINED = 3;
  { What the Beeper page found, which decides its text and big button. }
  BEEPER_CHECKING = 0;
  BEEPER_READY = 1;
  BEEPER_NOT_READY = 2;
  BEEPER_RETRY = 3;
  { Where a Beeper that is not ready yet stands: waiting for the first-run
    sign-in (Continue restarts it), or for MCP, before or after a restart. }
  STAGE_SIGN_IN = 0;
  STAGE_MCP = 1;
  STAGE_RESTARTED = 2;
  { A tick-list row's state. }
  RS_PENDING = 0;
  RS_BUSY = 1;
  RS_DONE = 2;
  RS_FAILED = 3;
  RS_SKIPPED = 4;
  { Row icons: glyphs of the icon font every Windows 10+ has. }
  GLYPH_FONT = 'Segoe MDL2 Assets';
  GLYPH_DONE = #$E930;
  GLYPH_PENDING = #$EA3A;
  GLYPH_FAILED = #$E783;
  GLYPH_SKIPPED = #$E738;
  GLYPH_BROWSER = #$E774;
  GLYPH_DOWNLOAD = #$E896;
  GLYPH_PACKAGE = #$E7B8;
  GLYPH_WAIT = #$E823;
  GLYPH_SYNC = #$E895;
  { Colours, as $BBGGRR. }
  CLR_DONE = $0F7B0F;
  CLR_BUSY = $C06700;
  CLR_FAILED = $1C2BC4;
  CLR_PENDING = $9A9A9A;
  CLR_MUTED = $6B6B6B;

var
  SignInPage, BeeperPage, AllowPage: TOutputMsgMemoWizardPage;
  SignInButton, BeeperButton, AllowButton, OtherAccountButton: TNewButton;
  Backend: String;
  { Whether this PC was already signed in to Backend when the sign-in page
    opened, and whether the person asked to use another account instead. }
  AlreadySignedIn, UseOtherAccount: Boolean;
  { The signed-in account's email, when the backend says (it may not). }
  SignedInEmail: String;
  { The step running in the background, the page and row it reports to,
    and the files it is followed through (src/setup/stepio.rs). }
  StepKind, StepRow: Integer;
  StepPage: TOutputMsgMemoWizardPage;
  StepOut, StepRc, StepStop: String;
  StepTimer, StepStarted: LongWord;
  { Set while moving on after a step succeeded, so NextButtonClick can tell
    that from the person pressing Skip. }
  Advancing: Boolean;
  { What each page achieved, for the last page. }
  SignInDone, BeeperDone, AllowDone: Boolean;
  { The backend queued Beeper for an admin, and whether it was approved. }
  ServerPending, ServerApproved: Boolean;
  BeeperState, BeeperStage: Integer;
  { Beeper had never run on this account when setup started. Its first-run
    setup swallows SealGate's request to be let in, and only a restart clears
    it, so the Beeper page waits for the person and then restarts it. }
  BeeperFresh: Boolean;
  { The last Allow timed out: restart Beeper before asking again. }
  AllowMissed: Boolean;
  { The uninstall window's choices, and the Beeper it found. }
  UninstallData, UninstallBeeper, HasBeeper: Boolean;
  { This setup's stdiod profile, looked up once. }
  ProfileCache: String;
  ProfileLooked: Boolean;
  BeeperKey, BeeperCommand, BeeperExe: String;
  ClosingEarly: Boolean;
  { The tick lists: one row is an icon, a label, a detail on the right and
    an optional progress bar under it, shown while the row is busy. }
  RowIcon, RowText, RowDetail: array of TNewStaticText;
  RowBar: array of TNewProgressBar;
  RowBusyGlyph: array of String;
  RowState, RowRight: array of Integer;
  RowCount: Integer;
  RowLogin, RowStart: Integer;
  RowCheck, RowDownload, RowInstall, RowSignIn, RowRestartBeeper, RowMcp: Integer;
  RowRegister, RowAllow, RowRestart: Integer;
  RowApproveServer: Integer;
  RowSummary: Integer;
  { Opt-in on the finished page: keep this PC awake while plugged in. }
  KeepAwakeBox: TNewCheckBox;
  KeepAwakeHint: TNewStaticText;
  KeepAwakeApplied: Boolean;
  LaidOut: Boolean;
#ifdef DebugUi
  DebugButton: TNewButton;
  DebugState: Integer;
#endif
  { The daemon version found before installing ('' when none ran), and
    whether it is newer than the one this setup carries, so it is kept. }
  InstalledDaemonAtStart: String;
  KeepInstalledDaemon: Boolean;
  { The daemon was registered to start at logon before this setup stopped
    it, and the files are now in place. }
  ServiceWasRegistered, FilesInstalled: Boolean;
  { This setup replaces an old entry of the same backend (OldGatewayCopy):
    the folder that entry installed to. }
  TakingOver: Boolean;
  OldDir: String;

function SetTimer(hWnd, nIDEvent, uElapse, lpTimerFunc: LongWord): LongWord;
  external 'SetTimer@user32.dll stdcall';
function KillTimer(hWnd, uIDEvent: LongWord): LongWord;
  external 'KillTimer@user32.dll stdcall';
function WinTickCount(): LongWord;
  external 'GetTickCount@kernel32.dll stdcall';
function GetSystemMenu(hWnd: HWND; bRevert: BOOL): LongWord;
  external 'GetSystemMenu@user32.dll stdcall';
function EnableMenuItem(hMenu, uIDEnableItem, uEnable: LongWord): BOOL;
  external 'EnableMenuItem@user32.dll stdcall';

{ The deployment this setup program is for, or /backend=URL for testing. }
function GetBackend(): String;
begin
  Result := ExpandConstant('{param:backend|{#Backend}}');
end;

{ Another copy of this setup (another backend's) is installed: it uses Beeper
  and Beeper's sign-in too, so this one's uninstaller leaves them. }
function OtherCopyInstalled(): Boolean;
var
  Keys, Key: String;
  Comma: Integer;
begin
  Result := False;
  Keys := '{#AllEditionKeys}' + ',';
  while Keys <> '' do
  begin
    Comma := Pos(',', Keys);
    Key := Copy(Keys, 1, Comma - 1);
    Delete(Keys, 1, Comma);
    if (Key <> '{#EditionKey}') and RegKeyExists(HKCU, UNINSTALL_KEY + '\' + Key) then
      Result := True;
  end;
end;

{ stdiod's config folder: the sign-ins, one folder per backend. }
function ConfigRoot(): String;
begin
  Result := ExpandConstant('{%USERPROFILE}\.config\sealgate-stdiod');
end;

{ Whether stdiod has an install record matching Pattern (in its installs
  folder, e.g. 'oneliner-*.json') other than this setup's and the desktop
  app's. }
function OtherInstallRecord(Pattern: String): Boolean;
var
  Found: TFindRec;
  Id: String;
begin
  Result := False;
  if not FindFirst(ConfigRoot() + '\installs\' + Pattern, Found) then
    exit;
  try
    repeat
      Id := ChangeFileExt(Found.Name, '');
      if (Id <> INSTALLER_ID) and (Id <> 'desktop') then
        Result := True;
    until Result or not FindNext(Found);
  finally
    FindClose(Found);
  end;
end;

#ifdef TakesOverOldEntry
{ An entry under the old shared AppId that really is this backend's copy:
  installed before the copies became separate products. It signed in to this
  backend only (in the root, or already moved to its profile by a newer
  stdiod), and the Beeper edition never recorded itself there. }
function OldGatewayCopy(): Boolean;
var
  Config: AnsiString;
begin
  Result := False;
  if not RegKeyExists(HKCU, UNINSTALL_KEY + '\{#OldAppKey}') then
    exit;
  if FileExists(ConfigRoot() + '\installs\beeper-setup.json') or
    DirExists(ConfigRoot() + '\profiles\beeper') then
    exit;
  if LoadStringFromFile(ConfigRoot() + '\config.toml', Config) and
    (Pos(GetBackend(), String(Config)) > 0) then
    Result := True
  else
    Result := DirExists(ConfigRoot() + '\profiles\{#EditionProfile}');
end;
#endif

{ The stdiod profile of this setup's sign-in: /profile=NAME, the Profile
  define, or the one stdiod names for the backend. '' when the exe cannot
  tell (one from before profiles), and the commands then run without it. }
function DaemonExe(): String; forward;
function ProfileName(): String;
var
  ResultCode: Integer;
  Captured: TExecOutput;
begin
  if not ProfileLooked then
  begin
    ProfileCache := ExpandConstant('{param:profile|{#Profile}}');
    { stdout only: the daemon logs to stderr. }
    if (ProfileCache = '') and FileExists(DaemonExe()) and
      ExecAndCaptureOutput(DaemonExe(), 'profiles --name-for "' + GetBackend() + '"', '',
        SW_HIDE, ewWaitUntilTerminated, ResultCode, Captured) and
      (ResultCode = EXIT_OK) and (GetArrayLength(Captured.StdOut) > 0) then
      ProfileCache := Trim(Captured.StdOut[GetArrayLength(Captured.StdOut) - 1]);
    { A name is lowercase letters, digits and hyphens: anything else is not
      one (an exe from before profiles printing its usage). }
    if Pos(' ', ProfileCache) > 0 then
      ProfileCache := '';
    ProfileLooked := True;
    Log('stdiod profile: ' + ProfileCache);
  end;
  Result := ProfileCache;
end;

{ '--profile "<name>" ' to put before a command that uses the sign-in. A
  global flag goes before the subcommand. }
function ProfileArg(): String;
begin
  if ProfileName() <> '' then
    Result := '--profile "' + ProfileName() + '" '
  else
    Result := '';
end;

function NeedsAddPath(Dir: String): Boolean;
var
  Path: String;
begin
  if not RegQueryStringValue(HKCU, 'Environment', 'Path', Path) then
    Path := '';
  Result := Pos(';' + Uppercase(Dir) + ';', ';' + Uppercase(Path) + ';') = 0;
end;

function DaemonExe(): String;
begin
  Result := ExpandConstant('{app}\sealgate-stdiod.exe');
end;

{ Run one quick daemon command hidden, wait for it, and return its exit code
  with what it printed. -1 when it could not be started at all. }
function Stdiod(Params: String; var Output: String): Integer;
var
  ResultCode, I: Integer;
  Captured: TExecOutput;
begin
  Output := '';
  if not ExecAndCaptureOutput(DaemonExe(), Params, '', SW_HIDE,
      ewWaitUntilTerminated, ResultCode, Captured) then
  begin
    Output := SysErrorMessage(ResultCode);
    Result := -1;
    exit;
  end;
  for I := 0 to GetArrayLength(Captured.StdOut) - 1 do
    Output := Output + Captured.StdOut[I] + #13#10;
  for I := 0 to GetArrayLength(Captured.StdErr) - 1 do
    Output := Output + Captured.StdErr[I] + #13#10;
  Result := ResultCode;
end;

{ ---- Daemon version: install only what this setup carries, never older ---- }

{ The version the installed exe reports ('sealgate-stdiod 0.6.23' -> '0.6.23');
  '' when there is none or it does not run. }
function InstalledDaemonVersion(): String;
var
  Output: String;
  P: Integer;
begin
  Result := '';
  if not FileExists(DaemonExe()) then
    exit;
  if Stdiod('--version', Output) <> 0 then
    exit;
  Output := Trim(Output);
  P := Pos(#13, Output);
  if P > 0 then
    Output := Copy(Output, 1, P - 1);
  P := Pos(' ', Output);
  while P > 0 do
  begin
    Output := Copy(Output, P + 1, Length(Output));
    P := Pos(' ', Output);
  end;
  Result := Output;
end;

{ The dot-separated part of S starting at P; moves P past it and its dot. }
function NextVersionPart(S: String; var P: Integer): String;
begin
  Result := '';
  while (P <= Length(S)) and (S[P] <> '.') do
  begin
    Result := Result + S[P];
    P := P + 1;
  end;
  P := P + 1;
end;

function IsDigits(S: String): Boolean;
var
  I: Integer;
begin
  Result := Length(S) > 0;
  for I := 1 to Length(S) do
    if (S[I] < '0') or (S[I] > '9') then
      Result := False;
end;

{ Dot-separated identifiers: numeric ones numerically, others as text; with
  the shared parts equal, more parts sorts later. -1, 0 or 1. }
function CompareDotted(A, B: String): Integer;
var
  PA, PB: Integer;
  X, Y: String;
begin
  Result := 0;
  PA := 1;
  PB := 1;
  while Result = 0 do
  begin
    if (PA > Length(A)) and (PB > Length(B)) then
      exit;
    if PA > Length(A) then
    begin
      Result := -1;
      exit;
    end;
    if PB > Length(B) then
    begin
      Result := 1;
      exit;
    end;
    X := NextVersionPart(A, PA);
    Y := NextVersionPart(B, PB);
    if IsDigits(X) and IsDigits(Y) then
    begin
      if StrToInt64Def(X, 0) > StrToInt64Def(Y, 0) then
        Result := 1
      else if StrToInt64Def(X, 0) < StrToInt64Def(Y, 0) then
        Result := -1;
    end
    else if CompareStr(X, Y) > 0 then
      Result := 1
    else if CompareStr(X, Y) < 0 then
      Result := -1;
  end;
end;

{ Drops SemVer build metadata ('0.6.9+build' -> '0.6.9'); build.ps1 accepts
  a +suffix, and it must not take part in the order. }
function StripBuildMetadata(V: String): String;
var
  P: Integer;
begin
  Result := V;
  P := Pos('+', V);
  if P > 0 then
    Result := Copy(V, 1, P - 1);
end;

{ SemVer order, the same rules as the install scripts and the daemon: X.Y.Z
  numerically, then a release above its own prereleases (0.6.23-beta.4 <
  0.6.23), then the prerelease parts. Build metadata (+...) is ignored.
  '' (no daemon) sorts below everything. }
function CompareVersions(A, B: String): Integer;
var
  DA, DB: Integer;
  CoreA, CoreB, PreA, PreB: String;
begin
  A := StripBuildMetadata(A);
  B := StripBuildMetadata(B);
  if (A = '') or (B = '') then
  begin
    if A = B then
      Result := 0
    else if A = '' then
      Result := -1
    else
      Result := 1;
    exit;
  end;
  DA := Pos('-', A);
  DB := Pos('-', B);
  CoreA := A; PreA := '';
  CoreB := B; PreB := '';
  if DA > 0 then
  begin
    CoreA := Copy(A, 1, DA - 1);
    PreA := Copy(A, DA + 1, Length(A));
  end;
  if DB > 0 then
  begin
    CoreB := Copy(B, 1, DB - 1);
    PreB := Copy(B, DB + 1, Length(B));
  end;
  Result := CompareDotted(CoreA, CoreB);
  if Result <> 0 then
    exit;
  if PreA = PreB then
    Result := 0
  else if PreA = '' then
    Result := 1
  else if PreB = '' then
    Result := -1
  else
    Result := CompareDotted(PreA, PreB);
end;

{ [Files] Check for the daemon exe: false when a newer one is installed. }
function BundledDaemonWanted(): Boolean;
begin
  Result := not KeepInstalledDaemon;
end;

{ Next to the daemon's config, as the install scripts do: who installed the
  daemon, at which version. }
{ S as the inside of a JSON string, in plain ASCII: backslash and quote
  escaped, anything outside ASCII as \uXXXX. SaveStringToFile writes the
  ANSI code page, so a profile folder with an accented or non-Latin name
  written as is would not be UTF-8, and the daemon and the PowerShell script could not
  read the receipt. }
function JsonEscape(S: String): String;
var
  I, Code: Integer;
begin
  Result := '';
  for I := 1 to Length(S) do begin
    Code := Ord(S[I]);
    if (S[I] = '\') or (S[I] = '"') then
      Result := Result + '\' + S[I]
    else if (Code < 32) or (Code > 126) then
      Result := Result + Format('\u%.4x', [Code])
    else
      Result := Result + S[I];
  end;
end;

{ Records that this setup program put the daemon there last. The old receipt
  goes first, so a stale one (from install-beeper.ps1 or 'sealgate-stdiod
  update') is not left naming the wrong source. Without any receipt, the
  uninstaller next to the exe still marks it as this program's. The receipt
  only records who; nothing is blocked by it, so a failed write is logged. }
procedure WriteInstallReceipt();
var
  Dir, Path, Bin, Channel: String;
begin
  Dir := ExpandConstant('{%USERPROFILE}') + '\.config\sealgate-stdiod';
  Path := Dir + '\install-receipt.json';
  Bin := JsonEscape(DaemonExe());
  if Pos('-', '{#AppVersion}') > 0 then
    Channel := 'beta'
  else
    Channel := 'stable';
  if FileExists(Path) and not DeleteFile(Path) then
    Log('Could not remove the old install receipt ' + Path);
  if ForceDirectories(Dir) and SaveStringToFile(Path,
    '{"source":"windows-installer","tag":"v{#AppVersion}","version":"{#AppVersion}","channel":"' +
    Channel + '","bin":"' + Bin + '","installed_at":"' +
    GetDateTimeString('yyyy/mm/dd hh:nn:ss', '-', ':') + '"}' + #13#10, False) then
    exit;
  Log('Could not write the install receipt ' + Path);
end;

procedure RemoveFromPath(Dir: String); forward;

{ The old entry's folder holds a PowerShell install's exe too: keep the exe,
  remove only the old uninstaller. }
procedure RemoveOldEntry();
begin
  RegDeleteKeyIncludingSubkeys(HKCU, UNINSTALL_KEY + '\{#OldAppKey}');
  if OldDir = '' then
    exit;
  if OtherInstallRecord('oneliner-*.json') then
  begin
    DeleteFile(OldDir + '\unins000.exe');
    DeleteFile(OldDir + '\unins000.dat');
    Log('took over the old entry; kept ' + OldDir + ' for the PowerShell install');
  end
  else
  begin
    RemoveFromPath(OldDir);
    DelTree(OldDir, True, True, True);
    Log('took over the old entry and removed ' + OldDir);
  end;
end;

procedure CurStepChanged(CurStep: TSetupStep);
begin
  if CurStep = ssPostInstall then
  begin
    FilesInstalled := True;
    if not KeepInstalledDaemon then
      WriteInstallReceipt();
    if TakingOver then
      RemoveOldEntry();
  end;
end;

{ ---- Tick lists ---- }

function AddRow(Parent: TWinControl; Left, Right: Integer; Caption, BusyGlyph: String;
  WithBar: Boolean): Integer;
var
  I: Integer;
begin
  I := RowCount;
  RowCount := RowCount + 1;
  SetArrayLength(RowIcon, RowCount);
  SetArrayLength(RowText, RowCount);
  SetArrayLength(RowDetail, RowCount);
  SetArrayLength(RowBar, RowCount);
  SetArrayLength(RowBusyGlyph, RowCount);
  SetArrayLength(RowState, RowCount);
  SetArrayLength(RowRight, RowCount);

  RowIcon[I] := TNewStaticText.Create(Parent);
  RowIcon[I].Parent := Parent;
  RowIcon[I].Font.Name := GLYPH_FONT;
  RowIcon[I].Font.Size := 11;
  RowIcon[I].Left := Left;

  RowText[I] := TNewStaticText.Create(Parent);
  RowText[I].Parent := Parent;
  RowText[I].Caption := Caption;
  RowText[I].Left := Left + ScaleX(26);

  RowDetail[I] := TNewStaticText.Create(Parent);
  RowDetail[I].Parent := Parent;
  RowDetail[I].Font.Color := CLR_MUTED;

  RowBar[I] := nil;
  if WithBar then
  begin
    RowBar[I] := TNewProgressBar.Create(Parent);
    RowBar[I].Parent := Parent;
    RowBar[I].Left := Left + ScaleX(26);
    RowBar[I].Width := Right - RowBar[I].Left;
    RowBar[I].Height := ScaleY(6);
    RowBar[I].Min := 0;
    RowBar[I].Max := 100;
    RowBar[I].Visible := False;
  end;
  RowBusyGlyph[I] := BusyGlyph;
  RowRight[I] := Right;
  RowState[I] := -1;
  Result := I;
end;

{ Stack rows First..Last from Top; returns the bottom. }
function LayoutRows(First, Last, Top: Integer): Integer;
var
  I: Integer;
begin
  for I := First to Last do
  begin
    RowIcon[I].Top := Top;
    RowText[I].Top := Top + ScaleY(2);
    RowDetail[I].Top := Top + ScaleY(2);
    Top := Top + ScaleY(24);
    if (RowBar[I] <> nil) and RowBar[I].Visible then
    begin
      RowBar[I].Top := Top - ScaleY(2);
      Top := Top + ScaleY(10);
    end;
  end;
  Result := Top;
end;

{ Stack a page: its text, big button, the optional small button under it,
  its rows, then the output box when it has something to show. }
procedure LayoutActionPage(Page: TOutputMsgMemoWizardPage; Button, Extra: TNewButton;
  First, Last: Integer);
var
  Bottom, Room: Integer;
begin
  Page.SubCaptionLabel.AdjustHeight();
  Button.Top := Page.SubCaptionLabel.Top + Page.SubCaptionLabel.Height + ScaleY(12);
  Bottom := Button.Top + Button.Height;
  if (Extra <> nil) and Extra.Visible then
  begin
    Extra.Top := Bottom + ScaleY(6);
    Extra.Left := (Page.SurfaceWidth - Extra.Width) div 2;
    Bottom := Extra.Top + Extra.Height;
  end;
  Bottom := LayoutRows(First, Last, Bottom + ScaleY(18));
  Room := Page.SurfaceHeight;
#ifdef DebugUi
  if Page = SignInPage then
    Room := Room - DebugButton.Height - ScaleY(6);
#endif
  Page.RichEditViewer.Top := Bottom + ScaleY(4);
  Page.RichEditViewer.Height := Room - Page.RichEditViewer.Top;
  Page.RichEditViewer.Visible := (Page.RichEditViewer.Text <> '') and
    (Page.RichEditViewer.Height > ScaleY(30));
end;

procedure Relayout();
begin
  if not LaidOut then
    exit;
  LayoutActionPage(SignInPage, SignInButton, OtherAccountButton, RowLogin, RowStart);
  LayoutActionPage(BeeperPage, BeeperButton, nil, RowCheck, RowMcp);
  LayoutActionPage(AllowPage, AllowButton, nil, RowRegister, RowApproveServer);
end;

procedure SetRow(I, State: Integer; Detail: String);
var
  WasBar: Boolean;
begin
  if (RowState[I] = State) and (RowDetail[I].Caption = Detail) then
    exit;
  RowState[I] := State;
  case State of
    RS_PENDING:
      begin
        RowIcon[I].Caption := GLYPH_PENDING;
        RowIcon[I].Font.Color := CLR_PENDING;
        RowText[I].Font.Color := CLR_MUTED;
      end;
    RS_BUSY:
      begin
        RowIcon[I].Caption := RowBusyGlyph[I];
        RowIcon[I].Font.Color := CLR_BUSY;
        RowText[I].Font.Color := clWindowText;
      end;
    RS_DONE:
      begin
        RowIcon[I].Caption := GLYPH_DONE;
        RowIcon[I].Font.Color := CLR_DONE;
        RowText[I].Font.Color := clWindowText;
      end;
    RS_FAILED:
      begin
        RowIcon[I].Caption := GLYPH_FAILED;
        RowIcon[I].Font.Color := CLR_FAILED;
        RowText[I].Font.Color := clWindowText;
      end;
    RS_SKIPPED:
      begin
        RowIcon[I].Caption := GLYPH_SKIPPED;
        RowIcon[I].Font.Color := CLR_PENDING;
        RowText[I].Font.Color := CLR_MUTED;
      end;
  end;
  RowDetail[I].Caption := Detail;
  RowDetail[I].Left := RowRight[I] - RowDetail[I].Width;
  if RowBar[I] <> nil then
  begin
    WasBar := RowBar[I].Visible;
    RowBar[I].Visible := State = RS_BUSY;
    if WasBar <> RowBar[I].Visible then
      Relayout();
  end;
end;

{ A busy row's bar: 0..100, or -1 for one that just moves. }
procedure SetRowProgress(I, Percent: Integer);
begin
  if Percent < 0 then
    RowBar[I].Style := npbstMarquee
  else begin
    RowBar[I].Style := npbstNormal;
    RowBar[I].Position := Percent;
  end;
end;

procedure SetRowCaption(I: Integer; Caption: String);
begin
  RowText[I].Caption := Caption;
end;

{ After a step ended: its busy rows become State. }
procedure EndBusyRows(First, Last, State: Integer; Detail: String);
var
  I: Integer;
begin
  for I := First to Last do
    if RowState[I] = RS_BUSY then
      SetRow(I, State, Detail);
end;

procedure PageRows(Page: TOutputMsgMemoWizardPage; var First, Last: Integer);
begin
  if Page = SignInPage then
  begin
    First := RowLogin;
    Last := RowStart;
  end else if Page = BeeperPage then
  begin
    First := RowCheck;
    Last := RowMcp;
  end else begin
    First := RowRegister;
    Last := RowApproveServer;
  end;
end;

{ Details under the rows: a step's output, or '' to hide the box. }
procedure Show(Page: TOutputMsgMemoWizardPage; Text: String);
begin
  if Page.RichEditViewer.Text = Text then
    exit;
  Page.RichEditViewer.Text := Text;
  Relayout();
  WizardForm.Refresh;
end;

{ ---- Steps ---- }

{ The bottom-right button: Skip, or Stop while a step runs. The big buttons
  are greyed out while a step runs. }
procedure UpdateButtons();
var
  Running: Boolean;
begin
  Running := StepKind <> STEP_NONE;
  if Running then
    WizardForm.NextButton.Caption := 'Stop'
  else begin
    WizardForm.NextButton.Caption := 'Skip';
    { Stop greys the button until the step has actually ended. }
    WizardForm.NextButton.Enabled := True;
  end;
  SignInButton.Enabled := not Running;
  OtherAccountButton.Enabled := not Running;
  BeeperButton.Enabled := not Running;
  AllowButton.Enabled := not Running;
end;

{ Give a page's big button the keyboard focus, when it can take it: Windows
  raises an error for a greyed-out or hidden one. }
procedure FocusButton(Button: TNewButton);
begin
  if Button.Enabled and Button.Visible then
    WizardForm.ActiveControl := Button;
end;

{ Leave the current page after its step succeeded. }
procedure MoveOn();
begin
  Advancing := True;
  try
    WizardForm.NextButton.OnClick(WizardForm.NextButton);
  finally
    Advancing := False;
  end;
end;

procedure StepFinished(Kind, Code: Integer; Output: String); forward;

{ The last "downloaded N%" figure in a step's output, or -1. }
function LastPercent(Output: String): Integer;
var
  P: Integer;
  Rest: String;
begin
  Result := -1;
  Rest := Output;
  P := Pos('downloaded ', Rest);
  while P > 0 do
  begin
    Rest := Copy(Rest, P + Length('downloaded '), Length(Rest));
    P := Pos('%', Rest);
    if (P > 0) and (P <= 4) then
      Result := StrToIntDef(Copy(Rest, 1, P - 1), Result);
    P := Pos('downloaded ', Rest);
  end;
end;

{ The Beeper rows, from what `setup install-beeper` has printed so far. }
procedure UpdateBeeperRows(Output: String);
var
  Percent: Integer;
begin
  if Pos('already installed', Output) > 0 then
  begin
    SetRow(RowCheck, RS_DONE, 'installed');
    SetRow(RowDownload, RS_SKIPPED, 'not needed');
    SetRow(RowInstall, RS_SKIPPED, 'not needed');
    exit;
  end;
  if Pos('downloading Beeper Desktop', Output) = 0 then
    exit;
  SetRow(RowCheck, RS_DONE, 'not installed');
  if Pos('signed by Beeper', Output) = 0 then
  begin
    Percent := LastPercent(Output);
    if Percent < 0 then
      SetRow(RowDownload, RS_BUSY, '')
    else
      SetRow(RowDownload, RS_BUSY, IntToStr(Percent) + '%');
    SetRowProgress(RowDownload, Percent);
    exit;
  end;
  SetRow(RowDownload, RS_DONE, '');
  if Pos('installed Beeper Desktop (', Output) > 0 then
    SetRow(RowInstall, RS_DONE, '')
  else if Pos('running the Beeper installer', Output) > 0 then
  begin
    SetRow(RowInstall, RS_BUSY, '');
    SetRowProgress(RowInstall, -1);
  end;
end;

{ m:ss left before `setup approve` gives up. }
function ApproveCountdown(): String;
var
  Left: Integer;
begin
  Left := APPROVE_TIMEOUT - (WinTickCount() - StepStarted) div 1000;
  if Left < 0 then
    Left := 0;
  Result := Format('%d:%.2d left', [Left div 60, Left mod 60]);
end;

{ Check the background step: show its progress so far, and finish it once
  it has written its exit code. }
procedure StepTick(Wnd, Msg, TimerId, Time: LongWord);
var
  Output, Rc: AnsiString;
  Kind, Code: Integer;
begin
  if StepKind = STEP_NONE then
    exit;
  Output := '';
  LoadStringFromFile(StepOut, Output);
  if not FileExists(StepRc) then
  begin
    case StepKind of
      STEP_BEEPER: UpdateBeeperRows(Output);
      { The browser link, in case the browser did not open. }
      STEP_LOGIN: Show(StepPage, Output);
      STEP_APPROVE:
        if not WizardForm.NextButton.Enabled then
          SetRow(StepRow, RS_BUSY, 'stopping...')
        else
          SetRow(StepRow, RS_BUSY, ApproveCountdown());
      STEP_RESTART, STEP_RESTART_ALLOW: SetRow(StepRow, RS_BUSY, 'restarting Beeper');
      STEP_WAIT_APPROVED: SetRow(StepRow, RS_BUSY, 'waiting');
    end;
    exit;
  end;
  if not LoadStringFromFile(StepRc, Rc) then
    exit;
  KillTimer(0, StepTimer);
  Kind := StepKind;
  StepKind := STEP_NONE;
  Code := StrToIntDef(Trim(Rc), -1);
  UpdateButtons();
  StepFinished(Kind, Code, Output);
end;

{ Start a step that waits for the person, without waiting for it here. Row
  is the row that shows it as busy. }
procedure StartStep(Page: TOutputMsgMemoWizardPage; Kind: Integer; Params: String; Row: Integer);
var
  Base: String;
  Code: Integer;
begin
  Base := ExpandConstant('{tmp}\step');
  StepOut := Base + '.out';
  StepRc := Base + '.rc';
  StepStop := Base + '.stop';
  DeleteFile(StepOut);
  DeleteFile(StepRc);
  DeleteFile(StepStop);
  Show(Page, '');
  if not Exec(DaemonExe(), Params + ' --output-file "' + StepOut + '" --exit-code-file "' +
      StepRc + '" --stop-file "' + StepStop + '"', '', SW_HIDE, ewNoWait, Code) then
  begin
    SetRow(Row, RS_FAILED, '');
    Show(Page, 'Could not start SealGate: ' + SysErrorMessage(Code));
    exit;
  end;
  StepPage := Page;
  StepKind := Kind;
  StepRow := Row;
  StepStarted := WinTickCount();
  SetRow(Row, RS_BUSY, '');
  if RowBar[Row] <> nil then
    SetRowProgress(Row, -1);
  UpdateButtons();
  StepTimer := SetTimer(0, 0, 300, CreateCallback(@StepTick));
end;

{ Stop: the step sees the file and exits with EXIT_STOPPED. }
procedure StopStep();
begin
  SaveStringToFile(StepStop, 'stop', False);
  WizardForm.NextButton.Enabled := False;
  SetRow(StepRow, RS_BUSY, 'stopping...');
end;

{ A large bold button centred under the page's text. }
function AddActionButton(Page: TOutputMsgMemoWizardPage; Caption: String;
  Click: TNotifyEvent): TNewButton;
begin
  Result := TNewButton.Create(Page);
  Result.Parent := Page.Surface;
  Result.Caption := Caption;
  Result.Font.Style := [fsBold];
  Result.Font.Size := Result.Font.Size + 2;
  Result.Width := ScaleX(220);
  Result.Height := ScaleY(40);
  Result.Left := (Page.SurfaceWidth - Result.Width) div 2;
  Result.OnClick := Click;
end;

{ ---- Sign in ---- }

function SignInText(): String;
begin
  Result := 'Click Sign in on this window. Your browser will open on the SealGate ' +
    'Beeper dashboard page. Approve this computer when prompted and then ' +
    'return to this window.' + #13#10#13#10 + 'SealGate: ' + Backend;
end;

{ A string field from one line of `--json` output, or '' when it is absent
  or null. Enough for an email address, which has no quotes to escape. }
function JsonString(Json, Key: String): String;
var
  P: Integer;
  Rest: String;
begin
  Result := '';
  P := Pos('"' + Key + '":"', Json);
  if P = 0 then
    exit;
  Rest := Copy(Json, P + Length(Key) + 4, Length(Json));
  P := Pos('"', Rest);
  if P > 0 then
    Result := Copy(Rest, 1, P - 1);
end;

function SignedInText(): String;
begin
  Result := 'This computer is already signed in to SealGate (' + Backend + '). ' +
    'Click Continue to keep using that account.' + #13#10#13#10 +
    'To use a different account, click Sign in with a different account. Your ' +
    'browser will open so you can approve this computer again.';
end;

{ Show the version of the sign-in page that matches AlreadySignedIn. }
procedure ShowSignInState();
begin
  if AlreadySignedIn then
  begin
    SignInPage.SubCaptionLabel.Caption := SignedInText();
    SignInButton.Caption := 'Continue';
    SetRowCaption(RowLogin, 'Signed in to SealGate');
    SetRow(RowLogin, RS_DONE, SignedInEmail);
  end else begin
    SignInPage.SubCaptionLabel.Caption := SignInText();
    SignInButton.Caption := 'Sign in';
    SetRowCaption(RowLogin, 'Approve this computer in your browser');
    SetRow(RowLogin, RS_PENDING, '');
  end;
  SetRow(RowStart, RS_PENDING, '');
  OtherAccountButton.Visible := AlreadySignedIn;
  Relayout();
end;

{ Check the sign-in as the page opens, and show the version of the page
  that matches: the browser opens only when there is no sign-in to keep. }
procedure PrepareSignInPage();
var
  Output: String;
begin
  SetRow(RowLogin, RS_BUSY, 'checking...');
  WizardForm.Refresh;
  AlreadySignedIn :=
    Stdiod(ProfileArg() + 'setup signed-in --json --backend "' + Backend + '"', Output) = EXIT_OK;
  SignedInEmail := '';
  if AlreadySignedIn then
    SignedInEmail := JsonString(Output, 'email');
  ShowSignInState();
  Show(SignInPage, '');
end;

{ Start SealGate at logon; the last part of signing in. }
procedure FinishSignIn();
var
  Output, Params: String;
begin
  SetRow(RowStart, RS_BUSY, '');
  WizardForm.Refresh;
  { Recorded as this setup's install for its profile, so its uninstaller
    leaves other SealGate installs (the desktop app) running. }
  if ProfileName() <> '' then
    Params := ProfileArg() + 'install --installer ' + INSTALLER_ID
  else
    Params := 'install';
  if Stdiod(Params, Output) <> EXIT_OK then
  begin
    SetRow(RowStart, RS_FAILED, '');
    Show(SignInPage, 'Could not start SealGate in the background.' + #13#10#13#10 + Output);
    exit;
  end;
  SetRow(RowStart, RS_DONE, '');
  SignInDone := True;
  MoveOn();
end;

{ Approve this PC in the browser unless it is already signed in to this
  deployment (or the person chose another account), then start SealGate. }
procedure StartSignIn();
var
  Params: String;
begin
  if AlreadySignedIn and not UseOtherAccount then
  begin
    FinishSignIn();
    exit;
  end;
  Params := ProfileArg() + 'login --backend "' + Backend + '" --device-label "' +
    GetComputerNameString() + '"';
  { Another account: a new device record, so this PC is not left bound to
    the old account's. }
  if UseOtherAccount then
    Params := Params + ' --new-device';
  SetRowCaption(RowLogin, 'Approve this computer in your browser');
  StartStep(SignInPage, STEP_LOGIN, Params, RowLogin);
end;

procedure SignInClick(Sender: TObject);
begin
  UseOtherAccount := False;
  StartSignIn();
end;

{ "Sign in with a different account": a fresh browser approval as a new
  device, even though this PC is already signed in. }
procedure OtherAccountClick(Sender: TObject);
begin
  UseOtherAccount := True;
  StartSignIn();
end;

{ ---- Beeper ---- }

{ Set the Beeper page's text and big button for what it found. }
procedure SetBeeperState(State: Integer; Text, Button: String);
begin
  BeeperState := State;
  BeeperPage.SubCaptionLabel.Caption := Text;
  BeeperButton.Caption := Button;
  Relayout();
end;

{ As the page opens, and on Check again: find Beeper, and download and
  install it straight away when it is missing. }
procedure StartBeeperCheck();
begin
  SetBeeperState(BEEPER_CHECKING, 'Checking whether Beeper is installed. If it is ' +
    'not, it is downloaded (about 230 MB) and installed now.', 'Continue');
  SetRow(RowDownload, RS_PENDING, '');
  SetRow(RowInstall, RS_PENDING, '');
  SetRow(RowSignIn, RS_PENDING, '');
  SetRow(RowRestartBeeper, RS_PENDING, '');
  SetRow(RowMcp, RS_PENDING, '');
  StartStep(BeeperPage, STEP_BEEPER, 'setup install-beeper', RowCheck);
end;

const
  BEEPER_TURN_ON_MCP = 'In Beeper, turn on Settings > Developers > MCP, then click ' +
    'Continue here.';

{ Beeper answers, so it is signed in with MCP on: nothing left to do here. }
procedure BeeperAnswering(Restarted: Boolean);
begin
  SetRow(RowSignIn, RS_DONE, '');
  if not Restarted then
    SetRow(RowRestartBeeper, RS_SKIPPED, 'not needed');
  SetRow(RowMcp, RS_DONE, '');
  BeeperDone := True;
end;

{ Beeper is installed and the right build. On a first run, wait for the
  person to sign in, then restart Beeper (its first-run setup swallows
  SealGate's request); otherwise it is ready once it answers, which it does
  once signed in with MCP on. }
procedure FinishBeeper(Installed: String);
var
  Output: String;
begin
  UpdateBeeperRows(Installed);
  if Pos('installed Beeper Desktop (', Installed) > 0 then
    RegWriteStringValue(HKCU, SEALGATE_KEY, INSTALLED_BEEPER, '1');
  { On a first run Beeper answers before its own setup is done, so its
    answering is not ready: wait for the person either way. }
  if not BeeperFresh and (Stdiod('setup status', Output) = EXIT_OK) then
  begin
    BeeperAnswering(False);
    SetBeeperState(BEEPER_READY, 'Beeper is installed and ready. Click Continue.', 'Continue');
    exit;
  end;
  Stdiod('setup open-beeper', Output);
  SetRow(RowSignIn, RS_BUSY, '');
  if BeeperFresh then
  begin
    BeeperStage := STAGE_SIGN_IN;
    SetBeeperState(BEEPER_NOT_READY, 'Beeper is installed and running. Please sign in ' +
      'now and then click Continue.', 'Continue');
  end else begin
    { Set up before, so no restart: it only needs signing in or MCP. }
    BeeperStage := STAGE_MCP;
    SetRow(RowRestartBeeper, RS_SKIPPED, 'not needed');
    SetBeeperState(BEEPER_NOT_READY, 'Beeper is running. Sign in if it asks you to. ' +
      BEEPER_TURN_ON_MCP, 'Continue');
  end;
end;

procedure BeeperClick(Sender: TObject);
var
  Output: String;
begin
  if BeeperState = BEEPER_RETRY then
  begin
    StartBeeperCheck();
    exit;
  end;
  if BeeperState = BEEPER_READY then
  begin
    MoveOn();
    exit;
  end;
  if BeeperStage = STAGE_SIGN_IN then
  begin
    SetRow(RowSignIn, RS_DONE, '');
    StartStep(BeeperPage, STEP_RESTART, 'setup restart-beeper --timeout 30', RowRestartBeeper);
    exit;
  end;
  { Not answering when the page last looked: look again. }
  if Stdiod('setup status', Output) = EXIT_OK then
  begin
    BeeperAnswering(BeeperStage = STAGE_RESTARTED);
    MoveOn();
  end else begin
    SetRow(RowMcp, RS_BUSY, 'not yet');
    Show(BeeperPage, Output);
  end;
end;

{ ---- Allow ---- }

{ Register the Beeper connector, then wait for the Allow click. }
procedure AllowClick(Sender: TObject);
var
  Output: String;
  Code: Integer;
begin
  { Allowed, and the backend queued Beeper for an admin: the button now opens
    the dashboard's request list and waits for the approval. }
  if AllowDone and ServerPending then
  begin
    StartStep(AllowPage, STEP_WAIT_APPROVED, ProfileArg() + 'setup wait-approved --open --timeout ' +
      IntToStr(APPROVED_TIMEOUT), RowApproveServer);
    exit;
  end;
  { Cleared only once the restart succeeds, so a stopped or failed one is
    tried again on the next click, as the message promised. }
  if AllowMissed then
  begin
    StartStep(AllowPage, STEP_RESTART_ALLOW, 'setup restart-beeper --timeout 60', RowAllow);
    exit;
  end;
  Show(AllowPage, '');
  SetRow(RowAllow, RS_PENDING, '');
  SetRow(RowRestart, RS_PENDING, '');
  SetRow(RowApproveServer, RS_PENDING, '');
  SetRow(RowRegister, RS_BUSY, '');
  WizardForm.Refresh;
  Code := Stdiod(ProfileArg() + 'setup register', Output);
  if (Code <> EXIT_OK) and (Code <> EXIT_NOT_YET) then
  begin
    SetRow(RowRegister, RS_FAILED, '');
    Show(AllowPage, 'Could not register Beeper with SealGate. ' +
      'Click Connect Beeper with SealGate to try again.' + #13#10#13#10 + Output);
    exit;
  end;
  { Not yet: the backend queued it for an admin (the next page). }
  ServerPending := Code = EXIT_NOT_YET;
  SetRow(RowRegister, RS_DONE, '');
  StartStep(AllowPage, STEP_APPROVE, ProfileArg() + 'setup approve --timeout ' + IntToStr(APPROVE_TIMEOUT),
    RowAllow);
end;

procedure StepFinished(Kind, Code: Integer; Output: String);
var
  First, Last: Integer;
begin
  PageRows(StepPage, First, Last);
  if Code = EXIT_STOPPED then
  begin
    EndBusyRows(First, Last, RS_PENDING, 'stopped');
    if (Kind = STEP_BEEPER) or (Kind = STEP_RESTART) then
      SetBeeperState(BEEPER_RETRY, 'Stopped. Click Check again to look for Beeper ' +
        'again, or Skip.', 'Check again');
    Show(StepPage, '');
    exit;
  end;
  if Code <> EXIT_OK then
    EndBusyRows(First, Last, RS_FAILED, '');
  case Kind of
    STEP_LOGIN:
      if Code = EXIT_OK then
      begin
        SetRow(RowLogin, RS_DONE, '');
        Show(SignInPage, '');
        AlreadySignedIn := True;
        FinishSignIn();
      end else
        Show(SignInPage, 'Sign-in did not finish. Try again.' + #13#10#13#10 + Output);
    STEP_BEEPER:
      if Code = EXIT_OK then
        FinishBeeper(Output)
      else if Code = EXIT_NOT_YET then
      begin
        { The emulated x64 build on an ARM PC: left in place, but it is the
          setup that does not work, so stop here and say so. }
        SetRow(RowCheck, RS_FAILED, 'x64 version');
        SetBeeperState(BEEPER_RETRY, 'Beeper is installed, but it is the x64 version, ' +
          'which does not run properly on this ARM computer. Uninstall Beeper ' +
          '(Settings > Apps), then click Check again.', 'Check again');
        Show(BeeperPage, Output);
      end else begin
        SetBeeperState(BEEPER_RETRY, 'Could not install Beeper. Click Check again to ' +
          'retry, or install it yourself from https://www.beeper.com/download.', 'Check again');
        Show(BeeperPage, Output);
      end;
    STEP_APPROVE:
      if Code = EXIT_OK then
      begin
        SetRow(RowAllow, RS_DONE, '');
        SetRow(RowRestart, RS_DONE, '');
        AllowDone := True;
        if ServerPending then
        begin
          AllowButton.Caption := 'Approve in SealGate';
          Show(AllowPage, 'Finally, approve adding the Beeper server in SealGate: click ' +
            'Approve in SealGate, then click the green tick next to the new server ' +
            'request on the page that opens. Not an admin? Ask yours; this window ' +
            'carries on once they have.');
          FocusButton(AllowButton);
        end else begin
          SetRow(RowApproveServer, RS_SKIPPED, 'not needed');
          MoveOn();
        end;
      end else begin
        SetRow(RowAllow, RS_FAILED, 'timed out');
        AllowMissed := True;
        Show(AllowPage, 'Beeper did not get your approval in time. Click Connect Beeper with ' +
          'SealGate to try again: Beeper restarts first, so its pop-up can show. Look ' +
          'for the pop-up behind your other windows too.' + #13#10#13#10 + Output);
      end;
    STEP_RESTART:
      if Code = EXIT_OK then
      begin
        { Answering after the restart: MCP was already on. }
        BeeperFresh := False;
        SetRow(RowRestartBeeper, RS_DONE, '');
        BeeperAnswering(True);
        MoveOn();
      end else if Pos('did not close', Output) > 0 then
      begin
        { Still on STAGE_SIGN_IN, so Continue restarts again. }
        SetRow(RowRestartBeeper, RS_FAILED, 'did not close');
        SetBeeperState(BEEPER_NOT_READY, 'Beeper did not close. Quit it (also from the ' +
          'tray next to the clock), then click Continue.', 'Continue');
        Show(BeeperPage, Output);
      end else begin
        { Restarted but not answering: MCP is off. }
        BeeperFresh := False;
        BeeperStage := STAGE_RESTARTED;
        SetRow(RowRestartBeeper, RS_DONE, '');
        SetRow(RowMcp, RS_BUSY, '');
        SetBeeperState(BEEPER_NOT_READY, 'Beeper restarted. ' + BEEPER_TURN_ON_MCP, 'Continue');
      end;
    STEP_WAIT_APPROVED:
      if Code = EXIT_OK then
      begin
        SetRow(RowApproveServer, RS_DONE, '');
        ServerApproved := True;
        MoveOn();
      end else if Code = EXIT_DECLINED then
      begin
        SetRow(RowApproveServer, RS_FAILED, 'declined');
        Show(AllowPage, 'Beeper was declined in SealGate. Ask your admin to approve it, ' +
          'then click Approve in SealGate.' + #13#10#13#10 + Output);
      end else
        Show(AllowPage, 'Beeper is not approved yet. Click Approve in SealGate to open ' +
          'your dashboard again.' + #13#10#13#10 + Output);
    STEP_RESTART_ALLOW:
      if Code = EXIT_OK then
      begin
        AllowMissed := False;
        AllowClick(nil);
      end else begin
        SetRow(RowAllow, RS_FAILED, 'not restarted');
        Show(AllowPage, 'Beeper did not restart. Click Connect Beeper with SealGate to ' +
          'try again.' + #13#10#13#10 + Output);
      end;
  end;
end;

{ ---- Last page ---- }

{ What was done, as ticks between the heading and the closing text. }
procedure ShowSummary();
var
  Top, I: Integer;
  Done: Boolean;
begin
  if SignInDone and BeeperDone and AllowDone and (ServerApproved or not ServerPending) then
  begin
    WizardForm.FinishedHeadingLabel.Caption := 'Beeper is connected to SealGate';
    WizardForm.FinishedLabel.Caption :=
      'Ask your AI assistant about your messages. SealGate runs in the background ' +
      'and starts with Windows.';
  end else begin
    WizardForm.FinishedHeadingLabel.Caption := 'SealGate is installed';
    WizardForm.FinishedLabel.Caption :=
      'Beeper is not connected yet because a step was skipped. Run SealGate for ' +
      'Beeper Setup again to finish.';
  end;
  { Signed in, the daemon runs and installs SealGate's agent skill on its own
    (sealgate-stdiod setup install-skills) when it finds an AI agent. }
  if SignInDone then
    WizardForm.FinishedLabel.Caption := WizardForm.FinishedLabel.Caption +
      ' When SealGate finds an AI agent on this PC, it adds its skill to it, ' +
      'which sends skills.sh anonymous telemetry. To stop: sealgate-stdiod ' +
      'setup install-skills --skip, then setup remove-skills.';
  for I := RowSummary to RowSummary + 3 do
  begin
    case I - RowSummary of
      0: Done := SignInDone;
      1: Done := BeeperDone;
      2: Done := AllowDone;
    else
      Done := AllowDone and (ServerApproved or not ServerPending);
    end;
    if Done then
      SetRow(I, RS_DONE, '')
    else
      SetRow(I, RS_SKIPPED, 'skipped');
  end;
  WizardForm.FinishedHeadingLabel.AdjustHeight();
  Top := WizardForm.FinishedHeadingLabel.Top + WizardForm.FinishedHeadingLabel.Height +
    ScaleY(16);
  Top := LayoutRows(RowSummary, RowSummary + 3, Top);
  WizardForm.FinishedLabel.Top := Top + ScaleY(10);
  WizardForm.FinishedLabel.AdjustHeight();
  KeepAwakeBox.Top := WizardForm.FinishedLabel.Top + WizardForm.FinishedLabel.Height +
    ScaleY(16);
  KeepAwakeHint.Top := KeepAwakeBox.Top + KeepAwakeBox.Height + ScaleY(2);
  KeepAwakeHint.AdjustHeight();
end;

#ifdef DebugUi
{ Debug builds only: cycle the sign-in page through its three versions
  without a real sign-in, to see them before the backend sends emails. }
procedure DebugClick(Sender: TObject);
begin
  DebugState := (DebugState + 1) mod 3;
  AlreadySignedIn := DebugState > 0;
  SignedInEmail := '';
  if DebugState = 2 then
    SignedInEmail := 'test@example.com';
  ShowSignInState();
  case DebugState of
    0: Show(SignInPage, 'Debug: not signed in');
    1: Show(SignInPage, 'Debug: signed in, backend sent no email');
    2: Show(SignInPage, 'Debug: signed in as test@example.com');
  end;
end;
#endif

procedure CancelClick(Sender: TObject); forward;
procedure WizardCloseQuery(Sender: TObject; var CanClose: Boolean); forward;

procedure InitializeWizard();
var
  W, Left: Integer;
begin
  Backend := GetBackend();
  StepKind := STEP_NONE;
  BeeperFresh := not DirExists(ExpandConstant('{userappdata}\BeeperTexts'));
  WizardForm.CancelButton.OnClick := @CancelClick;
  WizardForm.OnCloseQuery := @WizardCloseQuery;
  SignInPage := CreateOutputMsgMemoPage(wpInstalling,
    'Sign in to SealGate',
    'Approve this computer in your browser.',
    SignInText(), '');
  BeeperPage := CreateOutputMsgMemoPage(SignInPage.ID,
    'Set up Beeper',
    'Beeper Desktop connects SealGate to your chats.',
    'Checking whether Beeper is installed...', '');
  AllowPage := CreateOutputMsgMemoPage(BeeperPage.ID,
    'Connect Beeper with SealGate',
    'One click in Beeper.',
    'Click Connect Beeper with SealGate to allow SealGate to access Beeper. ' +
    'Beeper then shows a pop-up asking whether SealGate may access it: click ' +
    'Approve in that pop-up.' + #13#10#13#10 +
    'If you do not see the pop-up, check behind your other windows.', '');

  SignInButton := AddActionButton(SignInPage, 'Sign in', @SignInClick);
  OtherAccountButton := TNewButton.Create(SignInPage);
  OtherAccountButton.Parent := SignInPage.Surface;
  OtherAccountButton.Caption := 'Sign in with a different account';
  OtherAccountButton.Width := ScaleX(240);
  OtherAccountButton.Height := ScaleY(26);
  OtherAccountButton.OnClick := @OtherAccountClick;
  OtherAccountButton.Visible := False;
  BeeperButton := AddActionButton(BeeperPage, 'Continue', @BeeperClick);
  AllowButton := AddActionButton(AllowPage, 'Connect Beeper with SealGate', @AllowClick);
  { A longer label than the other pages' buttons. }
  AllowButton.Width := ScaleX(320);
  AllowButton.Left := (AllowPage.SurfaceWidth - AllowButton.Width) div 2;

  { Rows sit in a column a little narrower than the page, like the text. }
  W := SignInPage.SurfaceWidth;
  Left := ScaleX(8);
  RowLogin := AddRow(SignInPage.Surface, Left, W - Left,
    'Approve this computer in your browser', GLYPH_BROWSER, True);
  RowStart := AddRow(SignInPage.Surface, Left, W - Left,
    'Start SealGate in the background', GLYPH_SYNC, False);
  RowCheck := AddRow(BeeperPage.Surface, Left, W - Left,
    'Check whether Beeper is installed', GLYPH_WAIT, False);
  RowDownload := AddRow(BeeperPage.Surface, Left, W - Left,
    'Download Beeper', GLYPH_DOWNLOAD, True);
  RowInstall := AddRow(BeeperPage.Surface, Left, W - Left,
    'Install Beeper', GLYPH_PACKAGE, True);
  RowSignIn := AddRow(BeeperPage.Surface, Left, W - Left,
    'Sign in to Beeper', GLYPH_WAIT, False);
  RowRestartBeeper := AddRow(BeeperPage.Surface, Left, W - Left,
    'Restart Beeper', GLYPH_SYNC, False);
  RowMcp := AddRow(BeeperPage.Surface, Left, W - Left,
    'Turn on MCP in Beeper', GLYPH_WAIT, False);
  RowRegister := AddRow(AllowPage.Surface, Left, W - Left,
    'Register Beeper with SealGate', GLYPH_SYNC, False);
  RowAllow := AddRow(AllowPage.Surface, Left, W - Left,
    'Click Approve in the Beeper pop-up', GLYPH_WAIT, True);
  RowRestart := AddRow(AllowPage.Surface, Left, W - Left,
    'Restart SealGate with the new access', GLYPH_SYNC, False);
  RowApproveServer := AddRow(AllowPage.Surface, Left, W - Left,
    'Approve Beeper in your SealGate dashboard', GLYPH_BROWSER, False);
  Left := WizardForm.FinishedLabel.Left;
  W := Left + WizardForm.FinishedLabel.Width;
  RowSummary := AddRow(WizardForm.FinishedPage, Left, W,
    'This computer is signed in to SealGate', GLYPH_DONE, False);
  AddRow(WizardForm.FinishedPage, Left, W, 'Beeper is installed and ready', GLYPH_DONE, False);
  AddRow(WizardForm.FinishedPage, Left, W, 'SealGate may access Beeper', GLYPH_DONE, False);
  AddRow(WizardForm.FinishedPage, Left, W, 'Beeper is approved in SealGate', GLYPH_DONE, False);
  for W := 0 to RowCount - 1 do
    SetRow(W, RS_PENDING, '');

  { Clear by default: SealGate changes no power behavior unless the person
    asks. The dashboard owner can also turn it on later. }
  KeepAwakeBox := TNewCheckBox.Create(WizardForm.FinishedPage);
  KeepAwakeBox.Parent := WizardForm.FinishedPage;
  KeepAwakeBox.Caption := 'Keep this PC awake when plugged in';
  KeepAwakeBox.Left := WizardForm.FinishedLabel.Left;
  KeepAwakeBox.Width := WizardForm.FinishedLabel.Width;
  KeepAwakeBox.Height := ScaleY(17);
  KeepAwakeBox.Checked := False;
  KeepAwakeHint := TNewStaticText.Create(WizardForm.FinishedPage);
  KeepAwakeHint.Parent := WizardForm.FinishedPage;
  KeepAwakeHint.Left := KeepAwakeBox.Left + ScaleX(18);
  KeepAwakeHint.Width := KeepAwakeBox.Width - ScaleX(18);
  KeepAwakeHint.AutoSize := False;
  KeepAwakeHint.WordWrap := True;
  KeepAwakeHint.Caption := 'Your AI assistant can then reach Beeper while you are away. ' +
    'The screen can still turn off. You can change this later with ' +
    '"sealgate-stdiod keep-awake".';

#ifdef DebugUi
  DebugButton := TNewButton.Create(SignInPage);
  DebugButton.Parent := SignInPage.Surface;
  DebugButton.Caption := 'Debug: next state';
  DebugButton.Width := ScaleX(130);
  DebugButton.Height := ScaleY(23);
  DebugButton.Left := 0;
  DebugButton.Top := SignInPage.SurfaceHeight - DebugButton.Height;
  DebugButton.OnClick := @DebugClick;
  DebugState := 0;
#endif
  LaidOut := True;
  Relayout();
end;

{ Cancel on a setup page: after asking, stop any running step, skip the
  remaining setup pages and finish, which Inno allows where closing is not. }
procedure CloseEarlyClick(Sender: TObject);
begin
  if MsgBox('SealGate is installed, but Beeper is not connected yet. Close ' +
      'setup anyway?' + #13#10#13#10 + 'You can run {#EditionName} Setup again ' +
      'later to finish.', mbConfirmation, MB_YESNO) <> IDYES then
    exit;
  if StepKind <> STEP_NONE then
  begin
    SaveStringToFile(StepStop, 'stop', False);
    KillTimer(0, StepTimer);
    StepKind := STEP_NONE;
  end;
  ClosingEarly := True;
  MoveOn();
  if WizardForm.CurPageID = wpFinished then
    MoveOn();
end;

function IsStepPage(PageID: Integer): Boolean;
begin
  Result := (PageID = SignInPage.ID) or (PageID = BeeperPage.ID) or (PageID = AllowPage.ID);
end;

{ Cancel (and the window's close button, which presses it). Inno blocks
  closing once the files are installed, so the setup pages close their own
  way; elsewhere this is what Inno's own handler does. }
procedure CancelClick(Sender: TObject);
begin
  if IsStepPage(WizardForm.CurPageID) then
    CloseEarlyClick(Sender)
  else
    WizardForm.Close();
end;

{ The window's close button. Inno ignores it once the files are installed,
  so on the setup pages it does what Cancel does; elsewhere Inno handles it. }
{ Apply the keep-awake opt-in once, from Finish or from the window's close
  button. A clear box changes nothing, so running setup again never turns off
  a choice made earlier. On failure, say so and return False, so the page
  stays open: Finish tries again, and clearing the box finishes without it. }
function ApplyKeepAwake(): Boolean;
var
  Output, Gap: String;
begin
  Result := True;
  if KeepAwakeApplied or not KeepAwakeBox.Checked then
    exit;
  if Stdiod(ProfileArg() + 'keep-awake on', Output) = EXIT_OK then
  begin
    KeepAwakeApplied := True;
    exit;
  end;
  Log('keep-awake on failed: ' + Output);
  { No line may start with #: the preprocessor reads that as a directive. }
  Gap := #13#10#13#10;
  MsgBox('SealGate could not turn on "Keep this PC awake when plugged in":' + Gap +
    Trim(Output) + Gap + 'Click Finish to try again, or clear the box to ' +
    'finish without it.', mbError, MB_OK);
  Result := False;
end;

procedure WizardCloseQuery(Sender: TObject; var CanClose: Boolean);
begin
  if WizardForm.CurPageID = wpFinished then
  begin
    CanClose := ApplyKeepAwake();
    exit;
  end;
  if not IsStepPage(WizardForm.CurPageID) then
    exit;
  CanClose := False;
  CloseEarlyClick(Sender);
end;

function ShouldSkipPage(PageID: Integer): Boolean;
begin
  { A silent install puts the files in place and stops: every step after it
    needs the person. }
  Result := (WizardSilent or ClosingEarly) and IsStepPage(PageID);
end;

procedure CurPageChanged(CurPageID: Integer);
begin
  if IsStepPage(CurPageID) then
  begin
    UpdateButtons();
    { Inno hides Cancel once the files are installed and blocks closing
      after that; these pages still need a way out. }
    WizardForm.CancelButton.Visible := True;
    WizardForm.CancelButton.Enabled := True;
    { Inno greyed the close button before Cancel was shown again. }
    EnableMenuItem(GetSystemMenu(WizardForm.Handle, False), $F060, 0);
  end;
  { Before installing, Cancel is Exit: nothing is in place yet. It stays
    visible because the window's close button goes through it. }
  if CurPageID = wpWelcome then
    WizardForm.NextButton.Caption := SetupMessage(msgButtonInstall);
  if CurPageID < wpPreparing then
    WizardForm.CancelButton.Caption := 'Exit'
  else
    WizardForm.CancelButton.Caption := SetupMessage(msgButtonCancel);
  if CurPageID = SignInPage.ID then
  begin
    PrepareSignInPage();
    FocusButton(SignInButton);
  end
  else if CurPageID = BeeperPage.ID then
  begin
    { Focus first: the check greys the button out while it runs. }
    FocusButton(BeeperButton);
    StartBeeperCheck();
  end
  else if CurPageID = AllowPage.ID then
    FocusButton(AllowButton)
  else if CurPageID = wpFinished then
    ShowSummary();
end;

{ On the step pages the bottom-right button is Skip, or Stop while a step
  runs; the pages move on by themselves when a step succeeds. }
function NextButtonClick(CurPageID: Integer): Boolean;
begin
  Result := True;
  if CurPageID = wpFinished then
  begin
    Result := ApplyKeepAwake();
    exit;
  end;
  if not IsStepPage(CurPageID) or Advancing then
    exit;
  if StepKind <> STEP_NONE then
  begin
    StopStep();
    Result := False;
  end;
end;

{ Cancel, or the window's close button, on a setup page: the files are
  already installed, so say what closing now means instead of Inno's
  "Setup is not complete" question. }
procedure CancelButtonClick(CurPageID: Integer; var Cancel, Confirm: Boolean);
begin
  { Nothing installed yet: just close. }
  if CurPageID < wpPreparing then
    Confirm := False;
  if not IsStepPage(CurPageID) then
    exit;
  Confirm := False;
  Cancel := MsgBox('SealGate is installed, but Beeper is not connected yet. Close ' +
    'setup anyway?' + #13#10#13#10 + 'You can run {#EditionName} Setup again ' +
    'later to finish.', mbConfirmation, MB_YESNO) = IDYES;
  if Cancel and (StepKind <> STEP_NONE) then
    SaveStringToFile(StepStop, 'stop', False);
end;

{ Take the install folder back off the user's PATH. }
procedure RemoveFromPath(Dir: String);
var
  Path, Entry, Kept: String;
  P: Integer;
begin
  if not RegQueryStringValue(HKCU, 'Environment', 'Path', Path) then
    exit;
  Kept := '';
  Path := Path + ';';
  while Path <> '' do
  begin
    P := Pos(';', Path);
    Entry := Copy(Path, 1, P - 1);
    Delete(Path, 1, P);
    if (Entry <> '') and (CompareText(RemoveBackslashUnlessRoot(Entry),
        RemoveBackslashUnlessRoot(Dir)) <> 0) then
    begin
      if Kept <> '' then
        Kept := Kept + ';';
      Kept := Kept + Entry;
    end;
  end;
  RegWriteExpandStringValue(HKCU, 'Environment', 'Path', Kept);
end;

{ The Beeper exe in Dir, or ''. }
function BeeperExeIn(Dir: String): String;
var
  Found: TFindRec;
begin
  Result := '';
  if (Dir = '') or not FindFirst(AddBackslash(Dir) + 'Beeper*.exe', Found) then
    exit;
  try
    repeat
      if Pos('Uninstall', Found.Name) = 0 then
      begin
        Result := AddBackslash(Dir) + Found.Name;
        exit;
      end;
    until not FindNext(Found);
  finally
    FindClose(Found);
  end;
end;

{ Beeper Desktop's per-user uninstall entry (Key): the command that removes
  it silently, and its exe ('' when it cannot be found). False when Beeper is
  not installed. }
function FindBeeper(var Key, Command, Exe: String): Boolean;
var
  Names: TArrayOfString;
  I, Comma: Integer;
  Name, Location: String;
begin
  Result := False;
  if not RegGetSubkeyNames(HKCU, UNINSTALL_KEY, Names) then
    exit;
  for I := 0 to GetArrayLength(Names) - 1 do
  begin
    Key := UNINSTALL_KEY + '\' + Names[I];
    if RegQueryStringValue(HKCU, Key, 'DisplayName', Name) and (Pos('Beeper', Name) = 1) then
    begin
      if not RegQueryStringValue(HKCU, Key, 'QuietUninstallString', Command) then
      begin
        if not RegQueryStringValue(HKCU, Key, 'UninstallString', Command) then
          continue;
        Command := Command + ' /S';
      end;
      { DisplayIcon is "C:\...\Beeper.exe",0 }
      Exe := '';
      if RegQueryStringValue(HKCU, Key, 'DisplayIcon', Exe) then
      begin
        Comma := Pos('.exe', Lowercase(Exe));
        if Comma > 0 then
          Exe := RemoveQuotes(Copy(Exe, 1, Comma + 3));
      end;
      { The exe sits in InstallLocation, beside the uninstaller. }
      if (Exe = '') and RegQueryStringValue(HKCU, Key, 'InstallLocation', Location) then
        Exe := BeeperExeIn(RemoveQuotes(Location));
      Result := True;
      exit;
    end;
  end;
end;

{ Split '"C:\path\Uninstall Beeper.exe" /currentuser /S' into the exe and
  its parameters. }
procedure SplitCommand(Command: String; var FileName, Params: String);
var
  P: Integer;
begin
  P := Pos('.exe', Lowercase(Command));
  if P = 0 then
  begin
    FileName := RemoveQuotes(Trim(Command));
    Params := '';
    exit;
  end;
  FileName := RemoveQuotes(Trim(Copy(Command, 1, P + 3)));
  Params := Copy(Command, P + 4, Length(Command));
  if (Length(Params) > 0) and (Params[1] = '"') then
    Delete(Params, 1, 1);
  Params := Trim(Params);
end;

{ Beeper has been removed: its uninstaller deleted its uninstall entry, and
  the exe, when known, is gone too. A missing exe alone is not enough: it says
  nothing when the exe was never found. }
function BeeperGone(Key, Exe: String): Boolean;
begin
  Result := not RegKeyExists(HKCU, Key) and ((Exe = '') or not FileExists(Exe));
end;

{ Remove Beeper and its data: its own uninstaller leaves %APPDATA%\BeeperTexts
  behind, and that folder holds the person's local chats. }
procedure RemoveBeeper(Key, Command, Exe: String);
var
  FileName, Params: String;
  ResultCode, Waited: Integer;
begin
  { A running Beeper holds its files open, and its uninstaller fails. }
  if Exe <> '' then
    Exec(ExpandConstant('{sys}\taskkill.exe'), '/F /T /IM "' + ExtractFileName(Exe) + '"', '',
      SW_HIDE, ewWaitUntilTerminated, ResultCode);
  SplitCommand(Command, FileName, Params);
  if Exe = '' then
    Exe := BeeperExeIn(ExtractFileDir(FileName));
  if not Exec(FileName, Params, '', SW_HIDE, ewWaitUntilTerminated, ResultCode) then
    exit;
  { An NSIS uninstaller copies itself to %TEMP% and returns at once, so wait for
    Beeper itself to go. }
  Waited := 0;
  while not BeeperGone(Key, Exe) and (Waited < 60) do
  begin
    Sleep(1000);
    Waited := Waited + 1;
  end;
  { Only once Beeper is gone: its data without the app just signs the user out. }
  if BeeperGone(Key, Exe) then
    DelTree(ExpandConstant('{userappdata}\BeeperTexts'), True, True, True);
end;

{ What to remove besides SealGate itself, in one window. SealGate's data is
  ticked: a stale sign-in sends the next install to the old account's backend,
  and a stale Beeper access breaks the next install's approval. Beeper is
  ticked only when this setup installed it, since it is the person's messaging
  app. Shown before Inno's own confirmation, which cannot be turned off: this
  is the last point where Cancel still stops the uninstall cleanly. }
function ChooseWhatToRemove(): Boolean;
var
  Form: TSetupForm;
  Intro: TNewStaticText;
  DataBox, BeeperBox: TNewCheckBox;
  UninstallButton, CancelButton: TNewButton;
  Marker: String;
  Left, Width, Top: Integer;
begin
  Form := CreateCustomForm(ScaleX(460), ScaleY(200), False, False);
  try
    Form.Caption := 'Uninstall {#EditionName}';
    Left := ScaleX(16);
    Width := Form.ClientWidth - 2 * Left;

    Intro := TNewStaticText.Create(Form);
    Intro.Parent := Form;
    Intro.Left := Left;
    Intro.Top := ScaleY(16);
    Intro.Width := Width;
    Intro.Caption := 'Also remove:';

    DataBox := TNewCheckBox.Create(Form);
    DataBox.Parent := Form;
    DataBox.Left := Left;
    DataBox.Top := Intro.Top + Intro.Height + ScaleY(12);
    DataBox.Width := Width;
    DataBox.Height := ScaleY(20);
    DataBox.Caption := '{#EditionShort} logs, settings and access to Beeper';
    DataBox.Checked := True;
    Top := DataBox.Top + DataBox.Height + ScaleY(8);

    BeeperBox := nil;
    { Another setup or an install script (for any backend) still connects
      Beeper: leave it. The desktop app does not use Beeper. }
    if HasBeeper and not OtherCopyInstalled() and not OtherInstallRecord('*.json') then
    begin
      BeeperBox := TNewCheckBox.Create(Form);
      BeeperBox.Parent := Form;
      BeeperBox.Left := Left;
      BeeperBox.Top := Top;
      BeeperBox.Width := Width;
      BeeperBox.Height := ScaleY(20);
      BeeperBox.Caption := 'Beeper, with the chats and settings it stored here';
      BeeperBox.Checked := RegQueryStringValue(HKCU, SEALGATE_KEY, INSTALLED_BEEPER, Marker) and
        (Marker = '1');
      Top := BeeperBox.Top + BeeperBox.Height + ScaleY(8);
    end;

    CancelButton := TNewButton.Create(Form);
    CancelButton.Parent := Form;
    CancelButton.Caption := 'Cancel';
    CancelButton.ModalResult := mrCancel;
    CancelButton.Cancel := True;
    CancelButton.Width := ScaleX(85);
    CancelButton.Height := ScaleY(25);
    CancelButton.Left := Form.ClientWidth - Left - CancelButton.Width;
    CancelButton.Top := Top + ScaleY(16);

    UninstallButton := TNewButton.Create(Form);
    UninstallButton.Parent := Form;
    UninstallButton.Caption := 'Uninstall';
    UninstallButton.ModalResult := mrOk;
    UninstallButton.Default := True;
    UninstallButton.Width := CancelButton.Width;
    UninstallButton.Height := CancelButton.Height;
    UninstallButton.Left := CancelButton.Left - ScaleX(8) - UninstallButton.Width;
    UninstallButton.Top := CancelButton.Top;

    Form.ClientHeight := CancelButton.Top + CancelButton.Height + ScaleY(16);
    Form.ActiveControl := UninstallButton;
    Result := Form.ShowModal() = mrOk;
    if Result then
    begin
      UninstallData := DataBox.Checked;
      UninstallBeeper := (BeeperBox <> nil) and BeeperBox.Checked;
    end;
  finally
    Form.Free();
  end;
end;

{ /KEEPDATA on the uninstaller's command line: keep SealGate's data (the
  sign-in, turned off) in a silent uninstall, which otherwise removes it. }
function KeepDataSwitch(): Boolean;
var
  I: Integer;
begin
  Result := False;
  for I := 1 to ParamCount do
    if CompareText(ParamStr(I), '/KEEPDATA') = 0 then
      Result := True;
end;

{ A silent uninstall removes SealGate's data (/KEEPDATA keeps it) and leaves Beeper. }
function InitializeUninstall(): Boolean;
begin
  UninstallData := not KeepDataSwitch();
  UninstallBeeper := False;
  HasBeeper := FindBeeper(BeeperKey, BeeperCommand, BeeperExe);
  Result := True;
  if not UninstallSilent() then
    Result := ChooseWhatToRemove();
end;

{ Stop the daemon and remove its logon task before the files go, then remove
  what the person chose. }
procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  ResultCode: Integer;
  Params: String;
  ServiceGone, SkillsRemoved: Boolean;
begin
  if CurUninstallStep = usUninstall then
  begin
    ServiceGone := True;
    if FileExists(DaemonExe()) then
    begin
      { Only this setup's part: its profile goes (or is turned off when the
        person keeps their data), and the logon task stays while another
        SealGate install (the desktop app) remains. It moves to that
        install's exe, since this one is deleted next (--removes-exe). }
      Params := 'uninstall --installer ' + INSTALLER_ID + ' --removes-exe';
      if ProfileName() <> '' then
        Params := ProfileArg() + Params;
      if UninstallData then
        Params := Params + ' --purge';
      if not Exec(DaemonExe(), Params, '', SW_HIDE, ewWaitUntilTerminated, ResultCode)
        or (ResultCode <> 0) then
        Log('sealgate-stdiod ' + Params + ' failed: ' + IntToStr(ResultCode));
      { The agent skill belongs to the computer: remove it only once no
        service remains to add it back ('status' exits 4: not installed),
        and before the files go: it runs npx from the bundled Node. Best
        effort, and a no-op unless SealGate installed the skill. }
      Exec(DaemonExe(), 'status', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
      ServiceGone := ResultCode = 4;
      if ServiceGone then
        SkillsRemoved := Exec(DaemonExe(), 'setup remove-skills', '', SW_HIDE,
          ewWaitUntilTerminated, ResultCode) and (ResultCode = 0);
      if ServiceGone and not SkillsRemoved then
      begin
        { The program goes next, so its record of the skill cannot help a
          later removal: name the command that removes it by hand. }
        Log('setup remove-skills failed: ' + IntToStr(ResultCode));
        if not UninstallSilent() then
          MsgBox('SealGate could not remove its skill from your AI agents. ' +
            'To remove it yourself, run:' + #13#10#13#10 +
            'npx -y skills@1.10.1 remove sealgate-gateway -g -y', mbInformation, MB_OK);
      end;
    end;
    if UninstallData and ServiceGone and not OtherCopyInstalled() then
    begin
      { Beeper's MCP proxy keeps SealGate's sign-in to Beeper here. Kept
        while the service runs for another install (the desktop app, an
        install script, another copy of this setup): their Beeper servers
        sign in with it. }
      DelTree(ExpandConstant('{%USERPROFILE}\.beeper-mcp-auth'), True, True, True);
      RegDeleteValue(HKCU, SEALGATE_KEY, INSTALLED_BEEPER);
      RegDeleteKeyIfEmpty(HKCU, SEALGATE_KEY);
      RegDeleteKeyIfEmpty(HKCU, 'Software\SealGate');
    end;
    if UninstallBeeper then
      RemoveBeeper(BeeperKey, BeeperCommand, BeeperExe);
  end;
  if CurUninstallStep = usPostUninstall then
    RemoveFromPath(ExpandConstant('{app}'));
end;

procedure DeinitializeSetup();
var
  ResultCode: Integer;
begin
  { Closing the wizard mid-step must not leave the step running. }
  if StepKind <> STEP_NONE then
    SaveStringToFile(StepStop, 'stop', False);
  { PrepareToInstall stopped a registered daemon to replace its files, and
    the sign-in page registers it again. A silent upgrade skips that page and
    a person can close setup before it: start the daemon again here, so an
    upgrade never leaves it stopped. }
  if FilesInstalled and ServiceWasRegistered and not SignInDone and FileExists(DaemonExe()) then
  begin
    if ProfileName() <> '' then
      Exec(DaemonExe(), ProfileArg() + 'install --installer ' + INSTALLER_ID, '', SW_HIDE,
        ewWaitUntilTerminated, ResultCode)
    else
      Exec(DaemonExe(), 'install', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
    Log('restored the logon task after setup ended before sign-in: install exited ' +
      IntToStr(ResultCode));
  end;
end;

{ The running daemon holds its exe open; stop it before the files are
  replaced. Setup registers it again on the sign-in page. }
function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  ResultCode: Integer;
begin
  Result := '';
  { Before stopping it: which version is installed, and is it newer than the
    one this setup carries? Then it stays (BundledDaemonWanted). }
  InstalledDaemonAtStart := InstalledDaemonVersion();
  KeepInstalledDaemon := CompareVersions(InstalledDaemonAtStart, '{#AppVersion}') > 0;
  if KeepInstalledDaemon then
    Log('keeping the installed sealgate-stdiod ' + InstalledDaemonAtStart +
      ': it is newer than the ' + '{#AppVersion}' + ' this setup carries');
#ifdef TakesOverOldEntry
  TakingOver := OldGatewayCopy();
  if TakingOver then
  begin
    if RegQueryStringValue(HKCU, UNINSTALL_KEY + '\{#OldAppKey}', 'InstallLocation', OldDir) then
      OldDir := RemoveBackslashUnlessRoot(OldDir);
    Log('taking over the old entry in ' + OldDir);
    if (OldDir <> '') and FileExists(OldDir + '\sealgate-stdiod.exe') then
    begin
      Exec(OldDir + '\sealgate-stdiod.exe', 'status', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
      ServiceWasRegistered := (ResultCode = 0) or (ResultCode = 3);
      Exec(OldDir + '\sealgate-stdiod.exe', 'uninstall', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
    end;
  end;
#endif
  if FileExists(DaemonExe()) then
  begin
    { 'status' exits 0 (running) or 3 (registered, not running) when the
      logon task exists, 4 when it does not. }
    Exec(DaemonExe(), 'status', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
    ServiceWasRegistered := ServiceWasRegistered or (ResultCode = 0) or (ResultCode = 3);
    Exec(DaemonExe(), 'uninstall', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
  end;
end;

{ This setup cannot run until another SealGate install is updated: say so,
  and offer a button that opens that install's download page. }
procedure AskToUpdateFirst(Product, Url: String);
var
  Form: TSetupForm;
  Text: TNewStaticText;
  UpdateButton, CloseButton: TNewButton;
  Left, ErrorCode: Integer;
begin
  Form := CreateCustomForm(ScaleX(440), ScaleY(160), False, False);
  try
    Form.Caption := '{#EditionName} Setup';
    Left := ScaleX(16);
    Text := TNewStaticText.Create(Form);
    Text.Parent := Form;
    Text.Left := Left;
    Text.Top := ScaleY(16);
    Text.Width := Form.ClientWidth - 2 * Left;
    Text.AutoSize := False;
    Text.WordWrap := True;
    Text.Height := ScaleY(80);
    Text.Caption := 'An older version of ' + Product + ' is installed on this PC. ' +
      'Update it first, then run {#EditionName} Setup again.' + #13#10#13#10 +
      'Your connection stays as it is.';

    CloseButton := TNewButton.Create(Form);
    CloseButton.Parent := Form;
    CloseButton.Caption := 'Close';
    CloseButton.ModalResult := mrCancel;
    CloseButton.Cancel := True;
    CloseButton.Width := ScaleX(85);
    CloseButton.Height := ScaleY(25);
    CloseButton.Left := Form.ClientWidth - Left - CloseButton.Width;
    CloseButton.Top := Text.Top + Text.Height + ScaleY(12);

    UpdateButton := TNewButton.Create(Form);
    UpdateButton.Parent := Form;
    UpdateButton.Caption := 'Update ' + Product;
    UpdateButton.ModalResult := mrOk;
    UpdateButton.Default := True;
    UpdateButton.Width := ScaleX(200);
    UpdateButton.Height := CloseButton.Height;
    UpdateButton.Left := CloseButton.Left - ScaleX(8) - UpdateButton.Width;
    UpdateButton.Top := CloseButton.Top;

    Form.ClientHeight := CloseButton.Top + CloseButton.Height + ScaleY(16);
    Form.ActiveControl := UpdateButton;
    if Form.ShowModal() = mrOk then
      ShellExecAsOriginalUser('open', Url, '', '', SW_SHOWNORMAL, ewNoWait, ErrorCode);
  finally
    Form.Free();
  end;
end;

#ifdef TakesOverOldEntry
{ A Beeper edition installed before the copies became separate products: the
  old shared AppId, not this backend's copy, and older than 0.6.27. Its
  uninstaller is from that version: it removes the logon task that this
  setup's stdiod shares, and with "remove all data" every profile, this
  setup's sign-in included. The Beeper setup updates it to a safe one. }
function OldBeeperCopy(): Boolean;
var
  Version: String;
begin
  Result := False;
  if not RegKeyExists(HKCU, UNINSTALL_KEY + '\{#OldAppKey}') or OldGatewayCopy() then
    exit;
  if not RegQueryStringValue(HKCU, UNINSTALL_KEY + '\{#OldAppKey}', 'DisplayVersion', Version) then
    Version := '';
  Result := CompareVersions(Version, '0.6.27') < 0;
end;

function InitializeSetup(): Boolean;
begin
  Result := True;
  if OldBeeperCopy() then
  begin
    Log('an older SealGate for Beeper is installed: update it first');
    if not WizardSilent then
      AskToUpdateFirst('SealGate for Beeper', 'https://beeper.sealgate.ai/get_sealgate_for_beeper');
    Result := False;
  end;
end;
#endif

#if EditionInstaller == "beeper-setup"
{ A release copy installed before the copies became separate products: it
  sits under this setup's AppId, so running this setup would update that
  entry into this one and leave the release sign-in with no install of its
  own. SealGate Gateway Setup takes it over; this setup runs after that.
  Older than 0.6.27, and signed in to dashboard.sealgate.ai only (in the
  root, or already moved to its profile by a newer stdiod). }
function OldGatewayCopy(): Boolean;
var
  Version: String;
  Config: AnsiString;
begin
  Result := False;
  if not RegQueryStringValue(HKCU, UNINSTALL_KEY + '\{#OldAppKey}', 'DisplayVersion', Version) then
    exit;
  if CompareVersions(Version, '0.6.27') >= 0 then
    exit;
  if FileExists(ConfigRoot() + '\installs\beeper-setup.json') or
    DirExists(ConfigRoot() + '\profiles\beeper') then
    exit;
  if LoadStringFromFile(ConfigRoot() + '\config.toml', Config) and
    (Pos('://dashboard.sealgate.ai', String(Config)) > 0) then
    Result := True
  else
    Result := DirExists(ConfigRoot() + '\profiles\release');
end;

function InitializeSetup(): Boolean;
begin
  Result := True;
  if OldGatewayCopy() then
  begin
    Log('an older SealGate copy for dashboard.sealgate.ai is installed: update it first');
    if not WizardSilent then
      AskToUpdateFirst('SealGate Gateway', 'https://sealgate.ai/connect');
    Result := False;
  end;
end;
#endif
