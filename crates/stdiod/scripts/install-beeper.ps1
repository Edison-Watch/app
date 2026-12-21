#Requires -Version 5.1
<#
.SYNOPSIS
  install-beeper.ps1 - wire Beeper into the SealGate MCP gateway on Windows.

.DESCRIPTION
  The Windows counterpart of install-beeper.sh, with the same commands, flags
  and environment variables, so the docs and the agent prompt can name one
  surface for both platforms. Runs on Windows PowerShell 5.1 (preinstalled on
  every Windows 10/11) and on PowerShell 7+. No admin rights are needed:
  everything lands under the user's profile.

  One-liner, typed into PowerShell (runs 'install' with the defaults). A
  SealGate dashboard serves a copy aimed at itself, e.g.
  irm https://beeper.sealgate.ai/install.ps1 | iex

    irm https://raw.githubusercontent.com/Edison-Watch/app/main/crates/stdiod/scripts/install-beeper.ps1 | iex

  Not wrapped in 'powershell -ExecutionPolicy Bypass -Command "..."': that
  starts a process whose command line Defender flags, and the execution
  policy does not apply to a script run from memory anyway.

  With a command or flags (same names as the bash script):

    & ([scriptblock]::Create((irm https://raw.githubusercontent.com/Edison-Watch/app/main/crates/stdiod/scripts/install-beeper.ps1))) install --demo --no-open

  Every flag is also an UPPER_SNAKE environment variable (SG_BACKEND, ...), so
  the plain one-liner can be steered without the scriptblock form.

  What it automates:
    1. Install prerequisites: node/npx (official Node.js zip, checksum
       verified, into the daemon's own runtimes folder where the daemon looks
       for it on its own), sealgate-stdiod (prebuilt checksum-verified release
       exe), and Beeper Desktop itself via winget (on ARM64, the native build
       from beeper.com, since winget has only x64). Each behind the
       --install-deps consent gate (on by default for 'install').
    2. Authorize this device to SealGate via the stdiod browser/device flow
       ('sealgate-stdiod login').
    3. Supervise the tunnel daemon ('sealgate-stdiod install' registers a
       per-user Scheduled Task that starts at logon and restarts on failure).
    4. Submit Beeper's stdio MCP proxy ('npx @beeper/mcp-remote') as a tunnel
       server ('sealgate-stdiod server add', which requests admin approval).
    5. Prime the Beeper OAuth grant by driving one MCP handshake through the
       proxy, so the approval prompt fires now instead of at first daemon spawn.
    6. Install SealGate's agent skill for the AI agents on this PC
       ('sealgate-stdiod setup install-skills'; skip it with --no-skills).

  What still needs a human (each one printed with the exact action):
    A. Sign in to Beeper, enable MCP (Settings > Developers > MCP) so :23373
       answers, and link WhatsApp / Telegram / etc. in the Beeper app.
    B. Approve the submitted 'beeper' server in the SealGate dashboard, if the
       deployment queues submissions.
    C. Approve the Beeper OAuth prompt when step 5 raises it.

  Layout on disk (all per-user, no admin):
    %LOCALAPPDATA%\Programs\sealgate-stdiod\sealgate-stdiod.exe
    %LOCALAPPDATA%\Programs\sealgate-stdiod\runtimes\node\   (node, npm, npx)
    %USERPROFILE%\.config\sealgate-stdiod\config.toml         (credential)
    %USERPROFILE%\.config\sealgate-stdiod\state.json          (daemon state)
  The daemon resolves npx from '<exe dir>\runtimes\node' by itself, so the
  Scheduled Task works even before a new shell picks up the PATH change. Both
  directories are also added to the user PATH for the user's own shells.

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
# and nodejs.org refuse.
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch {}

# Keep sealgate-stdiod (anyhow) from spilling a Rust backtrace on expected
# failures; its exit codes are translated into actionable messages here.
if (-not $env:RUST_BACKTRACE) { $env:RUST_BACKTRACE = '0' }
if (-not $env:RUST_LIB_BACKTRACE) { $env:RUST_LIB_BACKTRACE = '0' }

# ---------------------------------------------------------------------------
# Defaults (every one overridable by flag or environment variable)
# ---------------------------------------------------------------------------
# A SealGate deployment serving this script (GET <dashboard>/install.ps1) fills
# these in with its own address and stdiod profile name, so that copy installs
# for it with no flags. The copy on GitHub keeps them unfilled and the
# defaults below apply.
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
$script:SERVER_NAME = if ($env:SERVER_NAME) { $env:SERVER_NAME } else { 'beeper' }
$script:DEVICE_LABEL = if ($env:DEVICE_LABEL) { $env:DEVICE_LABEL } elseif ($env:COMPUTERNAME) { $env:COMPUTERNAME } else { 'my-pc' }
$script:MCP_PKG = if ($env:MCP_PKG) { $env:MCP_PKG } else { '@beeper/mcp-remote' }
$script:NODE_VERSION = if ($env:NODE_VERSION) { $env:NODE_VERSION } else { '' }
$script:NODE_VERSION_FALLBACK = 'v24.20.0'
$script:OAUTH_WAIT = if ($env:OAUTH_WAIT) { [int]$env:OAUTH_WAIT } else { 120 }
$script:BEEPER_WAIT = if ($env:BEEPER_WAIT) { [int]$env:BEEPER_WAIT } else { 30 }
$script:CONNECT_WAIT = if ($env:CONNECT_WAIT) { [int]$env:CONNECT_WAIT } else { 45 }
$script:STDIOD_REPO = if ($env:STDIOD_REPO) { $env:STDIOD_REPO } else { 'Edison-Watch/app' }
$script:STDIOD_TAG = if ($env:STDIOD_TAG) { $env:STDIOD_TAG } else { '' }
$script:STDIOD_CHANNEL_SET = [bool]$env:STDIOD_PRERELEASE
$script:STDIOD_PRERELEASE = ($env:STDIOD_PRERELEASE -eq '1')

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
$script:NO_PREAUTH = $false
# SEALGATE_SKIP_SKILLS asks the same as --no-skills, read as the daemon reads
# it. The script must still record it (Save-SkillOptOut): the supervised
# daemon does not inherit this environment.
$script:NO_SKILLS = [bool]$env:SEALGATE_SKIP_SKILLS -and (@('', '0', 'false') -notcontains $env:SEALGATE_SKIP_SKILLS.Trim().ToLower())
$script:BEEPER_READY = $false
$script:STDIOD_CONNECTED = $false
$script:MCP_ENDPOINT = ''
$script:STDIOD_CRED_STATE = ''

$script:PROG = 'install-beeper.ps1'
$script:SCRIPT_URL = if ($script:BAKED_SCRIPT_URL) { $script:BAKED_SCRIPT_URL } else { "https://raw.githubusercontent.com/$($script:STDIOD_REPO)/main/crates/stdiod/scripts/install-beeper.ps1" }
# Per-user install root. The daemon looks for npx in '<exe dir>\runtimes\node'
# on its own (see proc.rs, bundled_runtime_dirs), so Node goes there.
$script:LOCALAPPDATA = if ($env:LOCALAPPDATA) { $env:LOCALAPPDATA } else { Join-Path $HOME 'AppData\Local' }
$script:INSTALL_DIR = Join-Path $script:LOCALAPPDATA 'Programs\sealgate-stdiod'
$script:NODE_DIR = Join-Path $script:INSTALL_DIR 'runtimes\node'
$script:STDIOD_EXE = Join-Path $script:INSTALL_DIR 'sealgate-stdiod.exe'
$script:HOME_DIR = if ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME }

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
        Die 'this installer is for Windows' 'on macOS or Linux run install-beeper.sh: curl -fsSL https://raw.githubusercontent.com/Edison-Watch/app/main/crates/stdiod/scripts/install-beeper.sh | bash -s -- install'
    }
}

# Machine architecture as the release/Node token: x64 or arm64. Reads the OS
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
            '--node-version' { $script:NODE_VERSION = Get-FlagValue $List $i $a; $n = 2 }
            '--oauth-wait' { $script:OAUTH_WAIT = [int](Get-FlagValue $List $i $a); $n = 2 }
            '--beeper-wait' { $script:BEEPER_WAIT = [int](Get-FlagValue $List $i $a); $n = 2 }
            '--no-open' { $script:NO_OPEN = $true }
            '--relogin' { $script:RELOGIN = $true }
            '--new-device' { $script:NEW_DEVICE = $true; $script:RELOGIN = $true }
            '--no-preauth' { $script:NO_PREAUTH = $true }
            '--no-skills' { $script:NO_SKILLS = $true }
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
function Get-Text([string]$Url, [int]$TimeoutSec = 20) {
    $r = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec $TimeoutSec
    if ($r.Content -is [byte[]]) { return [System.Text.Encoding]::UTF8.GetString($r.Content) }
    return [string]$r.Content
}

