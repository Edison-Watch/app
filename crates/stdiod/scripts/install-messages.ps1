#Requires -Version 5.1
<#
.SYNOPSIS
  install-messages.ps1 - wire message-mcp (Messages, local) into the SealGate
  MCP gateway on Windows.

.DESCRIPTION
  The Windows counterpart of install-messages.sh, with the same commands,
  flags and environment variables. Runs on Windows PowerShell 5.1
  (preinstalled on every Windows 10/11) and on PowerShell 7+. No admin rights
  are needed: everything lands under the user's profile.

  message-mcp (https://github.com/Edison-Watch/message-mcp) is an MCP server
  over stdio that reads and replies to WhatsApp, Telegram, Google Messages,
  Messenger, Instagram, LinkedIn, X DMs and LINE from this PC. This script
  runs it through the sealgate-stdiod tunnel daemon, so an AI agent reaches
  it through SealGate.

  One-liner, typed into PowerShell (runs 'install' with the defaults). A
  SealGate dashboard serves a copy aimed at itself.

    irm https://raw.githubusercontent.com/Edison-Watch/app/main/crates/stdiod/scripts/install-messages.ps1 | iex

  Not wrapped in 'powershell -ExecutionPolicy Bypass -Command "..."': that
  starts a process whose command line Defender flags, and the execution
  policy does not apply to a script run from memory anyway.

  With a command or flags (same names as the bash script):

    & ([scriptblock]::Create((irm https://raw.githubusercontent.com/Edison-Watch/app/main/crates/stdiod/scripts/install-messages.ps1))) install --demo --no-open

  Every flag is also an UPPER_SNAKE environment variable (SG_BACKEND, ...), so
  the plain one-liner can be steered without the scriptblock form.

  What it automates:
    1. Install prerequisites: sealgate-stdiod (prebuilt checksum-verified
       release exe) and message-mcp (release zip, checksum verified, into
       the daemon's runtimes folder). Both behind the --install-deps consent
       gate (on by default for 'install'). No Node: message-mcp is a native
       exe.
    2. Authorize this device to SealGate via the stdiod browser/device flow
       ('sealgate-stdiod login').
    3. Supervise the tunnel daemon ('sealgate-stdiod install' registers a
       per-user Scheduled Task that starts at logon and restarts on failure).
    4. Submit message-mcp as a tunnel server ('sealgate-stdiod server add
       messages --command message-mcp', the bare command and no args: the
       launch the dashboard's marketplace entry names, so a deployment
       auto-approves it as it does Beeper's; else it waits for an admin).
    5. Install SealGate's agent skill for the AI agents on this PC
       ('sealgate-stdiod setup install-skills'; skip it with --no-skills).
       It goes through npx, so without Node it is skipped with a note.

  What still needs a human (each one printed with the exact action):
    A. Approve the submitted 'messages' server in the SealGate dashboard, if
       the deployment queues submissions.
    B. Link an account: ask the agent, e.g. "link my WhatsApp". It sends a QR
       code or a sign-in page.

  Layout on disk (all per-user, no admin):
    %LOCALAPPDATA%\Programs\sealgate-stdiod\sealgate-stdiod.exe
    %LOCALAPPDATA%\Programs\sealgate-stdiod\runtimes\message-mcp\message-mcp.exe
    %LOCALAPPDATA%\Programs\sealgate-stdiod\runtimes\message-mcp\VERSION  (installed version)
    %USERPROFILE%\.config\sealgate-stdiod\                     (sign-in, daemon state)
    %APPDATA%\message-mcp\                                     (message-mcp's own data)
  The daemon searches <its exe folder>\runtimes\message-mcp for child
  programs (sealgate-stdiod 0.6.29 and newer), the way it finds npx in
  runtimes\node, so the registered bare command 'message-mcp' resolves with
  no PATH change. For the desktop app's daemon (resources\bin) the folder is
  resources\runtimes\message-mcp. An old SealGate Beeper setup program's
  uninstaller deletes the whole sealgate-stdiod folder, this one included;
  Node in runtimes\node has the same exposure, and re-running install puts
  it back.

  Compatibility notes: written for Windows PowerShell 5.1, so no ternaries,
  no '??', no -SkipHttpErrorCheck, no $IsWindows without a guard. Native
  commands run through Invoke-Native, which keeps their stderr from becoming
  a terminating error under $ErrorActionPreference = 'Stop'.
#>
param(
    # Command and GNU-style flags, parsed by hand below so they match the
    # bash script exactly ('install --demo --no-open'). PowerShell hands
    # '--x' tokens through untouched, and collects unknown '-x' ones here too.
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]] $Arguments
)

# Typed as `irm ... | iex`, this script runs in the caller's own session scope,
# so its preferences, variables and functions would outlive the run. Note what
# is there now; Restore-CallerScope puts it back when the run ends.
$__sgCaller = @{
    Vars  = @(Get-Variable -Scope 0 | ForEach-Object { $_.Name })
    Fns   = @(Get-ChildItem function: | ForEach-Object { $_.Name })
    Prefs = @{}
}
foreach ($__sgName in 'ErrorActionPreference', 'ProgressPreference', 'PSNativeCommandUseErrorActionPreference') {
    $__sgVar = Get-Variable -Name $__sgName -Scope 0 -ErrorAction SilentlyContinue
    if ($__sgVar) { $__sgCaller.Prefs[$__sgName] = $__sgVar.Value }
}

$ErrorActionPreference = 'Stop'
# PowerShell 7.4+ can turn a native command's non-zero exit into a terminating
# error under 'Stop'. Exit codes are read explicitly everywhere below.
$PSNativeCommandUseErrorActionPreference = $false
# Invoke-WebRequest under 5.1 is very slow with its progress bar on.
$ProgressPreference = 'SilentlyContinue'
# Older Windows 10 builds default .NET Framework to TLS 1.0/1.1, which GitHub
# refuses.
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch {}

# Keep sealgate-stdiod (anyhow) from spilling a Rust backtrace on expected
# failures; its exit codes are translated into actionable messages here.
if (-not $env:RUST_BACKTRACE) { $env:RUST_BACKTRACE = '0' }
if (-not $env:RUST_LIB_BACKTRACE) { $env:RUST_LIB_BACKTRACE = '0' }


# ---------------------------------------------------------------------------
# Defaults (every one overridable by flag or environment variable)
# ---------------------------------------------------------------------------
# A SealGate deployment serving this script fills these in with its own
# address and stdiod profile name, so that copy installs for it with no flags.
# The copy on GitHub keeps them unfilled and the defaults below apply.
$script:BAKED_BACKEND = '__SEALGATE_BACKEND__'
$script:BAKED_SCRIPT_URL = '__SEALGATE_SCRIPT_URL__'
$script:BAKED_PROFILE = '__SEALGATE_PROFILE__'
if ($script:BAKED_BACKEND.StartsWith('__')) { $script:BAKED_BACKEND = ''; $script:BAKED_SCRIPT_URL = '' }
if ($script:BAKED_PROFILE.StartsWith('__')) { $script:BAKED_PROFILE = '' }
# The stdiod profile this script signs in to: every backend has its own, so
# installing for one backend never replaces the sign-in of another. Empty
# until Resolve-Profile asks sealgate-stdiod for the backend's profile.
$script:SG_PROFILE = if ($env:SG_PROFILE) { $env:SG_PROFILE } else { $script:BAKED_PROFILE }
# Fetching the script from a deployment is an explicit choice, like SG_BACKEND.
$script:SG_BACKEND_SET = [bool]$env:SG_BACKEND -or [bool]$script:BAKED_BACKEND
$script:SG_BACKEND = if ($env:SG_BACKEND) { $env:SG_BACKEND } elseif ($script:BAKED_BACKEND) { $script:BAKED_BACKEND } else { 'https://dashboard.sealgate.ai' }
# What chose the backend, for messages that tell the user how to undo it.
$script:SG_BACKEND_FROM = if ($env:SG_BACKEND) { 'SG_BACKEND' } elseif ($script:BAKED_BACKEND) { 'baked' } else { '' }
$script:SG_API_KEY = if ($env:SG_API_KEY) { $env:SG_API_KEY } else { '' }
$script:SERVER_NAME = if ($env:SERVER_NAME) { $env:SERVER_NAME } else { 'messages' }
$script:DEVICE_LABEL = if ($env:DEVICE_LABEL) { $env:DEVICE_LABEL } elseif ($env:COMPUTERNAME) { $env:COMPUTERNAME } else { 'my-pc' }
$script:CONNECT_WAIT = if ($env:CONNECT_WAIT) { [int]$env:CONNECT_WAIT } else { 45 }
# Seconds between same-name retries of a 409 (see Submit-MessagesServer).
$script:SETTLE_WAIT = if ($env:SETTLE_WAIT) { [int]$env:SETTLE_WAIT } else { 3 }
$script:STDIOD_REPO = if ($env:STDIOD_REPO) { $env:STDIOD_REPO } else { 'Edison-Watch/app' }
$script:STDIOD_TAG = if ($env:STDIOD_TAG) { $env:STDIOD_TAG } else { '' }
$script:STDIOD_CHANNEL_SET = [bool]$env:STDIOD_PRERELEASE
$script:STDIOD_PRERELEASE = ($env:STDIOD_PRERELEASE -eq '1')
# message-mcp releases: the newest by default, MESSAGE_MCP_TAG / --mcp-tag
# pins one. MESSAGE_MCP_DOWNLOAD_BASE replaces
# https://github.com/<repo>/releases/download (the tag folder is appended), so
# tests can serve a fake release from a local folder or server.
$script:MESSAGE_MCP_REPO = if ($env:MESSAGE_MCP_REPO) { $env:MESSAGE_MCP_REPO } else { 'Edison-Watch/message-mcp' }
$script:MESSAGE_MCP_TAG = if ($env:MESSAGE_MCP_TAG) { $env:MESSAGE_MCP_TAG } else { '' }
$script:MESSAGE_MCP_DOWNLOAD_BASE = if ($env:MESSAGE_MCP_DOWNLOAD_BASE) { $env:MESSAGE_MCP_DOWNLOAD_BASE.TrimEnd('/') } else { '' }

$script:DRY_RUN = $false
$script:CHECK_ONLY = $false
$script:INSTALL_DEPS = $true
$script:ASSUME_YES = $false
$script:YES_SET = $false
$script:INTERACTIVE = $false
$script:JSON = $false
$script:VERBOSE_LOG = $false
$script:NO_COLOR_FLAG = $false
$script:NO_OPEN = $false
$script:RELOGIN = $false
$script:NEW_DEVICE = $false
$script:PURGE = $false
# SEALGATE_SKIP_SKILLS asks the same as --no-skills, read as the daemon reads
# it. The script must still record it (Save-SkillOptOut): the supervised
# daemon does not inherit this environment.
$script:NO_SKILLS = [bool]$env:SEALGATE_SKIP_SKILLS -and (@('', '0', 'false') -notcontains $env:SEALGATE_SKIP_SKILLS.Trim().ToLower())
$script:STDIOD_CONNECTED = $false
$script:STDIOD_CRED_STATE = ''

$script:PROG = 'install-messages.ps1'
$script:SCRIPT_URL = if ($script:BAKED_SCRIPT_URL) { $script:BAKED_SCRIPT_URL } else { "https://raw.githubusercontent.com/$($script:STDIOD_REPO)/main/crates/stdiod/scripts/install-messages.ps1" }
# Per-user install roots. NODE_DIR is where the daemon looks for npx on its
# own (another SealGate install may have put Node there); this script never
# installs Node, it only finds it for the agent-skill step.
$script:LOCALAPPDATA = if ($env:LOCALAPPDATA) { $env:LOCALAPPDATA } else { Join-Path $HOME 'AppData\Local' }
$script:INSTALL_DIR = Join-Path $script:LOCALAPPDATA 'Programs\sealgate-stdiod'
$script:NODE_DIR = Join-Path $script:INSTALL_DIR 'runtimes\node'
$script:STDIOD_EXE = Join-Path $script:INSTALL_DIR 'sealgate-stdiod.exe'
# message-mcp lives in the daemon's own runtimes folder, beside Node's
# (Set-McpPaths picks the folder for the daemon exe actually in use). The
# daemon searches <exe dir>\runtimes\message-mcp for child programs, as it
# finds npx in runtimes\node, so no PATH change is needed.
$script:MCP_DIR = Join-Path $script:INSTALL_DIR 'runtimes\message-mcp'
$script:MCP_EXE = Join-Path $script:MCP_DIR 'message-mcp.exe'
$script:MCP_VERSION_FILE = Join-Path $script:MCP_DIR 'VERSION'
# The command the server is registered with: the bare name. The dashboard
# auto-approves a device server only when its launch matches the marketplace
# entry exactly ('message-mcp', no args), so every install registers the
# same launch, and the daemon resolves it to message-mcp.exe through PATHEXT.
$script:MCP_COMMAND = 'message-mcp'
# The first sealgate-stdiod release whose daemon searches runtimes\message-mcp
# (RUNTIME_SUBDIRS in crates/stdiod/crates/sealgate-stdiod/src/proc.rs). Must
# be the first release that contains that entry; an older daemon cannot find
# the bare command.
$script:MIN_STDIOD_VERSION = '0.6.29'
# Where an earlier, unreleased version of this script put message-mcp (and
# added to the user PATH); removed on sight.
$script:OLD_MCP_DIR = Join-Path $script:LOCALAPPDATA 'Programs\sealgate-message-mcp'
$script:HOME_DIR = if ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME }
# message-mcp's own data (linked accounts, messages): os.UserConfigDir()
# + 'message-mcp' in its main.go, which is %APPDATA% on Windows. Only
# 'uninstall --purge' touches it.
$script:MCP_DATA_DIR = if ($env:APPDATA) { Join-Path $env:APPDATA 'message-mcp' } else { Join-Path $script:HOME_DIR 'AppData\Roaming\message-mcp' }

# How to re-run this script, for the 'fix:' lines. A file on disk is called
# by path; the piped one-liner has no path, so the scriptblock form is used.
$script:RERUN = if ($PSCommandPath) { "& '$PSCommandPath'" } else { "& ([scriptblock]::Create((irm $($script:SCRIPT_URL)))) " }

# ---------------------------------------------------------------------------
# Output helpers (data to the pipeline, diagnostics + progress to the host)
# ---------------------------------------------------------------------------
$script:COLOR = $false
function Initialize-Colors {
    if ($script:NO_COLOR_FLAG -or $env:NO_COLOR) { return }
    $script:COLOR = $true
}
function Write-Diag([string]$Text, [string]$Color) {
    if ($script:COLOR -and $Color) { Write-Host $Text -ForegroundColor $Color } else { Write-Host $Text }
}
function Log([string]$Text) { Write-Diag $Text }
function Step([string]$Text) { Write-Diag ">> $Text" 'Cyan' }
function Ok([string]$Text) { Write-Diag "   + $Text" 'Green' }
function Info([string]$Text) { Write-Diag "   - $Text" 'DarkGray' }
function Warn([string]$Text) { Write-Diag "   ! $Text" 'Yellow' }
function Todo([string]$Text) { Write-Diag "   action: $Text" 'Cyan' }
function Vlog([string]$Text) { if ($script:VERBOSE_LOG) { Write-Diag "   debug: $Text" 'DarkGray' } }

# Die: print the error + fix and unwind to the dispatcher, which turns it into
# exit code 1. A throw (not 'exit') so an interactive session that dot-sourced
# or scriptblock-invoked the script is not closed on error. The fix rides in
# Exception.Data rather than a custom exception class: PowerShell classes have
# version-specific quirks under Invoke-Expression, and Data works the same on
# 5.1 and 7.
function Die([string]$Message, [string]$Fix = '') {
    $e = New-Object System.Exception $Message
    $e.Data['fix'] = $Fix
    throw $e
}

# Run a native command, capturing stdout+stderr as text and the exit code in
# $script:LastRc. Native stderr under 2>&1 becomes ErrorRecords, which Windows
# PowerShell 5.1 turns into a terminating error when the preference is 'Stop';
# lowering it around the call is the documented way out.
function Invoke-Native([string]$File, [string[]]$ArgList) {
    Vlog "run: $File $($ArgList -join ' ')"
    if (-not (Get-Command $File -ErrorAction SilentlyContinue)) { $script:LastRc = 127; return "command not found: $File" }
    $eap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $File @ArgList 2>&1 | ForEach-Object { "$_" }
        $script:LastRc = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $eap
    }
    if ($null -eq $out) { return '' }
    return (($out -join "`n").TrimEnd())
}

# Run a native command with output shown live (login, install). Returns the
# exit code.
function Invoke-Live([string]$File, [string[]]$ArgList) {
    if ($script:DRY_RUN) { Write-Diag "   would run: $File $($ArgList -join ' ')" 'Cyan'; return 0 }
    Vlog "run: $File $($ArgList -join ' ')"
    if (-not (Get-Command $File -ErrorAction SilentlyContinue)) { Warn "command not found: $File"; return 127 }
    $eap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & $File @ArgList 2>&1 | ForEach-Object { Write-Host "$_" }
        return $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $eap
    }
}

function Test-Command([string]$Name) {
    return [bool](Get-Command $Name -ErrorAction SilentlyContinue)
}

function Confirm-Action([string]$Question) {
    if ($script:DRY_RUN) { return $true }
    if ($script:ASSUME_YES) { return $true }
    if (-not $script:INTERACTIVE) {
        Die "refusing to run a confirming action non-interactively: $Question" 'pass --yes to proceed, or --dry-run to preview'
    }
    $ans = Read-Host "$Question [y/N]"
    return ($ans -eq 'y' -or $ans -eq 'Y')
}

# Windows PowerShell 5.1 has no $IsWindows; 5.1 only ever runs on Windows.
function Test-IsWindows {
    if ($PSVersionTable.PSVersion.Major -lt 6) { return $true }
    return [bool]$IsWindows
}

function Require-SupportedPlatform {
    if (-not (Test-IsWindows)) {
        Die 'this installer is for Windows' 'on macOS or Linux run install-messages.sh: curl -fsSL https://raw.githubusercontent.com/Edison-Watch/app/main/crates/stdiod/scripts/install-messages.sh | bash -s -- install'
    }
}

# Machine architecture as the release token: x64 or arm64. Reads the OS
# architecture (not the process one), so an x64 PowerShell on an ARM64 box
# still gets the native binaries.
function Get-Arch {
    $os = ''
    try { $os = [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString() } catch {}
    if (-not $os) {
        $os = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
    }
    switch -Regex ($os) {
        '^(Arm64|ARM64)$' { return 'arm64' }
        '^(X64|AMD64)$' { return 'x64' }
    }
    return ''
}

# ---------------------------------------------------------------------------
# Flag parsing (shared across subcommands; unknown flags fail fast)
# ---------------------------------------------------------------------------
function Get-FlagValue([string[]]$List, [int]$Index, [string]$Flag) {
    if ($Index + 1 -ge $List.Count) { Die "flag '$Flag' needs a value" "example: $Flag <value>" }
    $val = $List[$Index + 1]
    if ($val.StartsWith('-')) { Die "flag '$Flag' needs a value" "example: $Flag <value>" }
    return $val
}

# Returns $true when --help was seen.
function Parse-Flags([string[]]$List) {
    $script:POSITIONAL = @()
    $i = 0
    while ($i -lt $List.Count) {
        $a = $List[$i]
        # Tokens this flag consumes: 2 for the ones that take a value.
        $n = 1
        switch ($a) {
            '--sg-backend' { $script:SG_BACKEND = Get-FlagValue $List $i $a; $script:SG_BACKEND_SET = $true; $script:SG_BACKEND_FROM = '--sg-backend'; $n = 2 }
            '--sg-profile' { $script:SG_PROFILE = Get-FlagValue $List $i $a; $n = 2 }
            '--demo' { $script:SG_BACKEND = 'https://demo-dashboard.sealgate.ai'; $script:SG_BACKEND_SET = $true; $script:SG_BACKEND_FROM = '--demo' }
            '--release' { $script:SG_BACKEND = 'https://dashboard.sealgate.ai'; $script:SG_BACKEND_SET = $true; $script:SG_BACKEND_FROM = '--release' }
            # A backend run from a checkout of the product repo listens on 3001;
            # the device login opens the approval page on that local dashboard.
            '--local' { $script:SG_BACKEND = 'http://127.0.0.1:3001'; $script:SG_BACKEND_SET = $true; $script:SG_BACKEND_FROM = '--local' }
            '--sg-api-key' { $script:SG_API_KEY = Get-FlagValue $List $i $a; $n = 2 }
            '--server-name' { $script:SERVER_NAME = Get-FlagValue $List $i $a; $n = 2 }
            '--device-label' { $script:DEVICE_LABEL = Get-FlagValue $List $i $a; $n = 2 }
            '--mcp-tag' { $script:MESSAGE_MCP_TAG = Get-FlagValue $List $i $a; $n = 2 }
            '--no-open' { $script:NO_OPEN = $true }
            '--relogin' { $script:RELOGIN = $true }
            '--new-device' { $script:NEW_DEVICE = $true; $script:RELOGIN = $true }
            '--no-skills' { $script:NO_SKILLS = $true }
            '--purge' { $script:PURGE = $true }
            '--stdiod-tag' { $script:STDIOD_TAG = Get-FlagValue $List $i $a; $n = 2 }
            '--stdiod-prerelease' { $script:STDIOD_PRERELEASE = $true; $script:STDIOD_CHANNEL_SET = $true }
            '--stdiod-release' { $script:STDIOD_PRERELEASE = $false; $script:STDIOD_CHANNEL_SET = $true }
            '--check' { $script:CHECK_ONLY = $true }
            '--dry-run' { $script:DRY_RUN = $true }
            '-y' { $script:ASSUME_YES = $true; $script:YES_SET = $true }
            '--yes' { $script:ASSUME_YES = $true; $script:YES_SET = $true }
            '--interactive' { $script:INTERACTIVE = $true; $script:ASSUME_YES = $false; $script:YES_SET = $true }
            '--install-deps' { $script:INSTALL_DEPS = $true }
            '--no-install-deps' { $script:INSTALL_DEPS = $false }
            '--no-color' { $script:NO_COLOR_FLAG = $true }
            '--json' { $script:JSON = $true }
            '--verbose' { $script:VERBOSE_LOG = $true }
            '-h' { return $true }
            '--help' { return $true }
            '--' { }
            # --from-source needs a Rust toolchain and a checkout, which the
            # Windows path does not carry; the prebuilt exe is the only path.
            '--from-source' { Die '--from-source is not supported by the Windows installer' 'drop the flag to download the prebuilt exe, or build with cargo from a checkout of crates/stdiod' }
            default {
                if ($a.StartsWith('-')) { Die "unknown flag: $a" "run '$($script:PROG) <command> --help' for accepted flags" }
                $script:POSITIONAL += $a
            }
        }
        $i += $n
    }
    return $false
}

# ---------------------------------------------------------------------------
# HTTP helpers
# ---------------------------------------------------------------------------
# A file:// URL (MESSAGE_MCP_DOWNLOAD_BASE pointing at a local folder, for
# tests) is read from disk: PowerShell 7's Invoke-WebRequest refuses the
# scheme. Its local path, or '' for any other URL.
function Get-FileUrlPath([string]$Url) {
    if ($Url -notmatch '^file:') { return '' }
    return ([System.Uri]$Url).LocalPath
}

function Get-Text([string]$Url, [int]$TimeoutSec = 20) {
    $local = Get-FileUrlPath $Url
    if ($local) { return [System.IO.File]::ReadAllText($local) }
    $r = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec $TimeoutSec
    if ($r.Content -is [byte[]]) { return [System.Text.Encoding]::UTF8.GetString($r.Content) }
    return [string]$r.Content
}

# Download to a file; $false on any failure (the caller decides what it means).
function Get-File([string]$Url, [string]$Dest, [int]$TimeoutSec = 300) {
    try {
        $local = Get-FileUrlPath $Url
        if ($local) { Copy-Item -LiteralPath $local -Destination $Dest -Force -ErrorAction Stop; return (Test-Path $Dest) }
        Invoke-WebRequest -Uri $Url -OutFile $Dest -UseBasicParsing -TimeoutSec $TimeoutSec
        return (Test-Path $Dest)
    } catch {
        Vlog "download failed: $Url ($($_.Exception.Message))"
        return $false
    }
}

function Get-Sha256([string]$Path) {
    return (Get-FileHash -Path $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

# Expected hash for $Name from a 'sha256  name' listing; '' when absent.
function Find-ChecksumFor([string]$Listing, [string]$Name) {
    foreach ($line in ($Listing -split "`n")) {
        $t = $line.Trim()
        if ($t -match "^([0-9a-fA-F]{64})\s+\*?$([regex]::Escape($Name))$") { return $matches[1].ToLowerInvariant() }
    }
    return ''
}
# ---------------------------------------------------------------------------
# PATH handling
# ---------------------------------------------------------------------------
# Prepend a directory to the user's persistent PATH (HKCU\Environment) and to
# this process. Reads and writes the raw registry value so REG_EXPAND_SZ entries
# like %USERPROFILE%\bin survive; [Environment]::SetEnvironmentVariable would
# flatten them.
function Add-UserPath([string]$Dir) {
    $parts = ($env:Path -split ';') | Where-Object { $_ }
    if ($parts -notcontains $Dir) { $env:Path = "$Dir;$env:Path" }
    if ($script:DRY_RUN) { return }
    try {
        $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $true)
        if ($null -eq $key) { return }
        $raw = [string]$key.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        $entries = ($raw -split ';') | Where-Object { $_ }
        if ($entries -contains $Dir) { $key.Close(); return }
        $new = if ($raw) { "$Dir;$raw" } else { $Dir }
        $key.SetValue('Path', $new, [Microsoft.Win32.RegistryValueKind]::ExpandString)
        $key.Close()
        Send-EnvironmentChange
        Info "added $Dir to your user PATH (new terminals pick it up)"
    } catch {
        Warn "could not update the user PATH: $($_.Exception.Message)"
        Todo "add $Dir to your PATH yourself (Settings > System > About > Advanced system settings > Environment Variables)"
    }
}

# Whether the persisted user PATH lists $Dir; $false when it cannot be read.
function Test-UserPathHas([string]$Dir) {
    try {
        $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment')
        if ($null -eq $key) { return $false }
        $raw = [string]$key.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        $key.Close()
        return [bool](@(($raw -split ';') | Where-Object { $_ -and ($_.TrimEnd('\') -ieq $Dir.TrimEnd('\')) }).Count)
    } catch { return $false }
}

# Take $Dir out of the persisted user PATH and this process. Only used to
# clear what an earlier version of this script added (Remove-OldMcpLayout). Other entries, and their unexpanded form, are kept.
function Remove-UserPath([string]$Dir) {
    $env:Path = ((($env:Path -split ';') | Where-Object { $_ -and ($_.TrimEnd('\') -ine $Dir.TrimEnd('\')) }) -join ';')
    if ($script:DRY_RUN) { if (Test-UserPathHas $Dir) { Info "would remove $Dir from your user PATH" }; return }
    try {
        $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $true)
        if ($null -eq $key) { return }
        $raw = [string]$key.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        $entries = @(($raw -split ';') | Where-Object { $_ })
        $kept = @($entries | Where-Object { $_.TrimEnd('\') -ine $Dir.TrimEnd('\') })
        if ($kept.Count -eq $entries.Count) { $key.Close(); return }
        $key.SetValue('Path', ($kept -join ';'), [Microsoft.Win32.RegistryValueKind]::ExpandString)
        $key.Close()
        Send-EnvironmentChange
        Ok "removed $Dir from your user PATH"
    } catch {
        Warn "could not update the user PATH: $($_.Exception.Message)"
        Todo "remove $Dir from your PATH yourself (Settings > System > About > Advanced system settings > Environment Variables)"
    }
}

# The PATH a process started by the Scheduled Task gets: the machine PATH,
# then the user PATH, both read from the registry and expanded. This
# process's own PATH may be older (a shell started before the change) or
# changed by hand. Falls back to it when the registry cannot be read.
function Get-DaemonPathDirs {
    $dirs = @()
    try {
        $m = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SYSTEM\CurrentControlSet\Control\Session Manager\Environment')
        $u = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment')
        foreach ($k in @($m, $u)) {
            if ($null -eq $k) { continue }
            $raw = [string]$k.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
            $k.Close()
            $dirs += @(($raw -split ';') | Where-Object { $_ } | ForEach-Object { [Environment]::ExpandEnvironmentVariables($_) })
        }
    } catch {
        Vlog "registry PATH unreadable ($($_.Exception.Message)); using this process's PATH"
        $dirs = @()
    }
    if ($dirs.Count -eq 0) { $dirs = @(($env:Path -split [System.IO.Path]::PathSeparator) | Where-Object { $_ }) }
    return , $dirs
}

# The runtimes folders the daemon at $Exe searches, in its order:
# <exe dir>\runtimes\* then <exe dir>\..\runtimes\*, existing ones only
# (bundled_runtime_dirs in proc.rs).
function Get-RuntimeDirsFor([string]$Exe) {
    $dirs = @()
    if (-not $Exe) { return , $dirs }
    $bin = Split-Path -Parent $Exe
    $bases = @(Join-Path $bin 'runtimes')
    $res = Split-Path -Parent $bin
    if ($res) { $bases += (Join-Path $res 'runtimes') }
    foreach ($b in $bases) {
        foreach ($sub in @('node', 'uv', 'message-mcp')) {
            $d = Join-Path $b $sub
            if (Test-Path -LiteralPath $d -PathType Container) { $dirs += $d }
        }
    }
    return , $dirs
}

# The message-mcp folder for the daemon at $Exe: <exe dir>\runtimes\
# message-mcp, or for the desktop app's layout (resources\bin\sealgate-
# stdiod.exe) resources\runtimes\message-mcp, beside the Node it bundles.
# Both are folders that daemon searches.
function Get-McpDirFor([string]$Exe) {
    $bin = Split-Path -Parent $Exe
    if ($Exe -match '(?i)[\\/]resources[\\/]bin[\\/]sealgate-stdiod(\.exe)?$') {
        return (Join-Path (Split-Path -Parent $bin) 'runtimes\message-mcp')
    }
    return (Join-Path $bin 'runtimes\message-mcp')
}

# The daemon exe message-mcp goes beside. For install ($Registering), the one
# 'sealgate-stdiod install' is about to register (the one on PATH); otherwise
# the one the Scheduled Task runs. Falls back to this script's own location.
function Get-McpHostExe([switch]$Registering) {
    $exe = ''
    if ($Registering) {
        $cmd = Get-Command 'sealgate-stdiod' -ErrorAction SilentlyContinue
        if ($cmd) { $exe = [string]$cmd.Source }
    }
    if (-not $exe) { $exe = Get-StdiodActiveExe }
    if (-not $exe) { $exe = $script:STDIOD_EXE }
    return $exe
}

function Set-McpPaths([string]$Exe) {
    $script:MCP_HOST_EXE = $Exe
    $script:MCP_DIR = Get-McpDirFor $Exe
    $script:MCP_EXE = Join-Path $script:MCP_DIR 'message-mcp.exe'
    $script:MCP_VERSION_FILE = Join-Path $script:MCP_DIR 'VERSION'
}
$script:MCP_HOST_EXE = $script:STDIOD_EXE

# Where the bare command resolves on $Dirs, the way the daemon resolves it
# (first folder wins, PATHEXT order within a folder); '' when nowhere.
function Find-McpOnPath([string[]]$Dirs) {
    $exts = @(if ($env:PATHEXT) { $env:PATHEXT -split ';' } else { '.COM', '.EXE', '.BAT', '.CMD' }) | Where-Object { $_ }
    foreach ($d in $Dirs) {
        foreach ($e in $exts) {
            $f = Join-Path $d "$($script:MCP_COMMAND)$($e.ToLowerInvariant())"
            if (Test-Path -LiteralPath $f -PathType Leaf) { return $f }
        }
    }
    return ''
}

# The folders the daemon searches for a child command, in its order: the
# PATH its task starts with (machine, then user), then its runtimes folders
# appended (augmented_path in proc.rs: PATH wins).
function Get-DaemonSearchDirs {
    # Both return their list as one object (`, $dirs`): assign them before
    # joining, since @(...) around the call would nest each list whole, and
    # [string[]] then turns a nested list into one space-joined "folder".
    $path = Get-DaemonPathDirs
    $runtimes = Get-RuntimeDirsFor $script:MCP_HOST_EXE
    return , [string[]](@($path) + @($runtimes))
}

# One line on what 'message-mcp' runs for the daemon. $false when it is not
# this script's exe (missing, or shadowed by another one on PATH).
function Show-McpResolution {
    $hit = Find-McpOnPath (Get-DaemonSearchDirs)
    if ($hit -and ($hit -ieq $script:MCP_EXE)) { Ok "'$($script:MCP_COMMAND)' resolves to $hit for the daemon"; return $true }
    if ($hit) {
        Warn "'$($script:MCP_COMMAND)' resolves to $hit, which the daemon finds before $($script:MCP_EXE) (PATH comes before its runtimes folder), so it runs that one"
        Todo "remove or rename $hit, then restart the daemon: sealgate-stdiod restart"
        return $false
    }
    Warn "'$($script:MCP_COMMAND)' is not where the daemon looks ($($script:MCP_DIR))"
    Todo "run: $($script:RERUN) install"
    return $false
}

# $false, with the fix printed, when the daemon predates the runtimes\
# message-mcp folder (MIN_STDIOD_VERSION) and so cannot find the command.
function Test-StdiodFindsMcp {
    $installed = Get-StdiodInstalledVersion
    if (-not $installed) { return $true }
    if ((Compare-StdiodVersion $installed $script:MIN_STDIOD_VERSION) -ge 0) { return $true }
    Warn "sealgate-stdiod $installed does not look in runtimes\message-mcp yet (needs $($script:MIN_STDIOD_VERSION) or newer), so the daemon cannot start message-mcp"
    $owner = Get-StdiodOwner
    if (Test-StdiodUpdatable $owner) { Todo "update it once $($script:MIN_STDIOD_VERSION) is released: $($script:RERUN) update" }
    else { Todo (Get-StdiodUpdateHint $owner) }
    return $false
}

# An earlier, unreleased version of this script put message-mcp in its own
# folder and added that folder to the user PATH. Remove both.
function Remove-OldMcpLayout {
    if (Test-UserPathHas $script:OLD_MCP_DIR) { Remove-UserPath $script:OLD_MCP_DIR }
    if (-not (Test-Path $script:OLD_MCP_DIR)) { return }
    if ($script:DRY_RUN) { Info "would remove $($script:OLD_MCP_DIR) (used by an earlier version of this script)"; return }
    try { Remove-Item -Path $script:OLD_MCP_DIR -Recurse -Force -ErrorAction Stop; Ok "removed $($script:OLD_MCP_DIR) (used by an earlier version of this script)" }
    catch { Warn "could not remove $($script:OLD_MCP_DIR): $($_.Exception.Message)"; Todo "delete it once message-mcp is no longer running: $($script:OLD_MCP_DIR)" }
}

# Tell Explorer the environment changed so shells started from the Start menu
# see the new PATH without a sign-out. Best effort.
function Send-EnvironmentChange {
    try {
        if (-not ('SealGate.Installer.Native' -as [type])) {
            Add-Type -Namespace SealGate.Installer -Name Native -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("user32.dll", SetLastError = true, CharSet = System.Runtime.InteropServices.CharSet.Auto)]
public static extern System.IntPtr SendMessageTimeout(System.IntPtr hWnd, uint Msg, System.UIntPtr wParam, string lParam, uint fuFlags, uint uTimeout, out System.UIntPtr lpdwResult);
'@
        }
        $result = [System.UIntPtr]::Zero
        [void][SealGate.Installer.Native]::SendMessageTimeout([System.IntPtr]0xFFFF, 0x001A, [System.UIntPtr]::Zero, 'Environment', 2, 5000, [ref]$result)
    } catch {
        Vlog "WM_SETTINGCHANGE broadcast skipped: $($_.Exception.Message)"
    }
}

# ---------------------------------------------------------------------------
# sealgate-stdiod binary: download the prebuilt release exe
# ---------------------------------------------------------------------------
# The desktop app's release workflow (.github/workflows/desktop-release.yml)
# publishes sealgate-stdiod-windows-<arch>.exe plus SHA256SUMS-windows-<arch>
# onto the app's own v<version> release. The daemon version follows the app
# version, so the newest app release IS the newest daemon.

function Get-StdiodReleaseAsset {
    $arch = Get-Arch
    if (-not $arch) { return $null }
    return @{ Asset = "sealgate-stdiod-windows-$arch.exe"; Sums = "SHA256SUMS-windows-$arch" }
}

# Sort key for a tag: its numbers as a padded string, so v0.6.4-beta.10 sorts
# after v0.6.4-beta.9.
function Get-TagSortKey([string]$Tag) {
    $nums = [regex]::Matches($Tag, '\d+') | ForEach-Object { $_.Value.PadLeft(8, '0') }
    return ($nums -join '.')
}

# Newest app release tag for the requested channel; '' when none is found.
# Stable and demo (-beta) are separate lineages: --stdiod-prerelease picks the
# newest BETA, never "the newest release of any kind".
function Get-LatestStdiodTag {
    $repo = $script:STDIOD_REPO
    try {
        if ($script:STDIOD_PRERELEASE) {
            $rels = Invoke-RestMethod -Uri "https://api.github.com/repos/$repo/releases?per_page=100" -UseBasicParsing -TimeoutSec 15
            $tags = @($rels | ForEach-Object { [string]$_.tag_name } | Where-Object { $_ -match '^v[0-9]+\.[0-9]+\.[0-9]+-beta\.[0-9]+$' })
            if ($tags.Count -gt 0) {
                return ($tags | Sort-Object { Get-TagSortKey $_ } | Select-Object -Last 1)
            }
        } else {
            $rel = Invoke-RestMethod -Uri "https://api.github.com/repos/$repo/releases/latest" -UseBasicParsing -TimeoutSec 15
            if ($rel.tag_name) { return [string]$rel.tag_name }
        }
    } catch {
        Vlog "GitHub API unreachable: $($_.Exception.Message)"
    }
    # Fallback without the API (proxy, unauthenticated rate limit): the
    # /releases/latest page redirects to /releases/tag/<tag>. Only the stable
    # channel has such a pointer.
    if (-not $script:STDIOD_PRERELEASE) {
        try {
            $req = [System.Net.HttpWebRequest]::Create("https://github.com/$repo/releases/latest")
            $req.AllowAutoRedirect = $false
            $req.Timeout = 15000
            $resp = $req.GetResponse()
            $loc = [string]$resp.Headers['Location']
            $resp.Close()
            if ($loc -match '/releases/tag/(v[0-9]+\.[0-9]+\.[0-9]+)$') { return $matches[1] }
        } catch {
            Vlog "release redirect probe failed: $($_.Exception.Message)"
        }
    }
    return ''
}

# Download + verify + install the prebuilt exe. $false on any recoverable
# miss; a checksum MISMATCH dies on the spot.
function Install-StdiodPrebuilt {
    $pair = Get-StdiodReleaseAsset
    if ($null -eq $pair) { Info "no prebuilt sealgate-stdiod for this architecture ($env:PROCESSOR_ARCHITECTURE)"; return $false }
    $asset = $pair.Asset
    $sums = $pair.Sums
    Resolve-StdiodTargetTag
    $tag = $script:STDIOD_TARGET_TAG
    if (-not $tag) { Warn "no $(Get-StdiodChannelName) release found on $($script:STDIOD_REPO) (or the GitHub API is unreachable)"; return $false }
    $base = "https://github.com/$($script:STDIOD_REPO)/releases/download/$tag"
    Step "downloading prebuilt sealgate-stdiod ($tag)"
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("install-messages-stdiod-" + [System.IO.Path]::GetRandomFileName())
    New-Item -ItemType Directory -Path $tmp -Force | Out-Null
    try {
        $exe = Join-Path $tmp $asset
        if (-not (Get-File "$base/$asset" $exe)) { Warn "release $tag has no asset '$asset' (or the download failed)"; return $false }
        $listing = ''
        try { $listing = Get-Text "$base/$sums" 60 } catch {}
        if (-not $listing) { Warn "release $tag has no checksums file '$sums'; refusing the unverified binary"; return $false }
        $want = Find-ChecksumFor $listing $asset
        $got = Get-Sha256 $exe
        if (-not $want -or $want -ne $got) {
            $shown = if ($want) { $want } else { '<absent>' }
            Die "checksum mismatch for $asset from $tag (expected $shown, got $got)" 'the release assets may be corrupt or tampered with; retry, or pin another release with --stdiod-tag <tag>'
        }
        # Drop the mark-of-the-web so SmartScreen does not block a verified exe.
        Unblock-File -Path $exe -ErrorAction SilentlyContinue
        $null = Invoke-Native $exe @('--version')
        if ($script:LastRc -ne 0) { Warn "downloaded $asset does not run on this machine ('--version' failed)"; return $false }
        New-Item -ItemType Directory -Path $script:INSTALL_DIR -Force | Out-Null
        Remove-StaleStdiodExes
        # Never leave INSTALL_DIR without a working exe. Copy the verified exe
        # in under a temporary name first (%TEMP% can be another volume, where
        # a move is a copy that can fail halfway). Then rename the old exe
        # aside and the new one into place: both are renames in one folder.
        # Renaming works even while the daemon runs the old exe (deleting or
        # overwriting it does not). The process keeps running from the renamed
        # file, and a restart moves it onto the new one. If the second rename
        # fails, the old exe is renamed back.
        $rand = [System.IO.Path]::GetRandomFileName()
        $staged = Join-Path $script:INSTALL_DIR "sealgate-stdiod.exe.new-$rand"
        try { Copy-Item -Path $exe -Destination $staged -Force -ErrorAction Stop } catch {
            Remove-Item $staged -Force -ErrorAction SilentlyContinue
            Warn "could not put the new sealgate-stdiod in $($script:INSTALL_DIR): $($_.Exception.Message)"
            return $false
        }
        $aside = ''
        if (Test-Path $script:STDIOD_EXE) {
            $aside = Join-Path $script:INSTALL_DIR "sealgate-stdiod.exe.old-$rand"
            try { Rename-Item -Path $script:STDIOD_EXE -NewName (Split-Path -Leaf $aside) -Force -ErrorAction Stop } catch {
                Remove-Item $staged -Force -ErrorAction SilentlyContinue
                Die "cannot replace $($script:STDIOD_EXE): $($_.Exception.Message)" "stop the daemon first ('sealgate-stdiod uninstall'), then re-run: $($script:RERUN) install"
            }
        }
        try { Rename-Item -Path $staged -NewName (Split-Path -Leaf $script:STDIOD_EXE) -Force -ErrorAction Stop } catch {
            $why = $_.Exception.Message
            if ($aside) { try { Rename-Item -Path $aside -NewName (Split-Path -Leaf $script:STDIOD_EXE) -Force -ErrorAction Stop } catch { Warn "could not restore the old exe from $aside" } }
            Remove-Item $staged -Force -ErrorAction SilentlyContinue
            Warn "could not move the new sealgate-stdiod into place: $why"
            return $false
        }
        # Gone now unless the daemon still runs it; Remove-StaleStdiodExes
        # retries on the next run.
        if ($aside) { Remove-Item $aside -Force -ErrorAction SilentlyContinue }
    } finally {
        Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
    Add-UserPath $script:INSTALL_DIR
    Ok "installed prebuilt sealgate-stdiod $tag -> $($script:STDIOD_EXE) (sha256 verified)"
    Write-InstallReceipt $tag
    return $true
}

# ---------------------------------------------------------------------------
# Updates (same model as install-beeper.sh and install-messages.sh)
# ---------------------------------------------------------------------------
# The app, sealgate-stdiod and sealgate-detectord ship as ONE version. An
# update moves the daemon to the newest release on this device's channel when
# that release is NEWER, never to an older one; a daemon at or ahead of it is
# current.
#
# Owners: 'oneliner' is the exe this script (or 'sealgate-stdiod update') put
# in INSTALL_DIR. 'installer' is the exe the Windows setup program put in the
# same folder (its receipt says so). Both are a plain exe in that folder, so
# this script updates either one and its receipt then records that it did.
# 'desktop' is the copy inside the SealGate desktop app: it ships at the app's
# version and the app's own update replaces it, so it is left alone. 'other'
# is anything else, also left alone.
$script:STDIOD_TARGET_TAG = ''
$script:STDIOD_TARGET_RESOLVED = $false
$script:STDIOD_UPGRADED = $false

function Get-StdiodChannelName { if ($script:STDIOD_PRERELEASE) { return 'demo (-beta)' } else { return 'stable' } }

# The pinned --stdiod-tag, else the newest release on the channel; resolved
# once per run so the check and the download agree.
function Resolve-StdiodTargetTag {
    if ($script:STDIOD_TARGET_RESOLVED) { return }
    $script:STDIOD_TARGET_TAG = if ($script:STDIOD_TAG) { $script:STDIOD_TAG } else { Get-LatestStdiodTag }
    $script:STDIOD_TARGET_RESOLVED = $true
}

# 'sealgate-stdiod 0.6.23' -> '0.6.23'. Pre-stamp builds report 0.0.1, which
# never matches a release, so they count as outdated. Asks the exe that
# actually runs (Get-StdiodActiveExe), the same one Get-StdiodOwner judges,
# not whichever copy happens to be first on PATH.
function Get-StdiodInstalledVersion {
    $exe = Get-StdiodActiveExe
    if (-not $exe) { return '' }
    $out = Invoke-Native $exe @('--version')
    if ($script:LastRc -ne 0 -or -not $out) { return '' }
    return (($out -split "`n")[0].Trim() -split '\s+')[-1]
}

function Get-TagVersion([string]$Tag) { return ($Tag -replace '^v', '') }

# -1, 0 or 1 in SemVer order (same rules as version_cmp in install-beeper.sh):
# X.Y.Z numerically, a release above its own prereleases, prerelease parts
# numerically where numeric. A non-version sorts below every version.
function Compare-StdiodVersion([string]$A, [string]$B) {
    $re = '^(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.]+))?$'
    # Build metadata (+...) never takes part in the order (SemVer).
    $ma = [regex]::Match(($A -replace '^v', '' -replace '\+.*$', ''), $re)
    $mb = [regex]::Match(($B -replace '^v', '' -replace '\+.*$', ''), $re)
    if (-not $ma.Success -or -not $mb.Success) { return ([int]$ma.Success - [int]$mb.Success) }
    for ($i = 1; $i -le 3; $i++) {
        $x = [long]$ma.Groups[$i].Value; $y = [long]$mb.Groups[$i].Value
        if ($x -ne $y) { if ($x -gt $y) { return 1 } else { return -1 } }
    }
    $pa = $ma.Groups[4].Value; $pb = $mb.Groups[4].Value
    if ($pa -eq $pb) { return 0 }
    if (-not $pa) { return 1 }
    if (-not $pb) { return -1 }
    $ia = $pa.Split('.'); $ib = $pb.Split('.')
    for ($i = 0; $i -lt [Math]::Min($ia.Count, $ib.Count); $i++) {
        $x = $ia[$i]; $y = $ib[$i]
        if ($x -match '^\d+$' -and $y -match '^\d+$') {
            if ([long]$x -ne [long]$y) { if ([long]$x -gt [long]$y) { return 1 } else { return -1 } }
        } elseif ($x -cne $y) {
            if ([string]::CompareOrdinal($x, $y) -gt 0) { return 1 } else { return -1 }
        }
    }
    if ($ia.Count -eq $ib.Count) { return 0 }
    if ($ia.Count -gt $ib.Count) { return 1 } else { return -1 }
}

# True only when release $Want is newer than $Installed. Equal or older is
# current: this script never downgrades (a deliberate downgrade is
# 'sealgate-stdiod update --tag <tag> --allow-downgrade').
function Test-StdiodNewer([string]$Installed, [string]$Want) { return ((Compare-StdiodVersion $Want $Installed) -eq 1) }

function Get-StdiodCurrentLine([string]$Installed, [string]$Want) {
    if ($Installed -eq $Want) { return "sealgate-stdiod $Installed is current" }
    return "sealgate-stdiod $Installed is newer than the newest $(Get-StdiodChannelName) release ($Want); left as is"
}

# The exe the per-user Scheduled Task runs ('SealGate stdiod <SID>'), or ''.
# The task lives in the machine-wide root folder, named per user by SID (see
# platform/windows.rs, task_name), so look up this user's name exactly rather
# than by wildcard, which could match another account's task.
function Get-StdiodSupervisedExe {
    $names = @('SealGate stdiod')
    try { $names = @("SealGate stdiod $([System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value)") + $names } catch {}
    foreach ($n in $names) {
        try {
            $t = Get-ScheduledTask -TaskName $n -ErrorAction Stop | Select-Object -First 1
            if ($t) { return [string]($t.Actions | Select-Object -First 1).Execute }
        } catch {
            Vlog "no Scheduled Task '$n': $($_.Exception.Message)"
        }
    }
    return ''
}

# The daemon exe that matters: the one the Scheduled Task runs when there is
# a task (even one whose file is gone: that task is still in charge), else the
# first on PATH, else ''. Owner and version both come from this exe, so another
# copy earlier on PATH cannot hide an outdated daemon.
function Get-StdiodActiveExe {
    $exe = (Get-StdiodSupervisedExe).Trim('"')
    if (-not $exe) {
        $cmd = Get-Command 'sealgate-stdiod' -ErrorAction SilentlyContinue
        if ($cmd) { $exe = [string]$cmd.Source }
    }
    return $exe
}

function Get-StdiodOwner {
    $exe = Get-StdiodActiveExe
    if (-not $exe) { return 'none' }
    if ($exe -ieq $script:STDIOD_EXE) {
        # Same folder for this script and the Windows setup program; the
        # receipt says which one put the exe there last.
        $receipt = $null
        try { $receipt = Get-Content -Raw (Join-Path (Get-StdiodRoot) 'install-receipt.json') -ErrorAction Stop | ConvertFrom-Json } catch {}
        if ($receipt -and ([string]$receipt.bin -ieq $exe)) {
            if ($receipt.source -eq 'windows-installer') { return 'installer' }
            if ($receipt.source -eq 'oneliner' -or $receipt.source -eq 'self-update') { return 'oneliner' }
        }
        # No receipt for this exe (missing, unreadable, or from a setup
        # program that wrote none): the setup program's uninstaller next to
        # the exe says it installed it.
        if (Get-ChildItem -Path (Split-Path -Parent $exe) -Filter 'unins*.exe' -ErrorAction SilentlyContinue | Select-Object -First 1) { return 'installer' }
        return 'oneliner'
    }
    if ($exe -match '(?i)\\resources\\bin\\sealgate-stdiod\.exe$') { return 'desktop' }
    return 'other'
}

function Get-StdiodUpdateHint([string]$Owner) {
    switch ($Owner) {
        'oneliner' { return "run: $($script:RERUN) update" }
        'desktop' { return 'update the SealGate desktop app (tray icon > Check for Updates); it ships the daemon at the same version' }
        'installer' { return "run: $($script:RERUN) update (or a newer SealGate setup program)" }
        default { return "it is not managed by this script ($(Get-StdiodActiveExe)); update it the way it was installed" }
    }
}

# Leftovers of earlier updates: old exes renamed aside while they were
# running (.old-*), and staged copies from a run that was cut off (.new-*).
# Deleting fails harmlessly for one that still runs; the next run gets it.
function Remove-StaleStdiodExes {
    Get-ChildItem -Path $script:INSTALL_DIR -Filter 'sealgate-stdiod.exe.*-*' -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^sealgate-stdiod\.exe\.(old|new)-' } |
        ForEach-Object { Remove-Item $_.FullName -Force -ErrorAction SilentlyContinue }
}

# How the daemon got here, next to its config; read by later runs and by the
# daemon (it reports the install source to the backend).
function Write-InstallReceipt([string]$Tag) {
    if ($script:DRY_RUN) { return }
    try {
        $dir = Get-StdiodRoot
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $obj = [ordered]@{
            source       = 'oneliner'
            tag          = $Tag
            version      = (Get-TagVersion $Tag)
            channel      = $(if ($Tag -match '-beta\.') { 'beta' } else { 'stable' })
            repo         = $script:STDIOD_REPO
            bin          = $script:STDIOD_EXE
            script_url   = $script:SCRIPT_URL
            installed_at = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        }
        # Plain ASCII on every PowerShell: anything else as a \uXXXX escape.
        # -Encoding ASCII alone would turn a profile folder like
        # C:\Users\Jos<e-acute> into '?', and 'bin' would no longer match the exe.
        $json = [regex]::Replace((ConvertTo-Json -InputObject $obj -Compress), '[^\x20-\x7e]', { param($m) '\u{0:x4}' -f [int][char]$m.Value })
        Set-Content -Path (Join-Path $dir 'install-receipt.json') -Value $json -Encoding ASCII
    } catch {
        Vlog "could not write the install receipt: $($_.Exception.Message)"
    }
}

# Called by Ensure-StdiodBin when a daemon is installed: brings the one this
# script may update ('oneliner', 'installer') to the target release; only
# reports on the others. A failed
# lookup keeps the installed daemon.
# The owners whose exe this script replaces (see "Owners" above).
function Test-StdiodUpdatable([string]$Owner) { return ($Owner -eq 'oneliner' -or $Owner -eq 'installer') }

function Ensure-StdiodCurrent {
    $owner = Get-StdiodOwner
    $installed = Get-StdiodInstalledVersion
    $shown = if ($installed) { $installed } else { '?' }
    if (-not (Test-StdiodUpdatable $owner)) { Ok "sealgate-stdiod $shown ($owner install; this script leaves it as is)"; return }
    Resolve-StdiodTargetTag
    if (-not $script:STDIOD_TARGET_TAG) { Warn "could not look up the newest $(Get-StdiodChannelName) release; keeping sealgate-stdiod $shown"; return }
    $want = Get-TagVersion $script:STDIOD_TARGET_TAG
    if (-not (Test-StdiodNewer $installed $want)) { Ok (Get-StdiodCurrentLine $installed $want); return }
    if ($script:DRY_RUN) { Info "would update sealgate-stdiod $shown -> $want"; return }
    Info "updating sealgate-stdiod $shown -> $want"
    if (-not (Install-StdiodPrebuilt)) {
        Die "could not update sealgate-stdiod to $($script:STDIOD_TARGET_TAG) (see the warnings above); $shown is still installed" "retry, or pin a release with --stdiod-tag <tag> (list them: $($script:RERUN) tags)"
    }
    $script:STDIOD_UPGRADED = $true
}

# Restart the Scheduled Task onto a freshly swapped exe. $false when there is
# no task yet.
function Restart-StdiodIfSupervised {
    $null = Invoke-Native 'sealgate-stdiod' @('status')
    if ($script:LastRc -eq 4) { Info "no Scheduled Task yet; 'install' registers one"; return $false }
    if (-not $script:DRY_RUN) { Remove-Item (Get-StdiodStatePath) -Force -ErrorAction SilentlyContinue }
    $rc = Invoke-Live 'sealgate-stdiod' @('restart')
    if ($rc -ne 0) { Die 'sealgate-stdiod restart failed' 'check: sealgate-stdiod logs --follow' }
    Ok 'daemon restarted'
    return $true
}

function Ensure-StdiodBin {
    if (Test-Command 'sealgate-stdiod') { Ensure-StdiodCurrent; return }
    if ($script:DRY_RUN) {
        Info "dep 'sealgate-stdiod' missing; would download the prebuilt release exe into $($script:INSTALL_DIR)"
        return
    }
    $fix = 're-run with --install-deps'
    if (-not $script:INSTALL_DEPS -and -not $script:INTERACTIVE) { Die "'sealgate-stdiod' is not installed" $fix }
    if (-not (Confirm-Action 'sealgate-stdiod is missing. Download the prebuilt release exe now?')) { Die "declined; 'sealgate-stdiod' not installed" $fix }
    if (Install-StdiodPrebuilt) { return }
    Die 'could not install a prebuilt sealgate-stdiod (see the warnings above)' "check https://github.com/$($script:STDIOD_REPO)/releases for an asset matching windows-$(Get-Arch), or pin one with --stdiod-tag <tag>"
}

function Ensure-Deps {
    Step 'Checking prerequisites'
    Require-SupportedPlatform
    Ensure-StdiodBin
    # Beside the daemon exe that 'sealgate-stdiod install' registers next,
    # which may be the one just installed.
    Set-McpPaths (Get-McpHostExe -Registering)
    Remove-OldMcpLayout
    Ensure-MessageMcp
    if (-not $script:DRY_RUN) { $null = Test-StdiodFindsMcp }
    if ($script:DRY_RUN) { Info 'deps: preview only (nothing was installed)' } else { Ok 'sealgate-stdiod and message-mcp present' }
}

# ---------------------------------------------------------------------------
# message-mcp: download the release zip into a fixed folder
# ---------------------------------------------------------------------------
# message-mcp's release workflow publishes message-mcp-windows-amd64.zip (the
# exe at the zip root) and checksums.txt ('<sha256>  <asset>' lines) on each
# v<version> release. The exe always lands at MCP_EXE, so the command the
# server was registered with stays valid across updates, and a VERSION file
# beside it records what is installed.
$script:MCP_TARGET_TAG = ''
$script:MCP_TARGET_RESOLVED = $false
$script:MCP_NO_RELEASE = $false
$script:MCP_UPGRADED = $false
$script:MCP_ARCH_NOTED = $false

# Only amd64 is built for Windows. An ARM64 PC runs it under emulation.
function Get-MessageMcpAsset {
    $arch = Get-Arch
    if ($arch -eq 'arm64' -and -not $script:MCP_ARCH_NOTED) {
        Info 'message-mcp has no ARM64 Windows build; using the amd64 one, which runs under emulation'
        $script:MCP_ARCH_NOTED = $true
    }
    if ($arch -eq 'x64' -or $arch -eq 'arm64') { return 'message-mcp-windows-amd64.zip' }
    return ''
}

# v1.2.3 for 1.2.3 or v1.2.3; the release folders are named with the v.
function ConvertTo-McpTag([string]$Tag) {
    if ($Tag -match '^\d') { return "v$Tag" }
    return $Tag
}

function Get-MessageMcpBase([string]$Tag) {
    if ($script:MESSAGE_MCP_DOWNLOAD_BASE) { return "$($script:MESSAGE_MCP_DOWNLOAD_BASE)/$Tag" }
    return "https://github.com/$($script:MESSAGE_MCP_REPO)/releases/download/$Tag"
}

# Newest message-mcp release tag, or ''. Sets MCP_NO_RELEASE when GitHub
# answers that the repo has no release at all (a 404 on releases/latest, or
# the /releases/latest page sending to the release list), so the caller can
# say that instead of blaming the network.
function Get-LatestMessageMcpTag {
    $repo = $script:MESSAGE_MCP_REPO
    try {
        $rel = Invoke-RestMethod -Uri "https://api.github.com/repos/$repo/releases/latest" -UseBasicParsing -TimeoutSec 15
        if ($rel.tag_name) { return [string]$rel.tag_name }
    } catch {
        $status = 0
        try { $status = [int]$_.Exception.Response.StatusCode } catch {}
        if ($status -eq 404) { $script:MCP_NO_RELEASE = $true; return '' }
        Vlog "GitHub API unreachable: $($_.Exception.Message)"
    }
    # Without the API (proxy, rate limit): /releases/latest redirects to
    # /releases/tag/<tag>, or to /releases when there is none.
    try {
        $req = [System.Net.HttpWebRequest]::Create("https://github.com/$repo/releases/latest")
        $req.AllowAutoRedirect = $false
        $req.Timeout = 15000
        $resp = $req.GetResponse()
        $loc = [string]$resp.Headers['Location']
        $resp.Close()
        if ($loc -match '/releases/tag/(v[0-9][^/?#]*)$') { return $matches[1] }
        if ($loc -match '/releases/?$') { $script:MCP_NO_RELEASE = $true }
    } catch {
        Vlog "message-mcp release redirect probe failed: $($_.Exception.Message)"
    }
    return ''
}

# The pinned --mcp-tag, else the newest release; resolved once per run so the
# check and the download agree.
function Resolve-McpTargetTag {
    if ($script:MCP_TARGET_RESOLVED) { return }
    $script:MCP_TARGET_TAG = if ($script:MESSAGE_MCP_TAG) { ConvertTo-McpTag $script:MESSAGE_MCP_TAG } else { Get-LatestMessageMcpTag }
    $script:MCP_TARGET_RESOLVED = $true
}

# Why no target tag was found, for a Die line.
function Get-McpNoTagReason {
    if ($script:MCP_NO_RELEASE) { return "message-mcp has no release yet (https://github.com/$($script:MESSAGE_MCP_REPO)/releases)" }
    return "could not look up the newest message-mcp release on $($script:MESSAGE_MCP_REPO) (GitHub unreachable?)"
}

# Installed version ('0.3.0'), or '' when message-mcp is not installed. Read
# from the VERSION file; an exe without one is asked directly
# ('message-mcp 0.3.0' on the first line of --version).
function Get-MessageMcpInstalledVersion {
    if (-not (Test-Path $script:MCP_EXE)) { return '' }
    if (Test-Path $script:MCP_VERSION_FILE) {
        $v = ''
        try { $v = ([string](Get-Content -Path $script:MCP_VERSION_FILE -Raw -ErrorAction Stop)).Trim() } catch {}
        if ($v) { return ($v -replace '^v', '') }
    }
    $out = Invoke-Native $script:MCP_EXE @('--version')
    if ($script:LastRc -ne 0 -or -not $out) { return '' }
    $first = (($out -split "`n")[0].Trim() -split '\s+')
    if ($first.Count -ge 2) { return ($first[1] -replace '^v', '') }
    return ''
}

# Leftovers of earlier updates, as for the daemon exe: an old exe renamed
# aside while the daemon ran it, or a staged copy from a run cut off.
function Remove-StaleMcpExes {
    Get-ChildItem -Path $script:MCP_DIR -Filter 'message-mcp.exe.*-*' -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^message-mcp\.exe\.(old|new)-' } |
        ForEach-Object { Remove-Item $_.FullName -Force -ErrorAction SilentlyContinue }
}

# Download + verify + install message-mcp at MCP_TARGET_TAG. $false on any
# recoverable miss; a checksum MISMATCH dies on the spot.
function Install-MessageMcp {
    $asset = Get-MessageMcpAsset
    if (-not $asset) { Warn "no message-mcp build for this architecture ($env:PROCESSOR_ARCHITECTURE)"; return $false }
    Resolve-McpTargetTag
    $tag = $script:MCP_TARGET_TAG
    if (-not $tag) { Warn (Get-McpNoTagReason); return $false }
    $base = Get-MessageMcpBase $tag
    Step "downloading message-mcp ($tag)"
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("install-messages-mcp-" + [System.IO.Path]::GetRandomFileName())
    New-Item -ItemType Directory -Path $tmp -Force | Out-Null
    try {
        $zip = Join-Path $tmp $asset
        if (-not (Get-File "$base/$asset" $zip)) { Warn "release $tag has no asset '$asset' (or the download failed)"; return $false }
        $listing = ''
        try { $listing = Get-Text "$base/checksums.txt" 60 } catch {}
        if (-not $listing) { Warn "release $tag has no checksums.txt; refusing the unverified download"; return $false }
        $want = Find-ChecksumFor $listing $asset
        $got = Get-Sha256 $zip
        if (-not $want -or $want -ne $got) {
            $shown = if ($want) { $want } else { '<absent>' }
            Die "checksum mismatch for $asset from message-mcp $tag (expected $shown, got $got)" 'the release assets may be corrupt or tampered with; retry, or pin another release with --mcp-tag <tag>'
        }
        $extract = Join-Path $tmp 'x'
        try { Expand-Archive -Path $zip -DestinationPath $extract -Force } catch { Warn "could not unpack ${asset}: $($_.Exception.Message)"; return $false }
        $exe = Join-Path $extract 'message-mcp.exe'
        if (-not (Test-Path $exe)) { Warn "unexpected zip layout: message-mcp.exe is not at the root of $asset"; return $false }
        # Drop the mark-of-the-web so SmartScreen does not block a verified exe.
        Unblock-File -Path $exe -ErrorAction SilentlyContinue
        $null = Invoke-Native $exe @('--version')
        if ($script:LastRc -ne 0) { Warn "downloaded message-mcp.exe does not run on this machine ('--version' failed)"; return $false }
        New-Item -ItemType Directory -Path $script:MCP_DIR -Force | Out-Null
        Remove-StaleMcpExes
        # Same swap as the daemon exe (see Install-StdiodPrebuilt): copy in
        # under a temporary name, rename the old exe aside (works while the
        # daemon runs it), rename the new one into place, and put the old one
        # back if that fails. The folder never lacks a working exe.
        $rand = [System.IO.Path]::GetRandomFileName()
        $staged = Join-Path $script:MCP_DIR "message-mcp.exe.new-$rand"
        try { Copy-Item -Path $exe -Destination $staged -Force -ErrorAction Stop } catch {
            Remove-Item $staged -Force -ErrorAction SilentlyContinue
            Warn "could not put the new message-mcp in $($script:MCP_DIR): $($_.Exception.Message)"
            return $false
        }
        $aside = ''
        if (Test-Path $script:MCP_EXE) {
            $aside = Join-Path $script:MCP_DIR "message-mcp.exe.old-$rand"
            try { Rename-Item -Path $script:MCP_EXE -NewName (Split-Path -Leaf $aside) -Force -ErrorAction Stop } catch {
                Remove-Item $staged -Force -ErrorAction SilentlyContinue
                Die "cannot replace $($script:MCP_EXE): $($_.Exception.Message)" "stop the daemon first ('sealgate-stdiod uninstall'), then re-run: $($script:RERUN) install"
            }
        }
        try { Rename-Item -Path $staged -NewName (Split-Path -Leaf $script:MCP_EXE) -Force -ErrorAction Stop } catch {
            $why = $_.Exception.Message
            if ($aside) { try { Rename-Item -Path $aside -NewName (Split-Path -Leaf $script:MCP_EXE) -Force -ErrorAction Stop } catch { Warn "could not restore the old exe from $aside" } }
            Remove-Item $staged -Force -ErrorAction SilentlyContinue
            Warn "could not move the new message-mcp into place: $why"
            return $false
        }
        if ($aside) { Remove-Item $aside -Force -ErrorAction SilentlyContinue }
        Set-Content -Path $script:MCP_VERSION_FILE -Value (Get-TagVersion $tag) -Encoding ASCII
    } finally {
        Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
    Ok "installed message-mcp $tag -> $($script:MCP_EXE) (sha256 verified)"
    return $true
}

function Get-McpCurrentLine([string]$Installed, [string]$Want) {
    if ($Installed -eq $Want) { return "message-mcp $Installed is current" }
    return "message-mcp $Installed is newer than the newest release ($Want); left as is"
}

# Install message-mcp when missing (behind the deps consent gate), or bring
# an installed one up to the target release; never downgrades. The daemon
# reads its runtimes folders at each spawn, so a new folder needs no restart.
function Ensure-MessageMcp {
    if ($script:MCP_HOST_EXE -match '(?i)[\\/]resources[\\/]bin[\\/]sealgate-stdiod(\.exe)?$') {
        Info "message-mcp goes in the SealGate desktop app's runtimes folder ($($script:MCP_DIR)), where its daemon looks; an app update may replace that folder, so re-run install after one"
    }
    $hit = Find-McpOnPath (Get-DaemonPathDirs)
    if ($hit) {
        Warn "another '$($script:MCP_COMMAND)' is on PATH ($hit); the daemon finds it before $($script:MCP_EXE)"
        Todo "remove or rename $hit, then re-run: $($script:RERUN) install"
    }
    Ensure-MessageMcpExe
}

function Ensure-MessageMcpExe {
    $installed = Get-MessageMcpInstalledVersion
    if ($installed) {
        Resolve-McpTargetTag
        if (-not $script:MCP_TARGET_TAG) { Warn "$(Get-McpNoTagReason); keeping message-mcp $installed"; return }
        $want = Get-TagVersion $script:MCP_TARGET_TAG
        if (-not (Test-StdiodNewer $installed $want)) { Ok (Get-McpCurrentLine $installed $want); return }
        if ($script:DRY_RUN) { Info "would update message-mcp $installed -> $want"; return }
        Info "updating message-mcp $installed -> $want"
        if (-not (Install-MessageMcp)) {
            Die "could not update message-mcp to $($script:MCP_TARGET_TAG) (see the warnings above); $installed is still installed" "retry, or pin a release with --mcp-tag <tag> (list them: $($script:RERUN) tags)"
        }
        $script:MCP_UPGRADED = $true
        return
    }
    $asset = Get-MessageMcpAsset
    if ($script:DRY_RUN) {
        Info "dep 'message-mcp' missing; would download $asset from the newest release (or --mcp-tag), check it against checksums.txt and unpack message-mcp.exe into $($script:MCP_DIR)"
        return
    }
    $fix = 're-run with --install-deps'
    if (-not $script:INSTALL_DEPS -and -not $script:INTERACTIVE) { Die "'message-mcp' is not installed" $fix }
    if (-not (Confirm-Action "message-mcp is missing. Download the release build into $($script:MCP_DIR) now?")) { Die "declined; 'message-mcp' not installed" $fix }
    if (Install-MessageMcp) { return }
    if (-not $script:MCP_TARGET_TAG) { Die (Get-McpNoTagReason) "pin a release with --mcp-tag <tag> once one exists, or check connectivity to api.github.com" }
    Die 'could not install message-mcp (see the warnings above)' "check https://github.com/$($script:MESSAGE_MCP_REPO)/releases for $asset, or pin one with --mcp-tag <tag>"
}

# ---------------------------------------------------------------------------
# Shared: is SERVER_NAME already an approved server bound to this device?
# ---------------------------------------------------------------------------
function Test-ServerRegistered([string]$Name = $script:SERVER_NAME) {
    if (-not (Test-Command 'sealgate-stdiod')) { return $false }
    $json = Invoke-Native 'sealgate-stdiod' (@(Get-ProfileArgs) + @('server', 'list', '--json'))
    if ($script:LastRc -ne 0 -or -not $json) { return $false }
    try {
        $data = $json | ConvertFrom-Json
    } catch {
        return ($json -match ('"' + [regex]::Escape($Name) + '"'))
    }
    return (Test-JsonHasName $data $Name)
}

# Walk a parsed JSON tree for any object whose .name equals $Name.
function Test-JsonHasName($Node, [string]$Name) {
    if ($null -eq $Node) { return $false }
    if ($Node -is [System.Array]) {
        foreach ($item in $Node) { if (Test-JsonHasName $item $Name) { return $true } }
        return $false
    }
    if ($Node -is [System.Management.Automation.PSCustomObject]) {
        foreach ($prop in $Node.PSObject.Properties) {
            if ($prop.Name -eq 'name' -and "$($prop.Value)" -eq $Name) { return $true }
            if (Test-JsonHasName $prop.Value $Name) { return $true }
        }
    }
    return $false
}

# ---------------------------------------------------------------------------
# Step 2 + 3: authorize this device and supervise the daemon
# ---------------------------------------------------------------------------
# The config root: install records and the skill record, for every profile.
function Get-StdiodRoot { return (Join-Path $script:HOME_DIR '.config\sealgate-stdiod') }

# Set SG_PROFILE to the stdiod profile for SG_BACKEND: the one already signed
# in to it, or the fixed name for the backend (dashboard.sealgate.ai ->
# release, beeper.sealgate.ai -> beeper). stdiod owns that table. A daemon
# from before profiles cannot answer, and the script then uses the single
# sign-in in the config root as it always did.
$script:PROFILE_OK = $false
$script:SG_PROFILE_WANTED = $null
function Resolve-Profile {
    if ($script:PROFILE_OK) { return }
    # The profile asked for (baked, --sg-profile, SG_PROFILE), kept apart from
    # SG_PROFILE so a later call can still use it after a failed one.
    if ($null -eq $script:SG_PROFILE_WANTED) { $script:SG_PROFILE_WANTED = [string]$script:SG_PROFILE }
    if (-not (Test-Command 'sealgate-stdiod')) { return }
    # Ask stdiod even when the profile is known: any of its commands first
    # moves a sign-in an older version left in the config root into its
    # profile, so the checks that read the files below find it there. A
    # failure means a stdiod from before profiles: it has only the root
    # sign-in, and it rejects --profile. Not cached, so the binary this script
    # installs next is asked.
    $name = Invoke-Native 'sealgate-stdiod' @('profiles', '--name-for', $script:SG_BACKEND)
    if ($script:LastRc -eq 0 -and $name -match '^[a-z][a-z0-9-]*$') {
        $script:PROFILE_OK = $true
        $script:SG_PROFILE = if ($script:SG_PROFILE_WANTED) { $script:SG_PROFILE_WANTED } else { $name }
    } else {
        $script:SG_PROFILE = ''
    }
}

# '--profile <name>' for this script's profile, or nothing. Goes before the
# subcommand, where it cannot run into a subcommand's own arguments.
function Get-ProfileArgs {
    Resolve-Profile
    if ($script:SG_PROFILE) { return @('--profile', $script:SG_PROFILE) }
    return @()
}

# The folder of this script's sign-in: its profile, or the config root.
function Get-StdiodDir {
    Resolve-Profile
    if ($script:SG_PROFILE) { return (Join-Path (Get-StdiodRoot) "profiles\$($script:SG_PROFILE)") }
    return (Get-StdiodRoot)
}

function Get-StdiodConfigPath {
    if ($env:SEALGATE_STDIOD_CONFIG) { return $env:SEALGATE_STDIOD_CONFIG }
    return (Join-Path (Get-StdiodDir) 'config.toml')
}
function Get-StdiodStatePath {
    if ($env:SEALGATE_STDIOD_STATE) { return $env:SEALGATE_STDIOD_STATE }
    return (Join-Path (Get-StdiodDir) 'state.json')
}

function Test-StdiodLoggedIn {
    $f = Get-StdiodConfigPath
    return ((Test-Path $f) -and ((Get-Content -Path $f -Raw -ErrorAction SilentlyContinue) -match 'client_access_token'))
}

# Real state of the saved credential: absent | live | dead | unknown. 'dead'
# (a 401) is the one that used to be invisible and is repaired by --relogin;
# 'unknown' (backend unreachable) must not be mistaken for it.
function Get-StdiodCredentialState {
    if ($script:STDIOD_CRED_STATE) { return $script:STDIOD_CRED_STATE }
    if (-not (Test-StdiodLoggedIn)) {
        $script:STDIOD_CRED_STATE = 'absent'
    } elseif (-not (Test-Command 'sealgate-stdiod')) {
        $script:STDIOD_CRED_STATE = 'unknown'
    } else {
        $out = Invoke-Native 'sealgate-stdiod' (@(Get-ProfileArgs) + @('server', 'list', '--json'))
        if ($script:LastRc -eq 0) {
            $script:STDIOD_CRED_STATE = 'live'
        } elseif ($out -match '(?i)\b401\b|unauthorized|invalid[-_ ]?token|token (expired|revoked)') {
            $script:STDIOD_CRED_STATE = 'dead'
        } else {
            Vlog "credential check inconclusive: $(($out -split "`n") | Select-Object -Last 1)"
            $script:STDIOD_CRED_STATE = 'unknown'
        }
    }
    return $script:STDIOD_CRED_STATE
}

# Value of a top-level 'key = "value"' line in config.toml, or ''.
function Get-StdiodConfigValue([string]$Key) {
    $f = Get-StdiodConfigPath
    if (-not (Test-Path $f)) { return '' }
    foreach ($line in (Get-Content -Path $f -ErrorAction SilentlyContinue)) {
        if ($line -match "^\s*$Key\s*=\s*""?([^""]*)""?") { return $matches[1] }
    }
    return ''
}

# Before the profile is known (Resolve-Backend, at startup): the only profile
# when there is exactly one, else a sign-in still in the config root.
function Get-StdiodSavedBackend {
    if (-not $script:SG_PROFILE -and -not $env:SEALGATE_STDIOD_CONFIG) {
        $configs = @(Get-ChildItem -Path (Join-Path (Get-StdiodRoot) 'profiles\*\config.toml') -ErrorAction SilentlyContinue)
        $f = if ($configs.Count -eq 1) { $configs[0].FullName } else { Join-Path (Get-StdiodRoot) 'config.toml' }
        if (-not (Test-Path $f)) { return '' }
        foreach ($line in (Get-Content -Path $f -ErrorAction SilentlyContinue)) {
            if ($line -match '^\s*backend_url\s*=\s*"?([^"]*)"?') { return ($matches[1] -replace '/+$', '') }
        }
        return ''
    }
    return ((Get-StdiodConfigValue 'backend_url') -replace '/+$', '')
}

# With no explicit backend, follow the one this device is already authorized to.
function Resolve-Backend {
    if ($script:SG_BACKEND_SET) { return }
    $saved = Get-StdiodSavedBackend
    if ($saved -and $saved -ne $script:SG_BACKEND) {
        $script:SG_BACKEND = $saved
        Info "using the backend this device is authorized to: $($script:SG_BACKEND) (override with --sg-backend / --demo / --release)"
    }
}

# Match the daemon channel to the backend unless pinned (see the bash script).
function Resolve-StdiodChannel {
    if ($script:STDIOD_CHANNEL_SET) { return }
    if ($script:STDIOD_TAG) { return }
    if ($script:SG_BACKEND -match '//demo-|//[^/]*-demo\.') {
        $script:STDIOD_PRERELEASE = $true
        Vlog "demo backend ($($script:SG_BACKEND)): taking the daemon from the demo channel"
    }
}

# The device is signed in to one backend and this run asked for another. Says
# what asked, since the fix depends on it: a flag can be dropped, a script
# fetched from a dashboard cannot.
function Stop-BackendMismatch([string]$Saved) {
    $from = if ($script:SG_BACKEND_FROM) { $script:SG_BACKEND_FROM } else { '--sg-backend' }
    switch ($from) {
        'baked' {
            $asked = "this installer is for $($script:SG_BACKEND)"
            $keep = "use the general installer instead, which keeps ${Saved}: irm https://sealgate.ai/install-messages.ps1 | iex"
        }
        'SG_BACKEND' { $asked = "SG_BACKEND asked for $($script:SG_BACKEND)"; $keep = "remove `$env:SG_BACKEND to keep $Saved" }
        default { $asked = "$from asked for $($script:SG_BACKEND)"; $keep = "drop $from to keep $Saved" }
    }
    Die "this device is authorized to $Saved, but $asked" "re-run with --relogin to switch to $($script:SG_BACKEND): $($script:RERUN.TrimEnd()) install --relogin; or $keep"
}

function Ensure-StdiodAuth {
    Step 'SealGate device authorization (browser)'
    $loginArgs = @(Get-ProfileArgs) + @('login', '--backend', $script:SG_BACKEND)
    if ($script:NO_OPEN) { $loginArgs += '--no-open' }
    if ($script:NEW_DEVICE) { $loginArgs += '--new-device' }
    if ($script:DRY_RUN) { $null = Invoke-Live 'sealgate-stdiod' $loginArgs; return }
    $cred = 'skip'
    if (-not $script:RELOGIN) { $cred = Get-StdiodCredentialState }
    switch ($cred) {
        { $_ -in @('live', 'unknown') } {
            # Resolve-Backend already adopted the saved backend when no flag
            # named one, so a mismatch here is an explicit flag disagreeing
            # with the saved session: ambiguous, so stop.
            $saved = Get-StdiodSavedBackend
            if ($saved -and $saved -ne $script:SG_BACKEND) { Stop-BackendMismatch $saved }
            if ($cred -eq 'unknown') {
                Warn 'could not verify the saved credential (backend unreachable); using it as-is'
            } else {
                Ok "already authorized on this device (client credential in $(Get-StdiodConfigPath))"
            }
            return
        }
        'dead' {
            Warn "the saved credential is expired or revoked ($($script:SG_BACKEND) returned 401)"
            Info 're-running the browser device flow to replace it'
        }
    }
    Info 'a browser opens to approve this device; on a headless box pass --no-open and open the printed URL elsewhere'
    $rc = Invoke-Live 'sealgate-stdiod' $loginArgs
    if ($rc -ne 0) {
        Die 'sealgate-stdiod login failed' "check the backend ($($script:SG_BACKEND)) and complete the browser approval, then re-run: $($script:RERUN) install"
    }
    $script:STDIOD_CRED_STATE = ''
    Ok "device authorized to $($script:SG_BACKEND)"
}

# One top-level field of the daemon's state.json, or ''. connection_state is
# "connected", "needs_reauth", ...; last_error is where the backend's own
# explanation lands when a connect is refused (an org with stdio servers
# switched off says "Stdio servers are not enabled for your organisation.
# Contact your admin."), so a stalled connection can name its cause.
function Get-StdiodStateField([string]$Key) {
    $f = Get-StdiodStatePath
    if (-not (Test-Path $f)) { return '' }
    try {
        $st = (Get-Content -Path $f -Raw -ErrorAction SilentlyContinue) | ConvertFrom-Json
        return [string]$st.$Key
    } catch { return '' }
}

# The process name for a pid, or '' when nothing runs under it.
function Get-ProcessNameById([int]$Id) {
    $p = Get-Process -Id $Id -ErrorAction SilentlyContinue
    if ($p) { return [string]$p.ProcessName }
    return ''
}

# connection_state, read together with the pid from ONE read of state.json,
# and only when that pid is a running sealgate-stdiod. A daemon being stopped
# writes its state on the way out, "connected" included, after this script has
# deleted the file, so a restart could leave the OLD connection's verdict for
# the wait below to accept: the backend then saw the host offline and kept an
# auto-approvable request pending. A daemon that was not restarted is still
# running, so its state stands; a state with no pid (an older daemon) is taken
# as before. The name check guards against Windows reusing the pid.
function Get-StdiodLiveConnectionState {
    $f = Get-StdiodStatePath
    if (-not (Test-Path $f)) { return '' }
    try {
        $st = (Get-Content -Path $f -Raw -ErrorAction Stop) | ConvertFrom-Json
    } catch { return '' }
    $statePid = 0
    if ([int]::TryParse([string]$st.pid, [ref]$statePid) -and $statePid -gt 0) {
        if ((Get-ProcessNameById $statePid) -ine 'sealgate-stdiod') { return '' }
    }
    return [string]$st.connection_state
}

# Wait for the daemon to register with the backend. Submitting a server before
# that answers with a 409 that looks exactly like a name conflict.
function Wait-StdiodConnected([int]$Seconds) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $deadline) {
        switch (Get-StdiodLiveConnectionState) {
            'connected' { return $true }
            'needs_reauth' { Warn "the daemon's credential was rejected (run: $($script:RERUN) install --relogin)"; return $false }
            'needs_upgrade' { Warn 'the daemon is too old for this backend; update it'; return $false }
        }
        Start-Sleep -Seconds 2
    }
    return $false
}

function Ensure-StdiodSupervised {
    Step 'SealGate tunnel daemon (Scheduled Task)'
    # Drop the previous run's state file first: a stale 'needs_reauth' from
    # before this login would otherwise be read as a live verdict.
    if (-not $script:DRY_RUN) { Remove-Item (Get-StdiodStatePath) -Force -ErrorAction SilentlyContinue }
    # Recorded as this script's install for its profile, under an id of its
    # own (Get-InstallerId), so uninstalling it later leaves other SealGate
    # installs (install-beeper on the same profile, the desktop app, the
    # setup program, another backend's script) and their profiles running.
    $installArgs = @('install')
    $profileArgs = @(Get-ProfileArgs)
    if ($profileArgs.Count) { $installArgs = $profileArgs + @('install', '--installer', (Get-InstallerId)) }
    $rc = Invoke-Live 'sealgate-stdiod' $installArgs
    if ($rc -ne 0) {
        Die 'sealgate-stdiod install could not register the Scheduled Task' "the daemon registers a per-user logon task via schtasks (no admin needed). Run this from a normal signed-in user session (not a service or a bare WinRM shell), then re-run: $($script:RERUN) install"
    }
    Ok 'daemon installed and supervised'
    # 'install' recreates the task, but the old process (running from the exe
    # renamed aside) is only reliably gone after 'restart', which ends the task
    # and waits for it before starting the new exe. The same goes for a
    # message-mcp child still running the old message-mcp.exe.
    if ($script:STDIOD_UPGRADED -or $script:MCP_UPGRADED) {
        $rc = Invoke-Live 'sealgate-stdiod' @('restart')
        if ($rc -ne 0) { Warn 'could not restart the daemon onto the new exe; run: sealgate-stdiod restart' }
    }
    if ($script:DRY_RUN) { return }
    Info "waiting up to $($script:CONNECT_WAIT)s for the daemon to register with the backend"
    if (Wait-StdiodConnected $script:CONNECT_WAIT) {
        Ok 'daemon connected'
        $script:STDIOD_CONNECTED = $true
    } else {
        Warn "the daemon has not connected yet (state: $(Get-StdiodStateField 'connection_state'))"
        $lastErr = Get-StdiodStateField 'last_error'
        if ($lastErr) { Warn "the daemon reports: $lastErr" }
    }
}


# ---------------------------------------------------------------------------
# Step 4: submit the message-mcp stdio server for approval
# ---------------------------------------------------------------------------
function Get-StdiodUidSuffix {
    $uid = Get-StdiodConfigValue 'authenticated_user_id'
    if ($uid.Length -gt 3) { return $uid.Substring(0, 3) }
    return $uid
}

# The bare command and no args, exactly the marketplace entry's launch, so
# a deployment that auto-approves it does so here too. message-mcp's
# defaults (stdio, every network, its own data dir) are what it should run.
function Get-ServerAddArgs([string]$Name) {
    return (@(Get-ProfileArgs) + @('server', 'add', $Name, '--display-name', 'Messages', '--command', $script:MCP_COMMAND))
}

function Test-NameTaken([string]$Out) { return ($Out -match '(?i)HTTP 409') }
function Test-AutoApproved([string]$Out) { return ($Out -match '(?i)auto-approved') }

# One 'server add' for $Name, with one repair: a 409 can be this device's own
# pending request for the name, left by an earlier run (perhaps with an older
# command, such as the absolute path an earlier version sent). 'server remove'
# withdraws only this device's pending requests, so when it says it withdrew
# one, the name is free again and the add is retried once. Returns the output
# and leaves the exit code in $script:LastRc.
# Show the CLI's answer, except a 409: this script handles that itself, and
# the raw "HTTP 409 Conflict" line read like a failure before the line saying
# what was done about it. --verbose still shows it.
function Show-AddOut([string]$Out, [int]$Rc) {
    if (-not $Out) { return }
    if ($Rc -ne 0 -and (Test-NameTaken $Out)) { Vlog $Out; return }
    foreach ($l in ($Out -split "`n")) { if ($l.Trim()) { Log $l } }
}

function Submit-One([string]$Name) {
    $out = Invoke-Native 'sealgate-stdiod' (Get-ServerAddArgs $Name)
    $rc = $script:LastRc
    Show-AddOut $out $rc
    if ($rc -ne 0 -and (Test-NameTaken $out)) {
        $rm = Invoke-Native 'sealgate-stdiod' (@(Get-ProfileArgs) + @('server', 'remove', $Name))
        if ($rm -match '(?i)withdrew pending request') {
            Info "withdrew this device's pending request for '$Name' (it may carry an older command); submitting it again with '$($script:MCP_COMMAND)'"
            $out = Invoke-Native 'sealgate-stdiod' (Get-ServerAddArgs $Name)
            $rc = $script:LastRc
            Show-AddOut $out $rc
        }
    }
    $script:LastRc = $rc
    return $out
}

# What the submission left: approved (it runs now), pending (an admin approves
# it first) or empty (nothing submitted). The closing step reads it.
$script:SERVER_STATE = ''

function Submit-MessagesServer {
    Step 'Submitting the Messages server'
    if ($script:DRY_RUN) {
        $null = Invoke-Live 'sealgate-stdiod' (Get-ServerAddArgs $script:SERVER_NAME)
        $script:SERVER_STATE = 'pending'
        return
    }

    $suffix = Get-StdiodUidSuffix
    $alt = ''
    if ($suffix) { $alt = "$($script:SERVER_NAME)-$suffix" }

    if (Test-ServerRegistered $script:SERVER_NAME) {
        Ok "server '$($script:SERVER_NAME)' is already approved and bound to this device"
        $script:SERVER_STATE = 'approved'
        return
    }
    if ($alt -and (Test-ServerRegistered $alt)) {
        $script:SERVER_NAME = $alt
        Ok "server '$($script:SERVER_NAME)' is already approved and bound to this device"
        $script:SERVER_STATE = 'approved'
        return
    }

    $tried = $script:SERVER_NAME
    $out = Submit-One $tried
    $rc = $script:LastRc

    # A 409 is also what the backend answers while it is still registering the
    # device: the daemon reports "connected" as soon as its socket opens, a
    # moment before the backend has the device row again (just after a
    # restart, or after the device was deleted in the dashboard). The CLI
    # prints only the status, so the two cannot be told apart here. Try the
    # same name twice more, a few seconds apart, before deciding someone else
    # holds it.
    foreach ($retry in 1..2) {
        if ($rc -eq 0 -or -not (Test-NameTaken $out)) { break }
        Vlog "409 for '$tried'; the backend may still be registering this device, retrying in $($script:SETTLE_WAIT)s ($retry/2)"
        Start-Sleep -Seconds $script:SETTLE_WAIT
        $out = Submit-One $tried
        $rc = $script:LastRc
    }

    # Still taken: names are unique across the backend, not per device, so
    # another device or user holds it. Retry once under a user-scoped name.
    if ($rc -ne 0 -and (Test-NameTaken $out) -and $alt) {
        Warn "'$tried' is held by another device or user on this backend; retrying as '$alt'"
        Info 'a server under another name may need an admin to approve it'
        $tried = $alt
        $out = Submit-One $tried
        $rc = $script:LastRc
    }

    if ($rc -ne 0) {
        if (Test-NameTaken $out) {
            Warn "'$tried' is taken on this backend by a server or request this device cannot change"
            Todo "ask an admin to check '$tried' in the dashboard ($($script:SG_BACKEND), Servers page), or pick another name: $($script:RERUN) install --server-name <name>"
            return
        }
        Die "sealgate-stdiod server add failed for '$tried'" "check 'sealgate-stdiod status' shows the daemon connected, then re-run: $($script:RERUN) install"
    }
    $script:SERVER_NAME = $tried
    if (Test-AutoApproved $out) {
        $script:SERVER_STATE = 'approved'
        Ok "'$($script:SERVER_NAME)' ($($script:MCP_COMMAND), $($script:MCP_EXE)) is registered; no dashboard approval needed"
        Info "Messages is wired up. To check the daemon's connection, run 'sealgate-stdiod status'."
    } else {
        $script:SERVER_STATE = 'pending'
        Ok "submitted '$($script:SERVER_NAME)' ($($script:MCP_COMMAND), $($script:MCP_EXE)) for approval"
        Todo "approve '$($script:SERVER_NAME)' as an admin: $($script:SG_BACKEND)  ->  Servers page (pending requests), or Overview"
        Info "a 'not verified' badge before the first successful spawn is expected and does not block approval"
    }
}

# ---------------------------------------------------------------------------
# Result
# ---------------------------------------------------------------------------
function Write-Result {
    $mcpUrl = "$($script:SG_BACKEND)/mcp"
    if ($script:JSON) {
        $obj = [ordered]@{ mcp_url = $mcpUrl; server = $script:SERVER_NAME; device_label = $script:DEVICE_LABEL; message_mcp = $script:MCP_EXE; command = $script:MCP_COMMAND }
        Write-Output (ConvertTo-Json -InputObject $obj -Compress)
        return
    }
    Write-Output "mcp_url: $mcpUrl"
    Write-Output "server:  $($script:SERVER_NAME) (gateway prefix: $($script:SERVER_NAME)_*)"
    Write-Output "device:  $($script:DEVICE_LABEL) (display label)"
    if ($script:SG_API_KEY) {
        Write-Output ''
        Write-Output '# add to Claude Code (gateway auth uses your SealGate API key):'
        Write-Output "claude mcp add sealgate $mcpUrl -t http -H ""Authorization: Bearer $($script:SG_API_KEY)"" -s user"
    } else {
        Write-Output ''
        Write-Output '# the AI client authenticates to the gateway with your SealGate API key or OAuth;'
        Write-Output '# pass --sg-api-key to print a ready-to-run claude-mcp-add snippet.'
    }
}

# SealGate's agent skill (sealgate-gateway), installed by the daemon for the
# AI agents on this PC through the pinned skills.sh CLI. Best effort: on a
# failure the daemon tries again when it next starts. --no-skills (or
# SEALGATE_SKIP_SKILLS=1) records the opt-out instead, so the daemon skips it.
function Ensure-AgentSkill {
    Step 'SealGate agent skill'
    if ($script:NO_SKILLS) { Info 'skipped (--no-skills): neither this script nor the daemon installs it'; return }
    # The skill installs through npx, and message-mcp needs no Node, so this
    # script does not install it. The daemon also looks in its runtimes
    # folder, where another SealGate install may have put Node.
    if (-not (Test-Command 'npx.cmd') -and -not (Test-Command 'npx') -and -not (Test-Path (Join-Path $script:NODE_DIR 'npx.cmd'))) {
        Info 'skipped: the agent skill installs through npx, and Node is not installed on this PC'
        Info 'to add it later, install Node from https://nodejs.org, then run: sealgate-stdiod setup install-skills'
        return
    }
    switch (Test-StdiodHasSkills) {
        'missing' { Warn 'sealgate-stdiod is not on PATH, so the agent skill was not installed; the daemon installs it when it next starts'; return }
        'old' { Warn "this sealgate-stdiod predates the agent skill, so it was not installed; update it: $($script:RERUN) update"; return }
    }
    $rc = Invoke-Live 'sealgate-stdiod' @('setup', 'install-skills')
    switch ($rc) {
        0 { Info "skip it on this PC with: $($script:RERUN) install --no-skills" }
        2 { }
        default { Warn 'could not install the agent skill now; the daemon tries again when it next starts' }
    }
}

# Record --no-skills before anything starts or restarts the daemon (install,
# login, update): the daemon's start hook installs the skill, so an opt-out
# written afterwards comes too late. Needs the new exe in place; a release
# that cannot record it predates the hook too.
function Save-SkillOptOut {
    if (-not $script:NO_SKILLS) { return }
    switch (Test-StdiodHasSkills) {
        'missing' { Warn 'could not record --no-skills: sealgate-stdiod is not on PATH; record it with: sealgate-stdiod setup install-skills --skip'; return }
        'old' { Info '--no-skills: this sealgate-stdiod predates the agent skill and does not install it'; return }
    }
    $rc = Invoke-Live 'sealgate-stdiod' @('setup', 'install-skills', '--skip')
    if ($rc -ne 0) { Warn 'could not record --no-skills; to record it later: sealgate-stdiod setup install-skills --skip' }
}

# Whether this sealgate-stdiod has the skill commands: 'yes', 'old' (it
# predates them) or 'missing' (not on PATH). Asked up front because an older
# one exits 2 for the unknown subcommand, the same code as "no AI agent
# found". Dry runs execute nothing, so they assume it does.
function Test-StdiodHasSkills {
    if ($script:DRY_RUN) { return 'yes' }
    if (-not (Test-Command 'sealgate-stdiod')) { return 'missing' }
    $eap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $null = & sealgate-stdiod setup install-skills --help 2>&1
        if ($LASTEXITCODE -eq 0) { return 'yes' } else { return 'old' }
    } finally {
        $ErrorActionPreference = $eap
    }
}


# ===========================================================================
# Subcommands
# ===========================================================================
function Invoke-CmdInstall {
    # Assume yes for this command only, unless --yes or --interactive spoke.
    if (-not $script:YES_SET) { $script:ASSUME_YES = $true }
    Ensure-Deps
    Save-SkillOptOut
    Ensure-StdiodAuth
    Ensure-StdiodSupervised

    if ($script:DRY_RUN) {
        Submit-MessagesServer
    } elseif (-not $script:STDIOD_CONNECTED) {
        Warn "not registering the '$($script:SERVER_NAME)' server: the daemon has not registered its device yet"
        Todo "check 'sealgate-stdiod status', then re-run: $($script:RERUN) install"
    } else {
        Submit-MessagesServer
    }
    Ensure-AgentSkill
    Write-Diag ''
    Write-Diag '== SealGate side wired ==' 'Green'
    $link = "ask your agent to link an account, e.g. 'link my WhatsApp'. It sends you a QR code or a sign-in page."
    if ($script:SERVER_STATE -eq 'approved') { Todo $link }
    elseif ($script:SERVER_STATE -eq 'pending') { Todo "once '$($script:SERVER_NAME)' is approved, $link" }
    Log "remaining human steps are printed above as 'action:' lines."
    Write-Result
}

# update: bring sealgate-stdiod to the newest release on its channel (or to
# --stdiod-tag) and message-mcp to its newest release (or --mcp-tag), then
# restart the daemon so a running message-mcp moves to the new exe. --check
# only reports: exit 0 when both are current, 10 when either has an update.
# --json writes one object to the pipeline either way.
function Invoke-CmdUpdate {
    if (-not $script:YES_SET) { $script:ASSUME_YES = $true }
    Require-SupportedPlatform
    # The supervised exe counts even when it is not on PATH: the desktop
    # app's copy (resources\bin) never is, and update must still name its
    # owner and the right way to update it.
    if (-not (Get-StdiodActiveExe)) { Die 'sealgate-stdiod is not installed' "install it: $($script:RERUN) install" }
    $owner = Get-StdiodOwner
    $installed = Get-StdiodInstalledVersion
    $shown = if ($installed) { $installed } else { '?' }
    Resolve-StdiodTargetTag
    if (-not $script:STDIOD_TARGET_TAG) {
        Die "could not look up the newest $(Get-StdiodChannelName) release on $($script:STDIOD_REPO)" "check connectivity to api.github.com, or pin one: $($script:RERUN) update --stdiod-tag <tag>"
    }
    $want = Get-TagVersion $script:STDIOD_TARGET_TAG
    $stdiodUpdate = Test-StdiodNewer $installed $want

    $mcpInstalled = Get-MessageMcpInstalledVersion
    $mcpShown = if ($mcpInstalled) { $mcpInstalled } else { 'not installed' }
    Resolve-McpTargetTag
    $mcpWant = if ($script:MCP_TARGET_TAG) { Get-TagVersion $script:MCP_TARGET_TAG } else { '' }
    $mcpUpdate = [bool]$mcpWant -and (Test-StdiodNewer $mcpInstalled $mcpWant)

    if ($script:JSON) {
        $obj = [ordered]@{
            stdiod           = [ordered]@{
                installed        = $installed
                latest           = $want
                channel          = $(if ($script:STDIOD_PRERELEASE) { 'beta' } else { 'stable' })
                owner            = $owner
                update_available = $stdiodUpdate
            }
            message_mcp      = [ordered]@{
                installed        = $mcpInstalled
                latest           = $mcpWant
                path             = $script:MCP_EXE
                update_available = $mcpUpdate
            }
            update_available = ($stdiodUpdate -or $mcpUpdate)
        }
        Write-Output (ConvertTo-Json -InputObject $obj -Compress -Depth 4)
    }
    Step "sealgate-stdiod $shown installed; newest $(Get-StdiodChannelName): $want"
    if (-not $stdiodUpdate) { Ok (Get-StdiodCurrentLine $installed $want) }
    if ($mcpWant) {
        Step "message-mcp $mcpShown; newest release: $mcpWant"
        if (-not $mcpUpdate) { Ok (Get-McpCurrentLine $mcpInstalled $mcpWant) }
    } else {
        Warn "$(Get-McpNoTagReason); message-mcp left as is ($mcpShown)"
    }
    if (-not $stdiodUpdate -and -not $mcpUpdate) {
        # The daemon is not restarted here, but its next start must see the opt-out.
        if (-not $script:CHECK_ONLY) { Save-SkillOptOut }
        return
    }
    if ($script:CHECK_ONLY) {
        if ($stdiodUpdate) { Warn "update available: sealgate-stdiod $shown -> $want"; Todo (Get-StdiodUpdateHint $owner) }
        if ($mcpUpdate) { Warn "update available: message-mcp $mcpShown -> $mcpWant"; Todo "run: $($script:RERUN) update" }
        $script:ExitCode = 10
        return
    }
    $what = @()
    if ($stdiodUpdate -and (Test-StdiodUpdatable $owner)) { $what += "sealgate-stdiod $shown -> $want" }
    if ($mcpUpdate) { $what += "message-mcp $mcpShown -> $mcpWant" }
    if (-not (Confirm-Action "update $($what -join ' and ') and restart the daemon?")) { Die 'aborted' '' }
    if ($script:DRY_RUN) {
        if ($stdiodUpdate -and (Test-StdiodUpdatable $owner)) { Info "would download $($script:STDIOD_TARGET_TAG), replace $($script:STDIOD_EXE)" }
        if ($mcpUpdate) { Info "would download message-mcp $($script:MCP_TARGET_TAG), replace $($script:MCP_EXE)" }
        Info 'would restart the daemon'
        return
    }
    # A daemon this script does not own is left to its owner, but message-mcp
    # is always this script's, so its update still goes ahead.
    $replaced = $false
    if ($stdiodUpdate) {
        if (-not (Test-StdiodUpdatable $owner)) {
            if (-not $mcpUpdate) { Die "this sealgate-stdiod is not one this script updates ($owner), so it is left alone" (Get-StdiodUpdateHint $owner) }
            Warn "sealgate-stdiod $shown is outdated, but it is not one this script updates ($owner)"
            Todo (Get-StdiodUpdateHint $owner)
        } elseif (Install-StdiodPrebuilt) {
            $replaced = $true
        } else {
            Die "could not update sealgate-stdiod to $($script:STDIOD_TARGET_TAG) (see the warnings above); $shown is still installed" "retry, or pin a release with --stdiod-tag <tag> (list them: $($script:RERUN) tags)"
        }
    }
    if ($mcpUpdate) {
        if (Install-MessageMcp) {
            $replaced = $true
        } else {
            Die "could not update message-mcp to $($script:MCP_TARGET_TAG) (see the warnings above); $mcpShown is still installed" "retry, or pin a release with --mcp-tag <tag> (list them: $($script:RERUN) tags)"
        }
    }
    Save-SkillOptOut
    Remove-OldMcpLayout
    $null = Test-StdiodFindsMcp
    if ($replaced -and (Restart-StdiodIfSupervised)) {
        Info "waiting up to $($script:CONNECT_WAIT)s for the daemon to reconnect"
        if (Wait-StdiodConnected $script:CONNECT_WAIT) { Ok 'daemon reconnected' }
        else {
            Warn "the daemon has not reconnected yet (state: $(Get-StdiodStateField 'connection_state'))"
            Todo 'check: sealgate-stdiod status, sealgate-stdiod logs --follow'
        }
    }
}

# One doctor line on the daemon version; informational, never fails doctor.
function Show-DoctorStdiodVersion {
    $owner = Get-StdiodOwner
    $installed = Get-StdiodInstalledVersion
    $shown = if ($installed) { $installed } else { '?' }
    Resolve-StdiodTargetTag
    if (-not $script:STDIOD_TARGET_TAG) { Info "sealgate-stdiod $shown; could not look up the newest $(Get-StdiodChannelName) release"; return }
    $want = Get-TagVersion $script:STDIOD_TARGET_TAG
    if (-not (Test-StdiodNewer $installed $want)) { Ok (Get-StdiodCurrentLine $installed $want) }
    else {
        Warn "sealgate-stdiod $shown is outdated: newest $(Get-StdiodChannelName) is $want"
        Todo (Get-StdiodUpdateHint $owner)
    }
}

# One doctor line on SealGate's agent skill, read from the daemon's record of
# it (skills.json next to config.toml). Informational, never fails doctor.
function Show-DoctorAgentSkill {
    $f = Join-Path (Get-StdiodRoot) 'skills.json'
    $body = if (Test-Path $f) { Get-Content -Path $f -Raw -ErrorAction SilentlyContinue } else { '' }
    if ($body -match '"skip": true') { Info 'SealGate agent skill: skipped (--no-skills)' }
    elseif ($body -match '"installed"') { Ok 'SealGate agent skill installed' }
    else { Info 'SealGate agent skill not installed yet: the daemon installs it on start once an AI agent is present (or run: sealgate-stdiod setup install-skills)' }
}


# One doctor line on the message-mcp version against the newest release;
# informational, never fails doctor.
function Show-DoctorMcpVersion([string]$Installed) {
    Resolve-McpTargetTag
    if (-not $script:MCP_TARGET_TAG) { Info "message-mcp ${Installed}: $(Get-McpNoTagReason)"; return }
    $want = Get-TagVersion $script:MCP_TARGET_TAG
    if (-not (Test-StdiodNewer $Installed $want)) { Ok (Get-McpCurrentLine $Installed $want) }
    else {
        Warn "message-mcp $Installed is outdated: newest release is $want"
        Todo "run: $($script:RERUN) update"
    }
}

function Invoke-CmdDoctor {
    Step 'Doctor'
    $allgood = $true
    if (Test-Command 'sealgate-stdiod') { Ok 'sealgate-stdiod' } else { Warn 'sealgate-stdiod missing'; $allgood = $false }
    $mcpVersion = Get-MessageMcpInstalledVersion
    if (Test-Path $script:MCP_EXE) {
        $out = Invoke-Native $script:MCP_EXE @('--version')
        if ($script:LastRc -eq 0) {
            $shownVer = if ($mcpVersion) { $mcpVersion } else { '?' }
            Ok "message-mcp $shownVer at $($script:MCP_EXE)"
            Show-DoctorMcpVersion $mcpVersion
            if (-not (Show-McpResolution)) { $allgood = $false }
            if (-not (Test-StdiodFindsMcp)) { $allgood = $false }
        } else {
            Warn "message-mcp at $($script:MCP_EXE) does not run ('--version' exit $($script:LastRc)): $((($out -split "`n") | Select-Object -First 1))"
            Todo "reinstall it: $($script:RERUN) update"
            $allgood = $false
        }
    } else {
        Warn "message-mcp missing ($($script:MCP_EXE))"
        $allgood = $false
    }
    $cred = Get-StdiodCredentialState
    $fix = "$($script:RERUN) install --install-deps"
    switch ($cred) {
        'live' { Ok 'device authorized to SealGate' }
        'dead' {
            Warn 'SealGate credential expired or revoked (backend returned 401)'
            Todo "re-authorize this device: $($script:RERUN) install --relogin"
            $fix = "$($script:RERUN) install --relogin"; $allgood = $false
        }
        'unknown' { Warn 'could not verify the SealGate credential (backend unreachable)'; $allgood = $false }
        default { Warn "not authorized (run: $($script:RERUN) install)"; $allgood = $false }
    }
    if (-not (Test-Command 'sealgate-stdiod')) {
        Warn 'cannot check the daemon: sealgate-stdiod is not installed'; $allgood = $false
    } else {
        # status exit codes: 0 running, 3 installed-but-not-running, 4 not installed.
        $null = Invoke-Native 'sealgate-stdiod' @('status')
        switch ($script:LastRc) {
            0 { Ok 'stdiod daemon running' }
            3 { Warn 'Scheduled Task installed but the daemon is not running'; Todo 'check why it exited: sealgate-stdiod logs --follow'; $allgood = $false }
            4 { Warn "no Scheduled Task installed (run: $($script:RERUN) install)"; $allgood = $false }
            default { Warn "sealgate-stdiod status failed (exit $($script:LastRc))"; $allgood = $false }
        }
        Show-DoctorStdiodVersion
        Show-DoctorAgentSkill
    }
    if ($cred -eq 'live') {
        $suffix = Get-StdiodUidSuffix
        $alt = if ($suffix) { "$($script:SERVER_NAME)-$suffix" } else { '' }
        if (Test-ServerRegistered $script:SERVER_NAME) { Ok "server '$($script:SERVER_NAME)' approved on this device" }
        elseif ($alt -and (Test-ServerRegistered $alt)) { Ok "server '$alt' approved on this device" }
        else {
            # The list holds approved servers only, so a submitted one waiting
            # for an admin looks the same as one never submitted.
            Warn "server '$($script:SERVER_NAME)' is not approved on this device yet: pending approval in the dashboard, or not submitted (run '$($script:RERUN) install')"
        }
    } else {
        Info "skipped the '$($script:SERVER_NAME)' server check: it needs a working credential"
    }
    if ($allgood) { Ok 'core checks passed' } else { Die 'some checks failed (see above)' $fix }
}

# tags: list the releases a daemon exe can be pulled from, and message-mcp's
# releases, marking which carry an asset for this machine. Rows are DATA
# (pipeline); headings go to the host.
function Invoke-CmdTags {
    $pair = Get-StdiodReleaseAsset
    if ($null -eq $pair) { Die "no prebuilt sealgate-stdiod exists for this architecture ($env:PROCESSOR_ARCHITECTURE)" 'build with cargo from a checkout of crates/stdiod instead' }
    Step "Releases on $($script:STDIOD_REPO) carrying $($pair.Asset)"
    $rels = $null
    try { $rels = Invoke-RestMethod -Uri "https://api.github.com/repos/$($script:STDIOD_REPO)/releases?per_page=100" -UseBasicParsing -TimeoutSec 20 }
    catch { Die 'could not reach the GitHub API' "check connectivity, or browse https://github.com/$($script:STDIOD_REPO)/releases" }
    Write-Diag ('{0,-24} {1,-11} {2}' -f 'TAG', 'CHANNEL', 'DAEMON')
    $rows = @($rels | Where-Object { -not $_.draft } | Sort-Object { Get-TagSortKey ([string]$_.tag_name) } -Descending)
    foreach ($r in $rows) {
        $channel = if ($r.prerelease) { 'demo' } else { 'stable' }
        $has = 'no'
        foreach ($a in @($r.assets)) { if ($a.name -eq $pair.Asset) { $has = 'yes'; break } }
        Write-Output ('{0,-24} {1,-11} {2}' -f [string]$r.tag_name, $channel, $has)
    }
    Log ''
    $mcpAsset = Get-MessageMcpAsset
    Step "Releases on $($script:MESSAGE_MCP_REPO) carrying $mcpAsset"
    $mrels = $null
    try { $mrels = Invoke-RestMethod -Uri "https://api.github.com/repos/$($script:MESSAGE_MCP_REPO)/releases?per_page=100" -UseBasicParsing -TimeoutSec 20 }
    catch { Die 'could not reach the GitHub API' "check connectivity, or browse https://github.com/$($script:MESSAGE_MCP_REPO)/releases" }
    if ($null -ne $mrels) {
        $mrows = @($mrels | Where-Object { -not $_.draft } | Sort-Object { Get-TagSortKey ([string]$_.tag_name) } -Descending)
        if ($mrows.Count -eq 0) {
            Info 'message-mcp has no release yet'
        } else {
            Write-Diag ('{0,-24} {1,-11} {2}' -f 'TAG', 'KIND', 'BINARY')
            foreach ($r in $mrows) {
                $has = 'no'
                foreach ($a in @($r.assets)) { if ($a.name -eq $mcpAsset) { $has = 'yes'; break } }
                Write-Output ('{0,-24} {1,-11} {2}' -f [string]$r.tag_name, 'message-mcp', $has)
            }
        }
    }
    Log ''
    Info "install from one:   $($script:RERUN) install --install-deps --stdiod-tag <tag> --mcp-tag <tag>"
    Info "newest stable:      $($script:RERUN) install --install-deps            (or --release)"
    Info "newest demo build:  $($script:RERUN) install --install-deps --demo     (or --stdiod-prerelease)"
}

function Invoke-CmdStatus {
    if (-not (Test-Command 'sealgate-stdiod')) { Die "required command 'sealgate-stdiod' not found" "run: $($script:RERUN) install" }
    $null = Invoke-Live 'sealgate-stdiod' @('status')
    $v = Get-MessageMcpInstalledVersion
    if ($v) { Ok "message-mcp $v at $($script:MCP_EXE)" }
    elseif (Test-Path $script:MCP_EXE) { Warn "message-mcp at $($script:MCP_EXE) does not report a version" }
    else { Warn "message-mcp not installed (run: $($script:RERUN) install)" }
    if (Test-Path $script:MCP_EXE) { $null = Show-McpResolution }
}

# This script's install record in stdiod (see 'install --installer'):
# 'messages-<profile>', apart from install-beeper's 'oneliner-<profile>', so removing
# Messages leaves the record of a Beeper install on the same profile, and
# stdiod then keeps the profile and the service for it. Ids are at most 48
# characters (stdiod's profile-name rule).
function Get-InstallerId {
    $id = "messages-$($script:SG_PROFILE)"
    if ($id.Length -gt 48) { $id = $id.Substring(0, 48) }
    return $id
}

# Other install records stdiod keeps (another script, the desktop app, a
# setup program) whose exe still exists. stdiod keeps the service running
# while any of them remains.
function Get-OtherInstallRecords {
    $mine = Get-InstallerId
    $ids = @()
    foreach ($f in @(Get-ChildItem -Path (Join-Path (Get-StdiodRoot) 'installs') -Filter '*.json' -ErrorAction SilentlyContinue)) {
        try {
            $r = Get-Content -Raw -Path $f.FullName -ErrorAction Stop | ConvertFrom-Json
            if ([string]$r.id -ne $mine -and $r.bin -and (Test-Path ([string]$r.bin))) { $ids += [string]$r.id }
        } catch { Vlog "skipping install record $($f.Name): $($_.Exception.Message)" }
    }
    return , $ids
}

# Servers on this device other than this script's, from 'server list'.
# Known is $false when the list could not be read (no or a dead credential,
# backend down).
function Get-OtherServers {
    $result = @{ Known = $false; Names = @() }
    if (-not (Test-Command 'sealgate-stdiod')) { return $result }
    $json = Invoke-Native 'sealgate-stdiod' (@(Get-ProfileArgs) + @('server', 'list', '--json'))
    if ($script:LastRc -ne 0 -or -not $json) { return $result }
    try { $data = @($json | ConvertFrom-Json) } catch { return $result }
    $suffix = Get-StdiodUidSuffix
    $mine = @($script:SERVER_NAME)
    if ($suffix) { $mine += "$($script:SERVER_NAME)-$suffix" }
    $result.Known = $true
    $result.Names = @($data | ForEach-Object { [string]$_.name } | Where-Object { $_ -and ($mine -notcontains $_) })
    return $result
}

# Delete MCP_DIR. A running message-mcp (the daemon still serving it) locks
# the exe, so on failure the daemon is restarted once, which ends its child,
# and the delete retried.
function Remove-MessageMcpFiles([bool]$ServiceRuns) {
    if (-not (Test-Path $script:MCP_DIR)) { Info "message-mcp is not installed at $($script:MCP_DIR)"; return $true }
    if ($script:DRY_RUN) { Info "would remove $($script:MCP_DIR)"; return $true }
    try { Remove-Item -Path $script:MCP_DIR -Recurse -Force -ErrorAction Stop; Ok "removed $($script:MCP_DIR)"; return $true } catch {
        Vlog "first delete failed: $($_.Exception.Message)"
    }
    if ($ServiceRuns -and (Test-Command 'sealgate-stdiod')) {
        $null = Invoke-Native 'sealgate-stdiod' @('restart')
        Start-Sleep -Seconds 2
        try { Remove-Item -Path $script:MCP_DIR -Recurse -Force -ErrorAction Stop; Ok "removed $($script:MCP_DIR)"; return $true } catch {
            Vlog "second delete failed: $($_.Exception.Message)"
        }
    }
    Warn "could not remove $($script:MCP_DIR) (message-mcp may still be running)"
    Todo "close it (Task Manager > message-mcp.exe), then delete $($script:MCP_DIR)"
    return $false
}

function Invoke-CmdUninstall {
    if (-not (Confirm-Action "withdraw the '$($script:SERVER_NAME)' request/server and remove message-mcp from $($script:MCP_DIR) (the stdiod Scheduled Task stays while another server or SealGate install uses it)?")) { Die 'aborted' '' }
    # Asked before anything changes, so a 'no' leaves everything in place.
    if ($script:PURGE -and -not (Confirm-Action "also delete message-mcp's data in $($script:MCP_DATA_DIR) (linked accounts and stored messages; linking again needs a new QR code or sign-in)?")) {
        Die 'aborted; nothing was removed' 'drop --purge to keep the data'
    }
    $stopFailed = $false
    $serviceGone = $true
    if (Test-Command 'sealgate-stdiod') {
        $profileArgs = @(Get-ProfileArgs)
        $null = Invoke-Live 'sealgate-stdiod' ($profileArgs + @('server', 'remove', $script:SERVER_NAME))
        # The name a 409 made install fall back to, if this device has it.
        $suffix = Get-StdiodUidSuffix
        if ($suffix -and (Test-ServerRegistered "$($script:SERVER_NAME)-$suffix")) {
            $null = Invoke-Live 'sealgate-stdiod' ($profileArgs + @('server', 'remove', "$($script:SERVER_NAME)-$suffix"))
        }
        # The daemon may serve other servers (install-beeper's, ones added
        # by hand). stdiod's install records cover the other installers; a
        # server on this device that no record accounts for keeps the daemon
        # here too, since stopping it would take that server offline.
        $others = Get-OtherServers
        if ($profileArgs.Count) {
            $id = Get-InstallerId
            $records = Get-OtherInstallRecords
            if ($others.Names.Count -gt 0 -and $records.Count -eq 0) {
                $serviceGone = $false
                Info "kept the daemon running: this device still serves $($others.Names -join ', ')"
                Todo "to stop it anyway: sealgate-stdiod --profile $($script:SG_PROFILE) uninstall --installer $id"
            } elseif ((Invoke-Live 'sealgate-stdiod' ($profileArgs + @('uninstall', '--installer', $id))) -eq 0) {
                # Only this script's part: its record goes, and stdiod keeps
                # the service and the profile while another install remains.
                # The skill belongs to the computer: remove it only once no
                # service remains to add it back (status exit 4: not installed).
                $null = Invoke-Native 'sealgate-stdiod' @('status')
                if ($script:LastRc -eq 4 -or $script:DRY_RUN) {
                    $null = Invoke-Live 'sealgate-stdiod' @('setup', 'remove-skills')
                } else {
                    $serviceGone = $false
                    if ($records.Count) { Info "kept the daemon running for: $($records -join ', ')" }
                }
            } else {
                $stopFailed = $true
            }
        } elseif ($others.Names.Count -gt 0 -or -not $others.Known) {
            # A daemon from before profiles has no install records: a plain
            # 'uninstall' would stop it for every server.
            $serviceGone = $false
            if ($others.Known) { Info "kept the daemon running: this device still serves $($others.Names -join ', ')" }
            else { Info 'kept the daemon running: could not list the servers it serves' }
            Todo 'to stop it anyway: sealgate-stdiod uninstall'
        } elseif ((Invoke-Live 'sealgate-stdiod' @('uninstall')) -eq 0) {
            # Remove the skill only once the daemon is stopped, so it cannot
            # add it back. Best effort, and a no-op unless SealGate installed it.
            $null = Invoke-Live 'sealgate-stdiod' @('setup', 'remove-skills')
        } else {
            $stopFailed = $true
        }
    } else {
        Warn 'sealgate-stdiod is not on PATH, so no server was withdrawn and no daemon stopped'
        Todo "if it is installed elsewhere, run '<path>\sealgate-stdiod.exe server remove $($script:SERVER_NAME)'"
    }
    $null = Remove-MessageMcpFiles (-not $serviceGone)
    Remove-OldMcpLayout
    if ($script:PURGE) {
        if (-not (Test-Path $script:MCP_DATA_DIR)) {
            Info "no message-mcp data at $($script:MCP_DATA_DIR)"
        } elseif ($script:DRY_RUN) {
            Info "would remove $($script:MCP_DATA_DIR)"
        } else {
            try { Remove-Item -Path $script:MCP_DATA_DIR -Recurse -Force -ErrorAction Stop; Ok "removed $($script:MCP_DATA_DIR)" }
            catch { Warn "could not remove $($script:MCP_DATA_DIR): $($_.Exception.Message)"; Todo "delete it once message-mcp is no longer running: $($script:MCP_DATA_DIR)" }
        }
    } elseif (Test-Path $script:MCP_DATA_DIR) {
        Info "kept message-mcp's data (linked accounts) in $($script:MCP_DATA_DIR); delete it with: $($script:RERUN) uninstall --purge --yes"
    }
    if ($stopFailed) {
        Die 'sealgate-stdiod uninstall failed (see above): the daemon may still run, and its agent skill was left in place' "fix the error above, then re-run: $($script:RERUN) uninstall"
    }
    Log 'uninstall complete. Approved-server removal may need a dashboard/admin action.'
}


# ===========================================================================
# Help
# ===========================================================================
function Show-Usage {
    $p = $script:PROG
    Log @"
$p - wire message-mcp (Messages, local) into the SealGate MCP gateway (Windows)

Installs message-mcp and the sealgate-stdiod tunnel daemon, signs this PC in to
SealGate and registers message-mcp as a server, so an AI agent can read and
reply to WhatsApp, Telegram, Google Messages, Messenger, Instagram, LinkedIn,
X DMs and LINE from this PC. Same commands and flags as install-messages.sh
(macOS/Linux).

Usage (from PowerShell):
  irm $($script:SCRIPT_URL) | iex
      (no command runs 'install' with the defaults)
  & ([scriptblock]::Create((irm $($script:SCRIPT_URL)))) [command] [flags]
  $p [command] [flags]        (from a saved copy)

Commands:
  install     Deps, device auth, supervise daemon, register the message-mcp server.
              Re-running it also updates what this script installed.
  update      Update sealgate-stdiod (newest on its channel) and message-mcp (newest
              release), then restart the daemon (--check: report only; exit 10 when
              either has an update)
  doctor      Check prerequisites and current state, including versions (read-only)
  status      Show the stdiod daemon status and the installed message-mcp
  tags        List releases sealgate-stdiod and message-mcp can be pulled from
  mcp-url     Print the SealGate MCP URL and client snippet
  uninstall   Withdraw the server, remove message-mcp, and remove the Scheduled Task
              unless another server or SealGate install still uses it

Common flags (also settable as UPPER_SNAKE env vars, which is how the plain
one-liner takes options):
  --sg-backend URL     SealGate backend        (SG_BACKEND, default $($script:SG_BACKEND))
  --sg-profile NAME    stdiod profile for this backend's sign-in (SG_PROFILE). By
                       default the backend's own: release, beeper, demo, local.
  --demo               Shortcut for --sg-backend https://demo-dashboard.sealgate.ai (main deploy).
                       Also selects the DEMO daemon build (newest v*-beta.N).
  --release            Shortcut for --sg-backend https://dashboard.sealgate.ai (the default).
                       Also selects the STABLE daemon build.
  --local              Shortcut for --sg-backend http://127.0.0.1:3001, a backend run from
                       a checkout of the product repo; the device login then opens the
                       approval page on that local dashboard.
  --sg-api-key KEY     SealGate API key for the client snippet only (SG_API_KEY)
  --server-name NAME   Tunnel server name, and the gateway tool prefix (SERVER_NAME, default messages)
  --device-label TEXT  Label for this script's own output only (DEVICE_LABEL, default this PC's name)
  --mcp-tag TAG        Pin the message-mcp release, e.g. v0.3.0 (MESSAGE_MCP_TAG, default: newest).
                       MESSAGE_MCP_REPO overrides the repo (default $($script:MESSAGE_MCP_REPO));
                       MESSAGE_MCP_DOWNLOAD_BASE replaces its releases/download URL (tests).
  --no-skills          Do not install SealGate's agent skill (sealgate-gateway) for the AI agents
                       on this PC, and keep the daemon from installing it (SEALGATE_SKIP_SKILLS=1
                       does the same; 'update' records it too). Without it, the daemon runs
                       'npx skills@<pinned> add Edison-Watch/sealgate-mcp', which sends skills.sh
                       its anonymous install telemetry unless DISABLE_TELEMETRY or DO_NOT_TRACK is set.
                       Needs Node (npx); without it the step is skipped with a note.
  --no-open            Headless device auth: print the approval URL, do not open a browser
  --relogin            Force a fresh device authorization even if already authorized
  --new-device         Register as a NEW device instead of re-binding this machine's record. Implies --relogin.
  --no-install-deps    Do not install missing deps; print the manual step instead.
  --interactive        Prompt before each action instead of assuming yes. Needs a terminal.
  --install-deps       On by default. Auto-install missing deps: sealgate-stdiod (prebuilt
                       release exe) and message-mcp (release zip), both sha256 verified,
                       per-user, no admin.
  --stdiod-tag TAG     Pin the release the sealgate-stdiod exe comes from (STDIOD_TAG;
                       STDIOD_REPO overrides the repo, default $($script:STDIOD_REPO))
  --stdiod-prerelease  Force the DEMO daemon channel (STDIOD_PRERELEASE=1)
  --stdiod-release     Force the STABLE daemon channel (STDIOD_PRERELEASE=0)
  --purge              uninstall only: also delete message-mcp's data (linked accounts,
                       messages) in $($script:MCP_DATA_DIR), after a confirmation
  --dry-run            Print what would run; change nothing
  --yes                Skip confirmations. 'install' already does; 'uninstall' needs this (or --interactive).
  --json               Machine-readable output where supported
  --no-color           Disable colored output (also honors NO_COLOR)
  --verbose            Debug logging
  -h, --help           This help

Examples:
  # Agent-friendly: install deps and wire the SealGate side, headless device auth
  & ([scriptblock]::Create((irm $($script:SCRIPT_URL)))) install --yes --no-open --demo

  # Preview without changing anything
  & ([scriptblock]::Create((irm $($script:SCRIPT_URL)))) install --dry-run

  # Update the daemon and message-mcp
  & ([scriptblock]::Create((irm $($script:SCRIPT_URL)))) update

Exit codes: 0 ok, 1 error (message + fix printed), 10 'update --check' found an update.
"@
}

function Show-SubcommandHelp([string]$Cmd) {
    switch ($Cmd) {
        'install' { Log 'install - install sealgate-stdiod and message-mcp, sign this PC in, supervise the daemon and register the message-mcp server. Idempotent; safe to re-run.'; Log '  optional: --sg-backend, --no-open, --install-deps, --yes, --dry-run, --no-skills, --server-name, --mcp-tag <tag>, --stdiod-tag <tag>' }
        'mcp-url' { Log 'mcp-url - print the gateway URL + client snippet. pass --sg-api-key for a ready-to-run snippet. supports --json.' }
        'update' { Log 'update - bring sealgate-stdiod to the newest release on its channel and message-mcp to its newest release, then restart the daemon. Never downgrades. Only replaces a daemon exe this script (or the setup program) installed; one from the desktop app updates with the app.'; Log '  optional: --check (report only, exit 10 if either is outdated), --json, --stdiod-tag <tag>, --mcp-tag <tag>, --stdiod-release / --stdiod-prerelease, --dry-run' }
        'status' { Log 'status - show the stdiod daemon status and the installed message-mcp.' }
        'doctor' { Log 'doctor - verify prerequisites and current state (read-only).' }
        'uninstall' { Log "uninstall - withdraw the server, remove message-mcp, and remove the Scheduled Task unless another server or SealGate install uses it. pass --yes to skip the prompt; --purge also deletes message-mcp's data (linked accounts)." }
        'tags' { Log 'tags - list releases sealgate-stdiod and message-mcp can come from, and whether each carries a build for this machine. Feed a tag to --stdiod-tag or --mcp-tag.' }
        default { Show-Usage }
    }
}

# ===========================================================================
# Dispatch
# ===========================================================================
function Invoke-Main([string[]]$Argv) {
    $cmd = ''
    $rest = @()
    if ($Argv.Count -gt 0 -and -not $Argv[0].StartsWith('-')) {
        $cmd = $Argv[0]
        if ($Argv.Count -gt 1) { $rest = $Argv[1..($Argv.Count - 1)] }
    } else {
        $rest = $Argv
    }
    if (Parse-Flags $rest) { Initialize-Colors; Show-SubcommandHelp $cmd; return }
    Initialize-Colors
    # Invariant from here on: SG_BACKEND carries no trailing slash, whether it
    # came from the environment, a flag, or the saved session below.
    $script:SG_BACKEND = $script:SG_BACKEND -replace '/+$', ''
    # An exe this script installed may not be on the user's PATH yet.
    if ((Test-Path $script:STDIOD_EXE) -and -not (Test-Command 'sealgate-stdiod')) { $env:Path = "$($script:INSTALL_DIR);$env:Path" }
    if ((Test-Path (Join-Path $script:NODE_DIR 'npx.cmd')) -and -not (Test-Command 'npx.cmd')) { $env:Path = "$($script:NODE_DIR);$env:Path" }
    # message-mcp's folder follows the daemon exe in use (Set-McpPaths).
    Set-McpPaths (Get-McpHostExe)
    if ($script:POSITIONAL.Count -gt 0) { Die "unexpected argument: $($script:POSITIONAL[0])" "run '$($script:PROG) --help' for usage" }
    Resolve-Backend
    Resolve-StdiodChannel
    switch ($cmd) {
        'install' { Invoke-CmdInstall }
        'update' { Invoke-CmdUpdate }
        'doctor' { Invoke-CmdDoctor }
        'status' { Invoke-CmdStatus }
        'mcp-url' { Write-Result }
        'uninstall' { Invoke-CmdUninstall }
        'tags' { Invoke-CmdTags }
        '' { Invoke-CmdInstall }
        'help' { Show-Usage }
        default { Die "unknown command: $cmd" "run '$($script:PROG) --help' for the command list" }
    }
}

# True when this process exists only to run this script (the one-liner or a
# saved copy run by path), so ending it with an exit code is right. In an
# interactive session, including a -NoExit one such as the VS Code terminal,
# 'exit' would close the user's window, so a terminating error is raised
# instead.
function Test-OneShotHost {
    if ($PSCommandPath) { return $true }
    try {
        $cl = @([Environment]::GetCommandLineArgs())
        foreach ($a in $cl) { if ($a -match '^[-/](noexit|i|interactive)$') { return $false } }
        foreach ($a in $cl) { if ($a -match '^[-/](c|command|ec|encodedcommand|f|file)$') { return $true } }
    } catch {}
    return $false
}

# Put the caller's scope back as it was before this script ran: preference
# values restored, and every variable and function the run added removed.
function Restore-CallerScope([string[]]$Keep = @()) {
    # A local copy: the loop below removes $__sgCaller itself.
    $before = $__sgCaller
    foreach ($n in @($before.Prefs.Keys)) { Set-Variable -Name $n -Value $before.Prefs[$n] -Scope 1 }
    foreach ($v in @(Get-Variable -Scope 1 | ForEach-Object { $_.Name })) {
        if (($before.Vars -notcontains $v) -and ($Keep -notcontains $v) -and -not $before.Prefs.ContainsKey($v)) {
            Remove-Variable -Name $v -Scope 1 -Force -ErrorAction SilentlyContinue
        }
    }
    foreach ($f in @(Get-ChildItem function: | ForEach-Object { $_.Name })) {
        if ($before.Fns -notcontains $f) { Remove-Item -Path "function:\$f" -Force -ErrorAction SilentlyContinue }
    }
}

# Dot-sourced (`. .\install-messages.ps1`): define the functions and stop, for
# the CI test and for anyone poking at the helpers from a prompt.
if ($MyInvocation.InvocationName -eq '.') { return }

$script:ExitCode = 0
$script:ARGV = @()
if ($Arguments) { $script:ARGV = @($Arguments | Where-Object { $null -ne $_ }) }
try {
    try {
        Invoke-Main $script:ARGV
    } catch {
        Write-Diag "x error: $($_.Exception.Message)" 'Red'
        if ($_.Exception.Data.Contains('fix')) {
            if ($_.Exception.Data['fix']) { Write-Diag "     fix: $($_.Exception.Data['fix'])" 'Cyan' }
        } elseif ($script:VERBOSE_LOG) {
            Write-Diag ($_.ScriptStackTrace) 'DarkGray'
        }
        $script:ExitCode = 1
    }
    $__sgOutcome = @{
        Code    = $script:ExitCode
        OneShot = (Test-OneShotHost)
        Message = "$($script:PROG) failed (exit $($script:ExitCode)); see the error above"
    }
} finally {
    Restore-CallerScope -Keep '__sgOutcome'
}
# The one variable kept through the restore, removed on every way out.
if ($__sgOutcome.Code -ne 0) {
    if ($__sgOutcome.OneShot) { exit $__sgOutcome.Code }
    throw "$($__sgOutcome.Message)$(Remove-Variable -Name __sgOutcome -Scope 0)"
}
Remove-Variable -Name __sgOutcome -Scope 0