# Download to a file; $false on any failure (the caller decides what it means).
function Get-File([string]$Url, [string]$Dest, [int]$TimeoutSec = 300) {
    try {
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

# True when a URL answers with any HTTP status (a 404 still means something is
# listening); false on connection failure or timeout.
function Test-HttpListening([string]$Url, [int]$TimeoutMs = 2000) {
    try {
        $req = [System.Net.HttpWebRequest]::Create($Url)
        $req.Timeout = $TimeoutMs
        $req.ReadWriteTimeout = $TimeoutMs
        $req.AllowAutoRedirect = $false
        $resp = $req.GetResponse()
        $resp.Close()
        return $true
    } catch [System.Net.WebException] {
        return ($null -ne $_.Exception.Response)
    } catch {
        return $false
    }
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
# Step 1: prerequisites
# ---------------------------------------------------------------------------
# node/npx comes from the official Node.js zip, unpacked into the daemon's own
# runtimes folder. No installer, no admin, no MSI: the daemon finds it there by
# itself, and the folder is added to the user PATH for their shells.

# Newest Node.js LTS tag (e.g. v24.20.0) from nodejs.org; '' on failure.
function Get-LatestNodeLts {
    try {
        $list = Invoke-RestMethod -Uri 'https://nodejs.org/dist/index.json' -UseBasicParsing -TimeoutSec 15
        foreach ($rel in $list) {
            if ($rel.lts -and ($rel.lts -ne $false)) { return [string]$rel.version }
        }
    } catch {
        Vlog "nodejs.org listing unreachable: $($_.Exception.Message)"
    }
    return ''
}

# Download + verify + unpack the official Node.js build. $false on any
# recoverable miss so the caller can print the manual step. A checksum
# MISMATCH is never recoverable and dies on the spot.
function Install-NodeUserspace {
    $arch = Get-Arch
    if (-not $arch) { Info "no official Node.js build for this architecture ($env:PROCESSOR_ARCHITECTURE)"; return $false }
    $ver = $script:NODE_VERSION
    if (-not $ver) { $ver = Get-LatestNodeLts }
    if (-not $ver) { $ver = $script:NODE_VERSION_FALLBACK }
    $name = "node-$ver-win-$arch"
    $zip = "$name.zip"
    $base = "https://nodejs.org/dist/$ver"
    Step "downloading Node.js $ver (win-$arch, per-user, no admin)"
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("install-beeper-node-" + [System.IO.Path]::GetRandomFileName())
    New-Item -ItemType Directory -Path $tmp -Force | Out-Null
    try {
        $zipPath = Join-Path $tmp $zip
        if (-not (Get-File "$base/$zip" $zipPath)) { Warn "could not download $zip from nodejs.org"; return $false }
        $sums = ''
        try { $sums = Get-Text "$base/SHASUMS256.txt" 60 } catch {}
        if (-not $sums) { Warn "could not download Node's SHASUMS256.txt; refusing the unverified zip"; return $false }
        $want = Find-ChecksumFor $sums $zip
        $got = Get-Sha256 $zipPath
        if (-not $want -or $want -ne $got) {
            $shown = if ($want) { $want } else { '<absent>' }
            Die "checksum mismatch for $zip (expected $shown, got $got)" "retry, or install Node yourself from https://nodejs.org and re-run: $($script:RERUN) install"
        }
        $extract = Join-Path $tmp 'x'
        Expand-Archive -Path $zipPath -DestinationPath $extract -Force
        $inner = Join-Path $extract $name
        if (-not (Test-Path (Join-Path $inner 'npx.cmd'))) { Warn "unexpected zip layout: $name\npx.cmd missing"; return $false }
        if (Test-Path $script:NODE_DIR) { Remove-Item $script:NODE_DIR -Recurse -Force }
        New-Item -ItemType Directory -Path (Split-Path $script:NODE_DIR -Parent) -Force | Out-Null
        Move-Item -Path $inner -Destination $script:NODE_DIR
    } finally {
        Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
    Add-UserPath $script:NODE_DIR
    if (-not (Test-Command 'npx.cmd')) { Warn 'Node unpacked but npx is still not on PATH'; return $false }
    Ok "installed Node.js $ver -> $($script:NODE_DIR) (node/npm/npx)"
    return $true
}

function Ensure-Node {
    if (Test-Command 'npx.cmd') { return }
    $fix = "install Node from https://nodejs.org, then re-run: $($script:RERUN) install"
    if ($script:DRY_RUN) {
        Info "dep 'npx' missing; would download the official Node.js LTS zip into $($script:NODE_DIR) (per-user, no admin)"
        return
    }
    if (-not $script:INSTALL_DEPS -and -not $script:INTERACTIVE) {
        Die "'npx' is not installed" "$fix, or re-run with --install-deps to fetch a per-user Node automatically"
    }
    if (-not (Confirm-Action "Node (npx) is missing. Download the official Node.js LTS build into $($script:NODE_DIR) now (no admin)?")) {
        Die "declined; 'npx' not installed" $fix
    }
    if (Install-NodeUserspace) { return }
    Die 'could not install Node (npx)' "$fix, or pin a version with NODE_VERSION=vX.Y.Z (e.g. $($script:NODE_VERSION_FALLBACK)) and re-run"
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
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("install-beeper-stdiod-" + [System.IO.Path]::GetRandomFileName())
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
# Updates (same model as install-beeper.sh; see its "Updates" section)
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

# The desktop app's install folders: SEALGATE_APP_PATHS (';'-separated) when
# set, which replaces the rest (for tests, and an app kept elsewhere); else
# where its uninstall entries say it went (the setup lets a person choose the
# folder), then the per-user and per-machine defaults.
function Get-SealGateAppDirs {
    if ($null -ne $env:SEALGATE_APP_PATHS) { return @($env:SEALGATE_APP_PATHS -split ';' | Where-Object { $_ }) }
    $dirs = @()
    foreach ($key in 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*',
                     'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*',
                     'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*') {
        try {
            Get-ItemProperty -Path $key -ErrorAction Stop |
                Where-Object { $_.PSObject.Properties['DisplayName'] -and [string]$_.DisplayName -like 'SealGate*' -and $_.PSObject.Properties['InstallLocation'] -and $_.InstallLocation } |
                ForEach-Object { $dirs += ([string]$_.InstallLocation).Trim('"') }
        } catch { }
    }
    $dirs += (Join-Path $script:LOCALAPPDATA 'Programs\SealGate')
    if ($env:ProgramFiles) { $dirs += (Join-Path $env:ProgramFiles 'SealGate') }
    return $dirs
}

# Every place a sealgate-stdiod.exe can be on this machine, most authoritative
# first (unchecked; some may not exist):
#   1. the exe the Scheduled Task runs: that daemon is the one in charge
#   2. the first one on PATH
#   3. the install records stdiod keeps (installs\*.json, the desktop app's
#      first, then each profile's install-receipt.json)
#   4. the desktop app (resources\bin\sealgate-stdiod.exe in its install folder)
#   5. this script's own, which the Windows setup program shares
# The desktop app keeps its daemon inside its install folder, never on PATH,
# so a PATH-only lookup missed it: install then downloaded a second daemon,
# pointed the Scheduled Task at it and signed the machine in as a new device.
function Get-StdiodCandidates {
    $c = @()
    $c += (Get-StdiodSupervisedExe).Trim('"')
    $cmd = Get-Command 'sealgate-stdiod' -ErrorAction SilentlyContinue
    if ($cmd) { $c += [string]$cmd.Source }
    $root = Get-StdiodRoot
    $receipts = @(Join-Path $root 'installs\desktop.json')
    foreach ($glob in 'installs\*.json', 'profiles\*\install-receipt.json') {
        $receipts += @(Get-ChildItem -Path (Join-Path $root $glob) -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
    }
    $receipts += (Join-Path $root 'install-receipt.json')
    foreach ($r in $receipts) {
        try { $b = [string](Get-Content -Raw -LiteralPath $r -ErrorAction Stop | ConvertFrom-Json).bin; if ($b) { $c += $b } } catch { }
    }
    foreach ($d in (Get-SealGateAppDirs)) { $c += (Join-Path $d 'resources\bin\sealgate-stdiod.exe') }
    $c += $script:STDIOD_EXE
    return $c
}

# The first candidate that is a file, or ''.
function Find-Stdiod {
    foreach ($c in (Get-StdiodCandidates)) {
        if ($c -and (Test-Path -LiteralPath $c -PathType Leaf)) { return $c }
    }
    return ''
}

# Put the daemon Find-Stdiod picked first on PATH, so every 'sealgate-stdiod'
# this script runs (and Get-Command, for owner and version) is that one.
function Use-FoundStdiod {
    $exe = Find-Stdiod
    if (-not $exe) { return }
    $cmd = Get-Command 'sealgate-stdiod' -ErrorAction SilentlyContinue
    if ($cmd -and ([string]$cmd.Source -ieq $exe)) { return }
    $env:Path = "$(Split-Path -Parent $exe);$env:Path"
    Vlog "using the daemon at $exe"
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
        'installer' { return "run: $($script:RERUN) update (or a newer SealGate Beeper for ChatGPT or SealGate Gateway setup program)" }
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
    Ensure-Node
    Ensure-StdiodBin
    if ($script:DRY_RUN) { Info 'deps: preview only (nothing was installed)' } else { Ok 'npx and sealgate-stdiod present' }
}

# ---------------------------------------------------------------------------
# Step A: Beeper Desktop app + its MCP endpoint
# ---------------------------------------------------------------------------
function Test-LoopbackUrl([string]$Url) {
    try { $h = ([System.Uri]$Url).Host } catch { return $false }
    return ($h -in @('127.0.0.1', 'localhost', '::1', '[::1]'))
}

# The first reachable Beeper Desktop API base URL, or ''. The app answers on
# 127.0.0.1:23373 by default; it may also bind IPv6 or scan 23373-23378.
# BEEPER_API_URL overrides the probe (loopback only).
function Get-BeeperApiBase {
    $wk = '/.well-known/oauth-authorization-server'
    if ($env:BEEPER_API_URL) {
        if (Test-LoopbackUrl $env:BEEPER_API_URL) {
            if (Test-HttpListening "$($env:BEEPER_API_URL)$wk" 3000) { return $env:BEEPER_API_URL }
        } else {
            Warn "ignoring non-loopback BEEPER_API_URL ($($env:BEEPER_API_URL)); the Beeper Client API is local-only"
        }
    }
    foreach ($h in @('127.0.0.1', 'localhost', '[::1]')) {
        foreach ($p in 23373..23378) {
            $url = "http://${h}:$p"
            if (Test-HttpListening "$url$wk" 1500) { return $url }
        }
    }
    return ''
}

# Sets MCP_ENDPOINT (the full /v0/mcp URL) when Beeper answers on a base other
# than the proxy's built-in default, so the proxy must be told where to go.
function Resolve-McpEndpoint {
    $script:MCP_ENDPOINT = ''
    $base = Get-BeeperApiBase
    if (-not $base) { return }
    if ($base -notin @('http://127.0.0.1:23373', 'http://localhost:23373')) { $script:MCP_ENDPOINT = "$base/v0/mcp" }
}

# Installed Beeper Desktop exe, or ''. The per-user NSIS installer records
# itself under HKCU Uninstall with DisplayIcon pointing at the exe; the known
# install folders are a fallback for a registry entry that names no icon.
function Get-BeeperDesktopExe {
    $roots = @(
        'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
    )
    foreach ($root in $roots) {
        $keys = @(Get-ChildItem -Path $root -ErrorAction SilentlyContinue)
        foreach ($k in $keys) {
            $p = Get-ItemProperty -Path $k.PSPath -ErrorAction SilentlyContinue
            if (-not $p -or -not $p.DisplayName -or $p.DisplayName -notlike 'Beeper*') { continue }
            if ($p.DisplayIcon) {
                $icon = ([string]$p.DisplayIcon) -replace ',\s*-?\d+$', ''
                $icon = $icon.Trim('"')
                if ($icon -like '*.exe' -and (Test-Path $icon)) { return $icon }
            }
            if ($p.InstallLocation) {
                $hit = Get-ChildItem -Path $p.InstallLocation -Filter 'Beeper*.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
                if ($hit) { return $hit.FullName }
            }
        }
    }
    $programs = Join-Path $script:LOCALAPPDATA 'Programs'
    foreach ($dir in @(Get-ChildItem -Path $programs -Directory -Filter '*beeper*' -ErrorAction SilentlyContinue)) {
        $hit = Get-ChildItem -Path $dir.FullName -Filter 'Beeper*.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($hit) { return $hit.FullName }
    }
    return ''
}

# Beeper's own download link for a Windows architecture; it redirects to the
# newest stable build. Used on ARM64, where winget's Beeper.Beeper package lists
# only an x64 installer and so installs the x64 build under emulation.
$script:BEEPER_DOWNLOAD = 'https://api.beeper.com/desktop/download/windows/{0}/stable/com.automattic.beeper.desktop'
# Who signs Beeper's installers. The direct download has no checksum to verify,
# so the Authenticode signature stands in for winget's. Beeper signs through
# Microsoft's signing service, whose certificates last three days with a new key
# each time, so no certificate or key can be pinned. What stays the same is the
# identity EKU Microsoft puts in every certificate it issues to this verified
# publisher: that is the pin, with the publisher's name and issuer checked
# exactly beside it.
$script:BEEPER_IDENTITY_EKU = '1.3.6.1.4.1.311.97.957952903.505523381.893587982.878473517'
$script:BEEPER_PUBLISHER = 'Automattic Inc.'

# The fields of a distinguished name, by attribute (CN, O, ...), read one per
# relative name rather than by substring.
function Get-DnFields($Name) {
    $fields = @{}
    foreach ($line in ($Name.Format($true) -split "\r?\n")) {
        $i = $line.IndexOf('=')
        if ($i -gt 0) { $fields[$line.Substring(0, $i).Trim()] = $line.Substring($i + 1).Trim().Trim('"') }
    }
    return $fields
}

# Why $Cert is not Beeper's signing certificate, or '' when it is.
function Test-BeeperSigner($Cert) {
    if (-not $Cert) { return 'no signer certificate' }
    $ekus = @($Cert.Extensions | Where-Object { $_.Oid.Value -eq '2.5.29.37' } |
        ForEach-Object { $_.EnhancedKeyUsages } | ForEach-Object { $_.Value })
    if ($ekus -notcontains $script:BEEPER_IDENTITY_EKU) { return "not Beeper's publisher identity: $($Cert.Subject)" }
    $subject = Get-DnFields $Cert.SubjectName
    if ($subject['O'] -ne $script:BEEPER_PUBLISHER -or $subject['CN'] -ne $script:BEEPER_PUBLISHER) {
        return "publisher is not exactly $($script:BEEPER_PUBLISHER): $($Cert.Subject)"
    }
    $issuer = Get-DnFields $Cert.IssuerName
    if ($issuer['O'] -ne 'Microsoft Corporation' -or -not ([string]$issuer['CN']).StartsWith('Microsoft ID Verified CS ')) {
        return "not issued by Microsoft's signing service: $($Cert.Issuer)"
    }
    return ''
}

# The architecture an exe was built for, read from its PE header: x64, arm64,
# x86, or '' when the file cannot be read.
function Get-ExeArch([string]$Path) {
    $machine = 0
    try {
        $fs = [System.IO.File]::OpenRead($Path)
        try {
            $br = New-Object System.IO.BinaryReader($fs)
            $fs.Position = 0x3C
            $fs.Position = $br.ReadInt32() + 4
            $machine = $br.ReadUInt16()
        } finally { $fs.Dispose() }
    } catch { return '' }
    switch ($machine) {
        0x8664 { return 'x64' }
        0xAA64 { return 'arm64' }
        0x14C { return 'x86' }
    }
    return ''
}

# Offer to install Beeper Desktop: via winget (the package is Beeper.Beeper), or
# on ARM64 from Beeper's own download, since winget has only the x64 build.
# Shared consent model, NON-FATAL throughout: install can still wire the whole
# SealGate side with Beeper absent, so every failure path prints the manual
# action and returns $false instead of dying.
function Install-BeeperDesktop {
    $arm = (Get-Arch) -eq 'arm64'
    $how = if ($arm) { "the native ARM64 build from beeper.com" } else { 'winget install --id Beeper.Beeper -e' }
    $fix = if ($arm) {
        "install Beeper Desktop for ARM: $($script:BEEPER_DOWNLOAD -f 'arm64')"
    } else {
        'install Beeper Desktop: winget install --id Beeper.Beeper -e   (or https://www.beeper.com/download)'
    }
    if (-not ($script:INSTALL_DEPS -or $script:INTERACTIVE) -or -not ($script:ASSUME_YES -or $script:INTERACTIVE)) {
        Todo "$fix, then re-run: $($script:RERUN) install"
        return $false
    }
    if (-not (Confirm-Action "Beeper Desktop is not installed. Install it now ($how)?")) {
        Todo "$fix, then re-run: $($script:RERUN) install"
        return $false
    }
    if ($arm) { return (Install-BeeperDesktopDirect 'arm64' $fix) }
    if (-not (Test-Command 'winget')) {
        Warn 'winget is not available on this machine; cannot auto-install Beeper Desktop'
        Todo 'download it from https://www.beeper.com/download, install it, then re-run'
        return $false
    }
    Step 'installing Beeper Desktop via: winget install --id Beeper.Beeper -e'
    $out = Invoke-Native 'winget' @('install', '--id', 'Beeper.Beeper', '-e', '--silent', '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity')
    if ($script:LastRc -ne 0) {
        Warn "winget install failed (exit $($script:LastRc))"
        if ($out) { Info "winget said: $(($out -split "`n" | Select-Object -Last 2) -join ' ')" }
        Todo $fix
        return $false
    }
    $app = Get-BeeperDesktopExe
    if (-not $app) {
        Warn 'winget reported success but Beeper Desktop was not found afterwards'
        Todo "reinstall it: winget install --id Beeper.Beeper -e --force   (or https://www.beeper.com/download)"
        return $false
    }
    Ok "installed Beeper Desktop: $app"
    Set-InstalledBeeperMark
    return $true
}

# Download Beeper's installer for $Arch, check it is signed by Beeper, and run
# it silently (a per-user NSIS installer: no admin, lands in %LOCALAPPDATA%).
function Install-BeeperDesktopDirect([string]$Arch, [string]$Fix) {
    $url = $script:BEEPER_DOWNLOAD -f $Arch
    Step "installing Beeper Desktop ($Arch) from $url"
    $setup = Join-Path ([System.IO.Path]::GetTempPath()) ("beeper-setup-" + [guid]::NewGuid().ToString('N') + '.exe')
    try {
        if (-not (Get-File $url $setup)) {
            Warn 'could not download the Beeper installer'
            Todo $Fix
            return $false
        }
        # Both of these throw under 'Stop' (an unreadable file; a launch that
        # antivirus or a cancelled prompt refuses), and this step must fail soft.
        try {
            $sig = Get-AuthenticodeSignature -FilePath $setup
            $why = if ($sig.Status -ne 'Valid') { "signature: $($sig.Status)" } else { Test-BeeperSigner $sig.SignerCertificate }
        } catch {
            $why = "could not read its signature: $($_.Exception.Message)"
        }
        if ($why) {
            Warn "the downloaded installer is not signed by Beeper ($why); not running it"
            Todo $Fix
            return $false
        }
        try {
            $proc = Start-Process -FilePath $setup -ArgumentList '/S' -Wait -PassThru
        } catch {
            Warn "could not start the Beeper installer: $($_.Exception.Message)"
            Todo $Fix
            return $false
        }
        if ($proc.ExitCode -ne 0) {
            Warn "the Beeper installer failed (exit $($proc.ExitCode))"
            Todo $Fix
            return $false
        }
    } finally {
        Remove-Item -Path $setup -Force -ErrorAction SilentlyContinue
    }
    $app = Get-BeeperDesktopExe
    if (-not $app) {
        Warn 'the Beeper installer finished but Beeper Desktop was not found afterwards'
        Todo $Fix
        return $false
    }
    # The signature proves it is Beeper's, not which build: the installer is
    # an x86 stub either way, so the installed app is what can be checked.
    $built = Get-ExeArch $app
    if ($built -ne $Arch) {
        Warn "installed Beeper Desktop is the $built build, not $Arch"
        Todo $Fix
        return $false
    }
    Ok "installed Beeper Desktop ($Arch): $app"
    Set-InstalledBeeperMark
    return $true
}

# Poll the Beeper client API for up to N seconds; the base URL, or ''.
function Wait-BeeperApi([int]$Seconds) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $deadline) {
        $base = Get-BeeperApiBase
        if ($base) { return $base }
        Start-Sleep -Seconds 2
    }
    return ''
}

# A console to ask on. `irm ... | iex` keeps the console's input; a CI or agent
# run has it redirected, and then nothing can answer.
function Test-CanAsk {
    if ($script:DRY_RUN) { return $false }
    try { return -not [Console]::IsInputRedirected } catch { return $false }
}

# Start Beeper with its output in temp files. Electron writes its logs to the
# console that started it when nothing is redirected, which floods this window.
#
# Start-Process -RedirectStandard* is only the fallback for that: it starts the child
# with handle inheritance on, and the child then gets every inheritable handle
# this process holds, not only stdin/stdout/stderr. When the script's output
# goes through a pipe (a wrapper, the CI tests), Beeper keeps a copy of that
# pipe, and the reader waits until Beeper exits. Clearing the inherit flag on
# the three std handles does not stop that, because other copies stay
# inheritable. So the launch calls CreateProcess with an explicit handle list:
# Beeper inherits the two log files and NUL for stdin, and nothing else.
# ELECTRON_NO_ATTACH_CONSOLE (child only) also stops Electron from attaching
# to this console. Returns the new process id.
$script:LAUNCH_SRC = @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;

namespace SealGate {
public static class Launch {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct STARTUPINFO {
        public int cb; public string lpReserved; public string lpDesktop; public string lpTitle;
        public int dwX; public int dwY; public int dwXSize; public int dwYSize;
        public int dwXCountChars; public int dwYCountChars; public int dwFillAttribute; public int dwFlags;
        public short wShowWindow; public short cbReserved2; public IntPtr lpReserved2;
        public IntPtr hStdInput; public IntPtr hStdOutput; public IntPtr hStdError;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct STARTUPINFOEX { public STARTUPINFO StartupInfo; public IntPtr lpAttributeList; }
    [StructLayout(LayoutKind.Sequential)]
    struct PROCESS_INFORMATION { public IntPtr hProcess; public IntPtr hThread; public int dwProcessId; public int dwThreadId; }
    [StructLayout(LayoutKind.Sequential)]
    struct SECURITY_ATTRIBUTES { public int nLength; public IntPtr lpSecurityDescriptor; public int bInheritHandle; }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr CreateFileW(string name, uint access, uint share, ref SECURITY_ATTRIBUTES sa, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool InitializeProcThreadAttributeList(IntPtr list, int count, int flags, ref IntPtr size);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool UpdateProcThreadAttribute(IntPtr list, uint flags, IntPtr attribute, IntPtr value, IntPtr size, IntPtr prev, IntPtr retSize);
    [DllImport("kernel32.dll")]
    static extern void DeleteProcThreadAttributeList(IntPtr list);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool CreateProcessW(string app, StringBuilder cmd, IntPtr pa, IntPtr ta, bool inherit, uint flags, IntPtr env, string cwd, ref STARTUPINFOEX si, out PROCESS_INFORMATION pi);
    [DllImport("kernel32.dll")]
    static extern bool CloseHandle(IntPtr h);

    static IntPtr Open(string path, bool write) {
        SECURITY_ATTRIBUTES sa = new SECURITY_ATTRIBUTES();
        sa.nLength = Marshal.SizeOf(typeof(SECURITY_ATTRIBUTES));
        sa.bInheritHandle = 1;
        // GENERIC_WRITE + CREATE_ALWAYS for a log, GENERIC_READ + OPEN_EXISTING for NUL;
        // shared read/write/delete so the logs can be read and cleaned up while Beeper runs.
        IntPtr h = CreateFileW(path, write ? 0x40000000u : 0x80000000u, 7, ref sa, write ? 2u : 3u, 0x80, IntPtr.Zero);
        if (h == new IntPtr(-1)) { throw new Win32Exception(Marshal.GetLastWin32Error(), "open " + path); }
        return h;
    }

    public static int Start(string app, string cmdLine, string cwd, string outLog, string errLog) {
        IntPtr hin = IntPtr.Zero, hout = IntPtr.Zero, herr = IntPtr.Zero, list = IntPtr.Zero, handles = IntPtr.Zero;
        bool listReady = false;
        try {
            hin = Open("NUL", false);
            hout = Open(outLog, true);
            herr = Open(errLog, true);
            IntPtr size = IntPtr.Zero;
            InitializeProcThreadAttributeList(IntPtr.Zero, 1, 0, ref size);
            list = Marshal.AllocHGlobal(size);
            if (!InitializeProcThreadAttributeList(list, 1, 0, ref size)) { throw new Win32Exception(Marshal.GetLastWin32Error(), "InitializeProcThreadAttributeList"); }
            listReady = true;
            handles = Marshal.AllocHGlobal(IntPtr.Size * 3);
            Marshal.WriteIntPtr(handles, 0, hin);
            Marshal.WriteIntPtr(handles, IntPtr.Size, hout);
            Marshal.WriteIntPtr(handles, IntPtr.Size * 2, herr);
            // PROC_THREAD_ATTRIBUTE_HANDLE_LIST: the only handles the child inherits.
            if (!UpdateProcThreadAttribute(list, 0, new IntPtr(0x20002), handles, new IntPtr(IntPtr.Size * 3), IntPtr.Zero, IntPtr.Zero)) {
                throw new Win32Exception(Marshal.GetLastWin32Error(), "UpdateProcThreadAttribute");
            }
            STARTUPINFOEX si = new STARTUPINFOEX();
            si.StartupInfo.cb = Marshal.SizeOf(typeof(STARTUPINFOEX));
            si.StartupInfo.dwFlags = 0x100; // STARTF_USESTDHANDLES
            si.StartupInfo.hStdInput = hin;
            si.StartupInfo.hStdOutput = hout;
            si.StartupInfo.hStdError = herr;
            si.lpAttributeList = list;
            PROCESS_INFORMATION pi;
            // EXTENDED_STARTUPINFO_PRESENT | CREATE_NO_WINDOW (a console app gets no
            // window and none of this console; a GUI app ignores the flag).
            if (!CreateProcessW(app, new StringBuilder(cmdLine), IntPtr.Zero, IntPtr.Zero, true, 0x00080000u | 0x08000000u, IntPtr.Zero, cwd, ref si, out pi)) {
                throw new Win32Exception(Marshal.GetLastWin32Error(), "CreateProcess " + app);
            }
            CloseHandle(pi.hThread);
            CloseHandle(pi.hProcess);
            return pi.dwProcessId;
        } finally {
            if (listReady) { DeleteProcThreadAttributeList(list); }
            if (list != IntPtr.Zero) { Marshal.FreeHGlobal(list); }
            if (handles != IntPtr.Zero) { Marshal.FreeHGlobal(handles); }
            if (hin != IntPtr.Zero) { CloseHandle(hin); }
            if (hout != IntPtr.Zero) { CloseHandle(hout); }
            if (herr != IntPtr.Zero) { CloseHandle(herr); }
        }
    }
}
}
'@

# One argument for a Windows command line: quoted when it has a space, a tab
# or a quote, with backslashes before a quote doubled (CommandLineToArgvW rules).
function ConvertTo-CmdLineArg([string]$Arg) {
    if ($Arg -and $Arg -notmatch '[\s"]') { return $Arg }
    $q = [regex]::Replace($Arg, '(\\*)"', { param($m) $m.Groups[1].Value + $m.Groups[1].Value + '\"' })
    $q = [regex]::Replace($q, '(\\+)$', { param($m) $m.Groups[1].Value + $m.Groups[1].Value })
    return '"' + $q + '"'
}

# $Arguments is for the CI tests, which start a stand-in in Beeper's place.
function Start-BeeperDesktop([string]$App, [string[]]$Arguments = @()) {
    $log = Join-Path ([System.IO.Path]::GetTempPath()) ('sealgate-beeper-' + [System.IO.Path]::GetRandomFileName())
    $prevAttach = $env:ELECTRON_NO_ATTACH_CONSOLE
    $env:ELECTRON_NO_ATTACH_CONSOLE = '1'
    try {
        $native = $true
        try {
            if (-not ('SealGate.Launch' -as [type])) { Add-Type -TypeDefinition $script:LAUNCH_SRC }
        } catch {
            $native = $false
            Vlog "could not load the launcher ($($_.Exception.Message)); starting Beeper through Start-Process"
        }
        if ($native) {
            $cmd = (@($App) + @($Arguments) | ForEach-Object { ConvertTo-CmdLineArg $_ }) -join ' '
            $id = [SealGate.Launch]::Start($App, $cmd, (Split-Path -Parent $App), "$log.out.log", "$log.err.log")
            Vlog "started $App (pid $id), output in $log.out.log / $log.err.log"
            return $id
        }
        # Constrained language mode has no Add-Type. Beeper's output still
        # goes to the files, never to this window. The cost: Beeper may then
        # hold a pipe this script writes to, so a wrapper reading the output
        # through a pipe waits for Beeper. A terminal run is not affected.
        $sp = @{ FilePath = $App; RedirectStandardOutput = "$log.out.log"; RedirectStandardError = "$log.err.log"; PassThru = $true; ErrorAction = 'Stop' }
        if ($Arguments.Count) { $sp.ArgumentList = $Arguments }
        $p = Start-Process @sp
        Vlog "started $App (pid $($p.Id)), output in $log.out.log / $log.err.log"
        return $p.Id
    } finally {
        if ($null -eq $prevAttach) { Remove-Item Env:ELECTRON_NO_ATTACH_CONSOLE -ErrorAction SilentlyContinue } else { $env:ELECTRON_NO_ATTACH_CONSOLE = $prevAttach }
    }
}

# Close Beeper Desktop ($App, its exe), wait for it to be gone, and start it
# again. A request made during Beeper's first-run setup never shows, and only a
# fresh start clears it. Waiting matters: Beeper refuses to start while the old
# instance is still exiting.
function Restart-BeeperDesktop([string]$App) {
    Info 'restarting Beeper'
    $name = [System.IO.Path]::GetFileNameWithoutExtension($App)
    Stop-Process -Name $name -Force -ErrorAction SilentlyContinue
    for ($i = 0; $i -lt 20; $i++) {
        if (-not (Get-Process -Name $name -ErrorAction SilentlyContinue)) { break }
        Start-Sleep -Milliseconds 500
    }
    try { $null = Start-BeeperDesktop $App } catch { Warn "could not start Beeper: $($_.Exception.Message)" }
}

$script:PREAUTH_RETRIED = $false
$script:DAEMON_PAUSED = $false

# Record that SealGate installed Beeper, so "SealGate for Beeper"'s uninstaller
# offers to remove it ticked (SEALGATE_KEY in installer/windows/SealGateBeeper.iss).
function Set-InstalledBeeperMark {
    try {
        $key = 'HKCU:\Software\SealGate\Beeper'
        New-Item -Path $key -Force | Out-Null
        Set-ItemProperty -Path $key -Name 'InstalledBeeper' -Value '1'
    } catch { Vlog "could not record that Beeper was installed here: $($_.Exception.Message)" }
}

function Ensure-BeeperDesktop {
    Step 'Beeper Desktop'
    if ($script:DRY_RUN) {
        Info 'would look for Beeper Desktop in the per-user uninstall registry and %LOCALAPPDATA%\Programs'
        Info 'would probe 127.0.0.1:23373-23378 for the Beeper Client API'
        if ((Get-Arch) -eq 'arm64') {
            Info "if either is missing: would install the ARM64 build from $($script:BEEPER_DOWNLOAD -f 'arm64') (signed by Automattic) and open the app"
        } else {
            Info "if either is missing: would offer 'winget install --id Beeper.Beeper -e' and open the app"
        }
        return
    }
    $app = Get-BeeperDesktopExe
    if ($app) { Ok "app:        $app" } else { Warn 'app:        Beeper Desktop not found (registry, %LOCALAPPDATA%\Programs)' }
    # winget installs the x64 build even on ARM64, where it runs under
    # emulation and may not work. Left in place, but said.
    if ($app -and (Get-Arch) -eq 'arm64' -and (Get-ExeArch $app) -eq 'x64') {
        Warn 'app:        this is the x64 build of Beeper, running under emulation on an ARM PC'
        Todo "uninstall it and install the ARM64 build: $($script:BEEPER_DOWNLOAD -f 'arm64'), then re-run: $($script:RERUN) install"
    }
    $base = Get-BeeperApiBase
    if ($base) {
        Ok "client API: responding at $base"
        $script:BEEPER_READY = $true
        return
    }
    Warn 'client API: no response on 127.0.0.1:23373-23378'
    # Beeper creates this on its first start. Without it, this run is the
    # first, and Beeper's first-run setup will swallow SealGate's request.
    $fresh = -not (Test-Path (Join-Path $env:APPDATA 'BeeperTexts'))
    if (-not $app) {
        if (Install-BeeperDesktop) { $app = Get-BeeperDesktopExe }
    }
    if ($app -and $fresh -and (Test-CanAsk)) {
        Info "opening $app"
        try { $null = Start-BeeperDesktop $app } catch { Warn "could not start Beeper: $($_.Exception.Message)" }
        Todo 'finish setting up Beeper: sign in, then turn on Settings > Developers > MCP'
        $null = Read-Host "   press Enter here when that is done (Beeper restarts once so it can show SealGate's request)"
        Restart-BeeperDesktop $app
        Info 'waiting up to 60s for the client API'
        $base = Wait-BeeperApi 60
        if ($base) {
            Ok "client API: responding at $base"
            $script:BEEPER_READY = $true
            return
        }
    } elseif ($app) {
        Info "opening $app"
        $opened = $false
        try { $null = Start-BeeperDesktop $app; $opened = $true } catch { Warn "could not start Beeper: $($_.Exception.Message)" }
        if ($opened -and $script:BEEPER_WAIT -gt 0) {
            Info "waiting up to $($script:BEEPER_WAIT)s for the client API"
            $base = Wait-BeeperApi $script:BEEPER_WAIT
            if ($base) {
                Ok "client API: responding at $base"
                $script:BEEPER_READY = $true
                return
            }
        }
    }
    Todo 'in Beeper Desktop: sign in (create the account if needed), then enable Settings > Developers > MCP'
    Todo 'link the chats you want (WhatsApp / Telegram / ...) in Beeper'
    Info "once MCP is enabled, re-run '$($script:RERUN) install' (idempotent) or '$($script:RERUN) preauth' to finish the Beeper side"
    Info '@beeper/mcp-remote proxies this local Client API, so the Desktop app is all the daemon needs'
    Warn 'continuing to wire the SealGate side; the Beeper child stays idle until Beeper is reachable'
}

# ---------------------------------------------------------------------------
# Step 5 / C: prime the Beeper OAuth grant
# ---------------------------------------------------------------------------
# Read a file another process still has open for writing.
function Read-SharedFile([string]$Path) {
    if (-not (Test-Path $Path)) { return '' }
    try {
        $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            $sr = New-Object System.IO.StreamReader($fs)
            return $sr.ReadToEnd()
        } finally { $fs.Close() }
    } catch { return '' }
}

# The daemon's 'beeper' child may have started while the approval was pending.
# That child then defers to ours for the approval and freezes when ours exits,
# so every mount times out. Restarting the daemon gives it a fresh child that
# finds the approval already saved.
# The proxy skips its sign-in lock on Windows, so the daemon's own copy would
# sign in alongside the probe and take the browser's callback, leaving the
# probe's pop-up dead. Pause the daemon's task; Restart-DaemonAfterGrant starts it.
function Suspend-DaemonForGrant {
    $sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $task = $null
    foreach ($name in @("SealGate stdiod $sid", 'SealGate stdiod')) {
        $task = Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($task) { break }
    }
    if (-not $task) { return }
    $script:DAEMON_PAUSED = $true
    if ($task.State -eq 'Running') {
        Stop-ScheduledTask -InputObject $task -ErrorAction SilentlyContinue
        $i = 0
        while ($i -lt 60 -and (Get-ScheduledTask -TaskName $task.TaskName -TaskPath $task.TaskPath -ErrorAction SilentlyContinue).State -eq 'Running') {
            Start-Sleep -Milliseconds 250
            $i++
        }
        if ($i -ge 60) { Warn 'could not pause the daemon; if the Beeper pop-up does nothing, run preauth again' }
    }
    # Older daemons left their proxy running when stopped, still signing in.
    # Stop proxies whose parent is gone; one another app started is left alone.
    $all = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)
    $alive = @{}
    foreach ($p in $all) { $alive[[int]$p.ProcessId] = $true }
    foreach ($p in $all) {
        if ($p.CommandLine -like '*@beeper?mcp-remote*' -and -not $alive[[int]$p.ParentProcessId]) {
            $null = Invoke-Native 'taskkill' @('/PID', "$($p.ProcessId)", '/T', '/F')
        }
    }
}

function Restart-DaemonAfterGrant([switch]$Again) {
    if (-not (Test-Command 'sealgate-stdiod')) { return }
    # Skip only when no task is installed (exit 4). Exit 3 is not trusted: on a
    # non-English Windows the run state is unreadable and a live task reports 3,
    # while `restart` handles that case itself.
    $null = Invoke-Native 'sealgate-stdiod' @('status')
    if ($script:LastRc -eq 4) { return }
    $null = Invoke-Native 'sealgate-stdiod' @('restart')
    if ($script:LastRc -eq 0) {
        if ($Again) { Ok 'started the daemon again' } else { Ok 'restarted the daemon so it connects to Beeper with the approval' }
    } else {
        Warn 'could not restart the daemon'
        Todo 'run: sealgate-stdiod restart'
    }
}

# Ports browsers refuse to open (the Fetch spec's "bad ports") within the range
# the proxy picks its OAuth callback port from (3335-49150). The proxy derives
# the port from a hash of the Beeper URL, and http://127.0.0.1:23373/v0/mcp
# lands on 6669, so the browser never reaches the callback.
$script:BLOCKED_PORTS = @(3659, 4045, 4190, 5060, 5061, 6000, 6566, 6665, 6666, 6667, 6668, 6669, 6679, 6697, 10080)
# The proxy's own default; passing it explicitly keeps the same cached grant.
$script:DEFAULT_MCP_URL = 'http://localhost:23373/v0/mcp'

function Test-PortFree([int]$Port) {
    try {
        $l = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $Port)
        $l.Start(); $l.Stop(); return $true
    } catch { return $false }
}

# The first port after $Port a browser opens and nothing listens on.
function Get-SafeCallbackPort([int]$Port) {
    $p = $Port + 1
    while ($p -in $script:BLOCKED_PORTS -or -not (Test-PortFree $p)) { $p++ }
    return $p
}

# Start the proxy with one MCP initialize on stdin. $Port forces a callback
# port; 0 lets the proxy choose. npx is a .cmd shim, so it runs through cmd.exe;
# cmd also does the file redirection. Our end of stdin stays open while OAuth
# completes. BEEPER_DESKTOP_BASE_URL is dropped: the daemon's child runs
# without it, and a grant cached for another URL would not reach it.
function Start-OauthProbe([string]$OutFile, [string]$ErrFile, [int]$Port) {
    Set-Content -Path $OutFile -Value '' -NoNewline
    Set-Content -Path $ErrFile -Value '' -NoNewline
    $init = '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"install-beeper","version":"1.0.0"}}}'
    $line = "npx -y $($script:MCP_PKG)"
    if ($Port -gt 0) {
        $url = if ($script:MCP_ENDPOINT) { $script:MCP_ENDPOINT } else { $script:DEFAULT_MCP_URL }
        $line += " $url $Port"
    } elseif ($script:MCP_ENDPOINT) {
        $line += " $($script:MCP_ENDPOINT)"
    }
    $line += " 1>""$OutFile"" 2>""$ErrFile"""
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'cmd.exe'
    $psi.Arguments = "/d /s /c ""$line"""
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.CreateNoWindow = $true
    $null = $psi.EnvironmentVariables.Remove('BEEPER_DESKTOP_BASE_URL')
    $proc = [System.Diagnostics.Process]::Start($psi)
    $proc.StandardInput.WriteLine($init)
    $proc.StandardInput.Flush()
    return $proc
}

# Teardown: EOF on stdin winds the proxy down; the tree kill catches a child
# that ignores it.
function Stop-OauthProbe($Proc) {
    try { $Proc.StandardInput.Close() } catch {}
    Start-Sleep -Seconds 1
    if (-not $Proc.HasExited) { $null = Invoke-Native 'taskkill' @('/pid', "$($Proc.Id)", '/t', '/f') }
}

# Spawn the proxy, send one MCP initialize over stdio, and poll for a reply;
# the proxy only answers once the OAuth grant exists. Beeper raises its
# approve/deny prompt on the first connect and caches the grant for later
# spawns (same profile, so the daemon's child reuses it).
function Invoke-PrimeOauthGrant {
    Step 'Allow SealGate to use Beeper'
    if ($script:DRY_RUN) {
        Info "would run 'npx -y $($script:MCP_PKG)', send an MCP initialize, and wait up to $($script:OAUTH_WAIT)s for the grant"
        return
    }
    if (-not (Get-BeeperApiBase)) {
        Warn 'skipping: the Beeper Client API is not reachable, so there is nothing to authorize yet'
        Todo "once Beeper is running with MCP enabled, run: $($script:RERUN) preauth"
        return
    }
    Resolve-McpEndpoint
    if ($script:MCP_ENDPOINT) { Info "Beeper answers on a non-default port; pointing the proxy at $($script:MCP_ENDPOINT)" }
    if ($env:BEEPER_DESKTOP_BASE_URL) {
        Warn "ignoring BEEPER_DESKTOP_BASE_URL ($($env:BEEPER_DESKTOP_BASE_URL)): SealGate's background service should not use it"
        Todo 'remove it from your environment so the background service agrees with this step'
    }
    Suspend-DaemonForGrant
    $dir = Join-Path ([System.IO.Path]::GetTempPath()) ("install-beeper-" + [System.IO.Path]::GetRandomFileName())
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $outFile = Join-Path $dir 'out'
    $errFile = Join-Path $dir 'err'
    $proc = Start-OauthProbe $outFile $errFile 0
    $forced = 0
    Todo 'Beeper is opening a pop-up asking you to allow access. Click Allow.'
    Info "if you don't see the Beeper approval pop-up, check whether it is behind other windows"
    Info "waiting up to $($script:OAUTH_WAIT)s"
    $waited = 0
    $authUrl = ''
    $done = $false
    while ($waited -lt $script:OAUTH_WAIT) {
        if ((Read-SharedFile $outFile) -match '"result"') { $done = $true; break }
        # A callback port the browser blocks fails every time, so restart on
        # one it opens. The proxy then drops its old registration and keeps the
        # new port for later runs, the daemon's included.
        if ($forced -eq 0) {
            $m = [regex]::Match((Read-SharedFile $errFile), '(?:callback|client) port: (\d+)')
            if ($m.Success -and [int]$m.Groups[1].Value -in $script:BLOCKED_PORTS) {
                $port = [int]$m.Groups[1].Value
                $forced = Get-SafeCallbackPort $port
                Warn "Beeper's sign-in picked port $port, which browsers block; retrying on port $forced"
                Stop-OauthProbe $proc
                $proc = Start-OauthProbe $outFile $errFile $forced
                $authUrl = ''
            }
        }
        if ($proc.HasExited) { break }
        if ($waited -gt 0 -and $waited % 30 -eq 0) {
            Info "still waiting for you to click Allow in the Beeper pop-up ($($script:OAUTH_WAIT - $waited)s left)"
        }
        if (-not $authUrl) {
            $err = Read-SharedFile $errFile
            $m = [regex]::Match($err, 'https?://[^\s"'']*authorize[^\s"'']*')
            if ($m.Success) { $authUrl = $m.Value; Todo "no prompt? open this URL in a browser to approve: $authUrl" }
        }
        Start-Sleep -Seconds 1
        $waited++
    }
    if (-not $done -and (Read-SharedFile $outFile) -match '"result"') { $done = $true }
    Stop-OauthProbe $proc
    if ($done) {
        if ($waited -le 3 -and $forced -eq 0) { Ok 'MCP handshake completed immediately (grant already cached)' } else { Ok 'OAuth grant approved; the MCP handshake completed' }
        Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue
        Restart-DaemonAfterGrant
        return
    }
    # Beeper may have swallowed the request (its first-run setup does): a fresh
    # start shows it. Asked, not done: restarting closes the person's Beeper.
    $bapp = Get-BeeperDesktopExe
    if (-not $script:PREAUTH_RETRIED -and $bapp -and (Test-CanAsk)) {
        $ans = Read-Host '   Beeper did not show the request? Restart Beeper and ask again? [Y/n]'
        if ($ans -ne 'n' -and $ans -ne 'N') {
            Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue
            $script:PREAUTH_RETRIED = $true
            Restart-BeeperDesktop $bapp
            $null = Wait-BeeperApi 60
            Invoke-PrimeOauthGrant
            return
        }
    }
    if ($script:DAEMON_PAUSED) { Restart-DaemonAfterGrant -Again }
    Warn "you didn't allow access in Beeper within $($script:OAUTH_WAIT)s, so SealGate can't read your Beeper chats yet"
    Info 'the pop-up was probably hidden behind your other windows'
    Todo 'to try again, run this and click Allow when the pop-up appears:'
    Log ''
    Log "    $($script:RERUN) preauth"
    Log ''
    # The proxy's stderr ends in a stack trace; show its error lines, not frames.
    $errTail = Read-SharedFile $errFile
    if ($errTail) {
        $detail = @(($errTail -split "`n") | Where-Object { $_.Trim() -and $_ -notmatch '^\s*(at |\{|\}|[A-Za-z]+: undefined)' } | Select-Object -Last 2) -join ' '
        if ($detail) { Info "technical detail: $detail" }
    }
    Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue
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

# A browser sign-in saves client_access_token; the desktop app signs the
# daemon in with an API key (api_key). Either one is a sign-in; an empty value
# is none (the daemon ignores one too). TOML keys are case-sensitive; a string
# is "basic" or 'literal'.
function Test-StdiodLoggedIn {
    $f = Get-StdiodConfigPath
    return ((Test-Path $f) -and ((Get-Content -Path $f -Raw -ErrorAction SilentlyContinue) -cmatch '(?m)^\s*(client_access_token|api_key)\s*=\s*("[^"]+"|''[^'']+'')'))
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
            $keep = "use the general installer instead, which keeps ${Saved}: irm https://sealgate.ai/install-beeper.ps1 | iex"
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

# Wait for the daemon to register with the backend. Submitting a server before
# that answers with a 409 that looks exactly like a name conflict.
function Wait-StdiodConnected([int]$Seconds) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $deadline) {
        switch (Get-StdiodStateField 'connection_state') {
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
    # Recorded as this script's install for its profile, so uninstalling it
    # later leaves other SealGate installs (the desktop app, the setup
    # program, the other backend's script) and their profiles running.
    $installArgs = @('install')
    $profileArgs = @(Get-ProfileArgs)
    if ($profileArgs.Count) { $installArgs = $profileArgs + @('install', '--installer', "oneliner-$($script:SG_PROFILE)") }
    $rc = Invoke-Live 'sealgate-stdiod' $installArgs
    if ($rc -ne 0) {
        Die 'sealgate-stdiod install could not register the Scheduled Task' "the daemon registers a per-user logon task via schtasks (no admin needed). Run this from a normal signed-in user session (not a service or a bare WinRM shell), then re-run: $($script:RERUN) install"
    }
    Ok 'daemon installed and supervised'
    # 'install' recreates the task, but the old process (running from the exe
    # renamed aside) is only reliably gone after 'restart', which ends the task
    # and waits for it before starting the new exe.
    if ($script:STDIOD_UPGRADED) {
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
# Step 4: submit the Beeper stdio server for approval
# ---------------------------------------------------------------------------
function Get-StdiodUidSuffix {
    $uid = Get-StdiodConfigValue 'authenticated_user_id'
    if ($uid.Length -gt 3) { return $uid.Substring(0, 3) }
    return $uid
}

function Get-ServerAddArgs([string]$Name) {
    # --arg=VALUE form: clap rejects a hyphen-leading value in the space form.
    $a = @(Get-ProfileArgs) + @('server', 'add', $Name, '--display-name', 'Beeper', '--command', 'npx', '--arg=-y', "--arg=$($script:MCP_PKG)")
    if ($script:MCP_ENDPOINT) { $a += "--arg=$($script:MCP_ENDPOINT)" }
    return $a
}

function Test-NameTaken([string]$Out) { return ($Out -match '(?i)HTTP 409') }
function Test-AutoApproved([string]$Out) { return ($Out -match '(?i)auto-approved') }

function Submit-BeeperServer {
    Step 'Submitting the Beeper server'
    Resolve-McpEndpoint
    if ($script:MCP_ENDPOINT) { Info "Beeper answers on a non-default port; the server command includes $($script:MCP_ENDPOINT)" }
    if ($script:DRY_RUN) { $null = Invoke-Live 'sealgate-stdiod' (Get-ServerAddArgs $script:SERVER_NAME); return }

    $suffix = Get-StdiodUidSuffix
    $alt = ''
    if ($suffix) { $alt = "$($script:SERVER_NAME)-$suffix" }

    if (Test-ServerRegistered $script:SERVER_NAME) {
        Ok "server '$($script:SERVER_NAME)' is already approved and bound to this device"
        return
    }
    if ($alt -and (Test-ServerRegistered $alt)) {
        $script:SERVER_NAME = $alt
        Ok "server '$($script:SERVER_NAME)' is already approved and bound to this device"
        return
    }

    $tried = $script:SERVER_NAME
    $out = Invoke-Native 'sealgate-stdiod' (Get-ServerAddArgs $tried)
    $rc = $script:LastRc
    if ($out) { foreach ($l in ($out -split "`n")) { if ($l.Trim()) { Log $l } } }

    if ($rc -ne 0 -and (Test-NameTaken $out) -and $alt) {
        Warn "'$tried' is already taken on this backend; retrying as '$alt'"
        $tried = $alt
        $out = Invoke-Native 'sealgate-stdiod' (Get-ServerAddArgs $tried)
        $rc = $script:LastRc
        if ($out) { foreach ($l in ($out -split "`n")) { if ($l.Trim()) { Log $l } } }
    }

    if ($rc -ne 0) {
        if (Test-NameTaken $out) {
            Ok "a request for '$tried' already exists on the backend"
            Info 'approve it in the dashboard if it is still pending'
            Info "if that request predates this script version its command may be stale; run 'sealgate-stdiod server remove $tried' and re-run install to resubmit"
            return
        }
        Die "sealgate-stdiod server add failed for '$tried'" "check 'sealgate-stdiod status' shows the daemon connected, then re-run: $($script:RERUN) install"
    }
    $script:SERVER_NAME = $tried
    if (Test-AutoApproved $out) {
        Ok "'$($script:SERVER_NAME)' (npx $($script:MCP_PKG)) is registered; no dashboard approval needed"
        Info "Beeper is wired up. To check the daemon's connection, run 'sealgate-stdiod status'."
    } else {
        Ok "submitted '$($script:SERVER_NAME)' (npx $($script:MCP_PKG)) for approval"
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
        $obj = [ordered]@{ mcp_url = $mcpUrl; server = $script:SERVER_NAME; device_label = $script:DEVICE_LABEL; mcp_pkg = $script:MCP_PKG }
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
    Ensure-BeeperDesktop
    Ensure-StdiodAuth
    Ensure-StdiodSupervised

    if ($script:DRY_RUN) {
        Submit-BeeperServer
        Invoke-PrimeOauthGrant
    } elseif (-not $script:STDIOD_CONNECTED) {
        Warn "not registering the '$($script:SERVER_NAME)' server: the daemon has not registered its device yet"
        Todo "check 'sealgate-stdiod status', then re-run: $($script:RERUN) install"
    } elseif (-not $script:BEEPER_READY) {
        Warn "not registering the '$($script:SERVER_NAME)' server: Beeper is not reachable yet"
        Todo "sign in to Beeper with MCP enabled, then re-run: $($script:RERUN) install"
    } else {
        Submit-BeeperServer
        if ($script:NO_PREAUTH) {
            Info "skipping OAuth priming (--no-preauth); the grant prompt appears at the child's first spawn, or run: $($script:RERUN) preauth"
        } else {
            Invoke-PrimeOauthGrant
        }
    }
    Ensure-AgentSkill
    Write-Diag ''
    Write-Diag '== SealGate side wired ==' 'Green'
    Log "remaining human steps are printed above as 'action:' lines."
    Write-Result
}

# update: bring sealgate-stdiod to the newest release on its channel (or to
# --stdiod-tag) and restart it. --check only reports: exit 0 current, 10 update
# available. --json writes one object to the pipeline either way.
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
    $current = -not (Test-StdiodNewer $installed $want)
    if ($script:JSON) {
        $obj = [ordered]@{
            installed        = $installed
            latest           = $want
            channel          = $(if ($script:STDIOD_PRERELEASE) { 'beta' } else { 'stable' })
            owner            = $owner
            update_available = (-not $current)
        }
        Write-Output (ConvertTo-Json -InputObject $obj -Compress)
    }
    Step "sealgate-stdiod $shown installed; newest $(Get-StdiodChannelName): $want"
    if ($current) {
        Ok (Get-StdiodCurrentLine $installed $want)
        # The daemon is not restarted here, but its next start must see the opt-out.
        if (-not $script:CHECK_ONLY) { Save-SkillOptOut }
        return
    }
    if ($script:CHECK_ONLY) {
        Warn "update available: $shown -> $want"
        Todo (Get-StdiodUpdateHint $owner)
        $script:ExitCode = 10
        return
    }
    if (-not (Test-StdiodUpdatable $owner)) { Die "this sealgate-stdiod is not one this script updates ($owner), so it is left alone" (Get-StdiodUpdateHint $owner) }
    if (-not (Confirm-Action "update sealgate-stdiod $shown -> $want and restart the daemon?")) { Die 'aborted' '' }
    if ($script:DRY_RUN) { Info "would download $($script:STDIOD_TARGET_TAG), replace $($script:STDIOD_EXE) and restart the daemon"; return }
    if (-not (Install-StdiodPrebuilt)) {
        Die "could not update sealgate-stdiod to $($script:STDIOD_TARGET_TAG) (see the warnings above); $shown is still installed" "retry, or pin a release with --stdiod-tag <tag> (list them: $($script:RERUN) tags)"
    }
    Save-SkillOptOut
    if (Restart-StdiodIfSupervised) {
        Info "waiting up to $($script:CONNECT_WAIT)s for the daemon to reconnect"
        if (Wait-StdiodConnected $script:CONNECT_WAIT) { Ok "daemon reconnected on $want" }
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

function Invoke-CmdDoctor {
    Step 'Doctor'
    $allgood = $true
    foreach ($c in @('npx.cmd', 'sealgate-stdiod')) {
        if (Test-Command $c) { Ok $c } else { Warn "$c missing"; $allgood = $false }
    }
    if (Get-BeeperApiBase) { Ok 'Beeper Client API reachable' } else { Warn 'Beeper Client API not reachable (start Beeper Desktop with MCP enabled)'; $allgood = $false }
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
        if (Test-ServerRegistered $script:SERVER_NAME) { Ok "server '$($script:SERVER_NAME)' approved on this device" }
        else { Warn "server '$($script:SERVER_NAME)' is not bound to this device yet (run '$($script:RERUN) install'; approve in the dashboard if submissions are queued)" }
    } else {
        Info "skipped the '$($script:SERVER_NAME)' server check: it needs a working credential"
    }
    if ($allgood) { Ok 'core checks passed' } else { Die 'some checks failed (see above)' $fix }
}

# tags: list the releases a daemon exe can be pulled from, marking which carry
# an asset for this machine. Rows are DATA (pipeline); headings go to the host.
function Invoke-CmdTags {
    $pair = Get-StdiodReleaseAsset
    if ($null -eq $pair) { Die "no prebuilt sealgate-stdiod exists for this architecture ($env:PROCESSOR_ARCHITECTURE)" 'build with cargo from a checkout of crates/stdiod instead' }
    Step "Releases on $($script:STDIOD_REPO) carrying $($pair.Asset)"
    $rels = $null
    try { $rels = Invoke-RestMethod -Uri "https://api.github.com/repos/$($script:STDIOD_REPO)/releases?per_page=100" -UseBasicParsing -TimeoutSec 20 }
    catch { Die 'could not reach the GitHub API' "check connectivity, or browse https://github.com/$($script:STDIOD_REPO)/releases" }
    Write-Diag ('{0,-24} {1,-8} {2}' -f 'TAG', 'CHANNEL', 'DAEMON')
    $rows = @($rels | Where-Object { -not $_.draft } | Sort-Object { Get-TagSortKey ([string]$_.tag_name) } -Descending)
    foreach ($r in $rows) {
        $channel = if ($r.prerelease) { 'demo' } else { 'stable' }
        $has = 'no'
        foreach ($a in @($r.assets)) { if ($a.name -eq $pair.Asset) { $has = 'yes'; break } }
        Write-Output ('{0,-24} {1,-8} {2}' -f [string]$r.tag_name, $channel, $has)
    }
    Log ''
    Info "install from one:   $($script:RERUN) install --install-deps --stdiod-tag <tag>"
    Info "newest stable:      $($script:RERUN) install --install-deps            (or --release)"
    Info "newest demo build:  $($script:RERUN) install --install-deps --demo     (or --stdiod-prerelease)"
}

function Invoke-CmdStatus {
    if (-not (Test-Command 'sealgate-stdiod')) { Die "required command 'sealgate-stdiod' not found" "run: $($script:RERUN) install" }
    $null = Invoke-Live 'sealgate-stdiod' @('status')
    $base = Get-BeeperApiBase
    if ($base) { Ok "Beeper Client API: $base" } else { Warn 'Beeper Client API not reachable (Beeper Desktop with MCP enabled)' }
}

function Invoke-CmdPreauth {
    if (-not $script:DRY_RUN -and -not (Get-BeeperApiBase)) {
        Die 'the Beeper Client API is not reachable on 23373-23378' "start Beeper Desktop with MCP enabled, then re-run: $($script:RERUN) preauth"
    }
    Invoke-PrimeOauthGrant
}

function Invoke-CmdUninstall {
    if (-not (Confirm-Action "withdraw the '$($script:SERVER_NAME)' request/server and uninstall this install (the stdiod Scheduled Task stays while another SealGate install uses it)?")) { Die 'aborted' '' }
    $stopFailed = $false
    $serviceGone = $true
    if (Test-Command 'sealgate-stdiod') {
        $profileArgs = @(Get-ProfileArgs)
        $null = Invoke-Live 'sealgate-stdiod' ($profileArgs + @('server', 'remove', $script:SERVER_NAME))
        if ($profileArgs.Count) {
            # Only this script's part: its profile is turned off, and the
            # service keeps running while another SealGate install (the
            # desktop app, the setup program) remains. The exe stays: the
            # setup program may share this folder.
            if ((Invoke-Live 'sealgate-stdiod' ($profileArgs + @('uninstall', '--installer', "oneliner-$($script:SG_PROFILE)"))) -eq 0) {
                # The skill belongs to the computer: remove it only once no
                # service remains to add it back (status exit 4: not installed).
                $null = Invoke-Native 'sealgate-stdiod' @('status')
                if ($script:LastRc -eq 4 -or $script:DRY_RUN) {
                    $null = Invoke-Live 'sealgate-stdiod' @('setup', 'remove-skills')
                } else {
                    $serviceGone = $false
                }
            } else {
                $stopFailed = $true
            }
        # Remove the skill only once the daemon is stopped, so it cannot add
        # it back. Best effort, and a no-op unless SealGate installed the skill.
        } elseif ((Invoke-Live 'sealgate-stdiod' @('uninstall')) -eq 0) {
            $null = Invoke-Live 'sealgate-stdiod' @('setup', 'remove-skills')
        } else {
            $stopFailed = $true
        }
    } else {
        Warn 'sealgate-stdiod is not on PATH, so no daemon was stopped and no agent skill removed'
        Todo "if it is installed elsewhere, run '<path>\sealgate-stdiod.exe uninstall', then '<path>\sealgate-stdiod.exe setup remove-skills'"
    }
    # Beeper's MCP proxy keeps SealGate's sign-in to Beeper here. Useless
    # without the daemon, and a stale one breaks the next install's approval.
    # Removed even when the daemon did not stop, as before. Kept while the
    # service runs for another install: its Beeper server signs in with it.
    $auth = Join-Path $script:HOME_DIR '.beeper-mcp-auth'
    if (-not $serviceGone) {
        Log "kept ${auth}: another SealGate install still runs the service"
    } elseif (Test-Path $auth) {
        if ($script:DRY_RUN) { Info "would remove $auth" }
        else { Remove-Item -Path $auth -Recurse -Force -ErrorAction SilentlyContinue; Ok "removed $auth" }
    }
    if ($stopFailed) {
        Die 'sealgate-stdiod uninstall failed (see above): the daemon may still run, and its agent skill was left in place' "fix the error above, then re-run: $($script:RERUN) uninstall"
    }
    Log 'uninstall complete. Approved-server removal may need a dashboard/admin action; Beeper Desktop was left untouched.'
}

# ===========================================================================
# Help
# ===========================================================================
function Show-Usage {
    $p = $script:PROG
    Log @"
$p - wire Beeper into the SealGate MCP gateway (Windows)

Beeper only serves MCP from the Desktop app, so this automates the SealGate side
and prints the exact human steps Beeper and the dashboard still require. Same
commands and flags as install-beeper.sh (macOS/Linux).

Usage (from PowerShell):
  irm $($script:SCRIPT_URL) | iex
      (no command runs 'install' with the defaults)
  & ([scriptblock]::Create((irm $($script:SCRIPT_URL)))) [command] [flags]
  $p [command] [flags]        (from a saved copy)

Commands:
  install     Deps, Beeper check, device auth, supervise daemon, submit Beeper server, prime OAuth.
              Re-running it also updates a daemon this script installed.
  update      Update sealgate-stdiod to the newest release on its channel and restart it
              (--check: report only; exit 10 when an update is available)
  doctor      Check prerequisites and current state, including the daemon version (read-only)
  status      Show stdiod daemon + Beeper Client API status
  tags        List releases the sealgate-stdiod exe can be pulled from
  preauth     Prime the Beeper OAuth grant (approve once in Beeper)
  mcp-url     Print the SealGate MCP URL and client snippet
  uninstall   Withdraw the server and remove the Scheduled Task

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
  --server-name NAME   Tunnel server name, and the gateway tool prefix (SERVER_NAME, default beeper)
  --device-label TEXT  Label for this script's own output only (DEVICE_LABEL, default this PC's name)
  --oauth-wait SECS    How long to wait for the Beeper OAuth approval (OAUTH_WAIT, default $($script:OAUTH_WAIT))
  --beeper-wait SECS   After opening Beeper, how long to wait for its client API (BEEPER_WAIT, default $($script:BEEPER_WAIT))
  --no-preauth         Skip OAuth priming during install (prompt then fires at first spawn)
  --no-skills          Do not install SealGate's agent skill (sealgate-gateway) for the AI agents
                       on this PC, and keep the daemon from installing it (SEALGATE_SKIP_SKILLS=1
                       does the same; 'update' records it too). Without it, the daemon runs
                       'npx skills@<pinned> add Edison-Watch/sealgate-mcp', which sends skills.sh
                       its anonymous install telemetry unless DISABLE_TELEMETRY or DO_NOT_TRACK is set.
  --no-open            Headless device auth: print the approval URL, do not open a browser
  --relogin            Force a fresh device authorization even if already authorized
  --new-device         Register as a NEW device instead of re-binding this machine's record. Implies --relogin.
  --no-install-deps    Do not install missing deps; print the manual step instead.
  --interactive        Prompt before each action instead of assuming yes. Needs a terminal.
  --install-deps       On by default. Auto-install missing deps: node/npx (official
                       Node.js zip into %LOCALAPPDATA%\Programs\sealgate-stdiod\runtimes\node,
                       no admin), sealgate-stdiod (prebuilt release exe, sha256 verified),
                       and Beeper Desktop via 'winget install --id Beeper.Beeper'
                       (on ARM64: the native build from beeper.com, signature checked).
  --node-version VER   Pin the Node.js build, e.g. v24.20.0 (NODE_VERSION, default: newest LTS)
  --stdiod-tag TAG     Pin the release the sealgate-stdiod exe comes from (STDIOD_TAG;
                       STDIOD_REPO overrides the repo, default $($script:STDIOD_REPO))
  --stdiod-prerelease  Force the DEMO daemon channel (STDIOD_PRERELEASE=1)
  --stdiod-release     Force the STABLE daemon channel (STDIOD_PRERELEASE=0)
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

  # Re-run the one-time Beeper OAuth approval (e.g. after enabling MCP later)
  & ([scriptblock]::Create((irm $($script:SCRIPT_URL)))) preauth

  # Update the daemon (same version as the desktop app, always)
  & ([scriptblock]::Create((irm $($script:SCRIPT_URL)))) update

Exit codes: 0 ok, 1 error (message + fix printed), 10 'update --check' found an update.
"@
}

function Show-SubcommandHelp([string]$Cmd) {
    switch ($Cmd) {
        'install' { Log 'install - wire the SealGate side and print remaining human steps. Idempotent; safe to re-run.'; Log '  optional: --sg-backend, --no-open, --install-deps, --yes, --dry-run, --no-preauth, --no-skills, --oauth-wait, --stdiod-tag <tag>' }
        'preauth' { Log "preauth - drive one MCP handshake through 'npx $($script:MCP_PKG)' so Beeper raises its approve/deny prompt and caches the OAuth grant. Idempotent; optional --oauth-wait." }
        'mcp-url' { Log 'mcp-url - print the gateway URL + client snippet. pass --sg-api-key for a ready-to-run snippet. supports --json.' }
        'update' { Log 'update - bring sealgate-stdiod to the newest release on its channel and restart it. Only replaces the exe this script (or the setup program) installed; one from the desktop app updates with the app.'; Log '  optional: --check (report only, exit 10 if outdated), --json, --stdiod-tag <tag>, --stdiod-release / --stdiod-prerelease, --dry-run' }
        'status' { Log 'status - show stdiod daemon + Beeper Client API status.' }
        'doctor' { Log 'doctor - verify prerequisites and current state (read-only).' }
        'uninstall' { Log 'uninstall - withdraw the server and remove the Scheduled Task. pass --yes to skip the prompt.' }
        'tags' { Log 'tags - list releases a sealgate-stdiod exe can come from, and whether each carries one for this machine. Feed a tag to --stdiod-tag.' }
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
    # The daemon in charge may not be on PATH: this script's own exe before the
    # user's PATH picks it up, or the desktop app's, inside its install folder.
    # Every subcommand should use that one rather than download a second.
    Use-FoundStdiod
    if ((Test-Path (Join-Path $script:NODE_DIR 'npx.cmd')) -and -not (Test-Command 'npx.cmd')) { $env:Path = "$($script:NODE_DIR);$env:Path" }
    if ($script:POSITIONAL.Count -gt 0) { Die "unexpected argument: $($script:POSITIONAL[0])" "run '$($script:PROG) --help' for usage" }
    Resolve-Backend
    Resolve-StdiodChannel
    switch ($cmd) {
        'install' { Invoke-CmdInstall }
        'update' { Invoke-CmdUpdate }
        'doctor' { Invoke-CmdDoctor }
        'status' { Invoke-CmdStatus }
        'preauth' { Invoke-CmdPreauth }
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

# Dot-sourced (`. .\install-beeper.ps1`): define the functions and stop, for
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
