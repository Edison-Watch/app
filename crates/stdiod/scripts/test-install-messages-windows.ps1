#Requires -Version 5.1
<#
.SYNOPSIS
  CI checks for install-messages.ps1 on a real Windows runner.

.DESCRIPTION
  Run by .github/workflows/stdiod-installer-messages-windows.yml under BOTH Windows
  PowerShell 5.1 and PowerShell 7, since the installer promises to work on
  the 5.1 that every Windows box ships. Nothing here needs a SealGate account
  or a browser: the device login is a human step. message-mcp itself is never
  downloaded by the installer: the server it registers runs message-mcp's npm
  launcher through npx, which fetches and updates message-mcp on its own.

  Sections 1 to 4 also run on macOS/Linux under pwsh (the installer itself
  refuses to run there; these sections call its functions directly):
    1. static: parse, PSScriptAnalyzer (errors only), 5.1-only syntax, no
       Beeper-only code and no message-mcp download code left
    2. CLI surface: help, mcp-url (launch + channel), flag errors, --mcp-tag
       refused, MESSAGE_MCP_CHANNEL, exit codes, one-liner forms
    3. dry run: the full install preview must not touch the machine
    4. functions: the exact 'server add' argv per channel, the Node step's
       consent gate, 409 handling, legacy message-mcp folders
  Windows only:
    5. real deps: Node and sealgate-stdiod downloaded and verified, update
       --check, doctor and status without a credential, a legacy binary
    6. past the human edge: stub credential, Scheduled Task, a full install
       run, and uninstall keeping a daemon another install still uses (and
       removing the legacy binary)
#>
param(
    [string] $Script = (Join-Path $PSScriptRoot 'install-messages.ps1')
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$failures = New-Object System.Collections.Generic.List[string]
$passes = 0

function Check([string]$Name, [scriptblock]$Body) {
    try {
        & $Body
        Write-Host "  ok   $Name"
        $script:passes++
    } catch {
        Write-Host "  FAIL $Name : $($_.Exception.Message)"
        $script:failures.Add($Name)
    }
}
function Assert([bool]$Cond, [string]$Msg) { if (-not $Cond) { throw $Msg } }
# A fresh folder per check, so concurrent runs cannot collide; the caller
# removes it in a finally.
function New-TestDir {
    $dir = Join-Path ([System.IO.Path]::GetTempPath()) ("install-messages-test-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $dir
    return $dir
}

$onWindows = ($PSVersionTable.PSVersion.Major -lt 6) -or [bool]$IsWindows

# The host running this test is the one under test (powershell.exe or pwsh).
$shell = (Get-Process -Id $PID).Path
Write-Host "shell: $shell ($($PSVersionTable.PSVersion))"
Write-Host "script: $Script"

# Off Windows nothing may touch the real profile: every folder the installer
# reads or writes points into a sandbox for the whole run.
$sandbox = ''
if (-not $onWindows) {
    $sandbox = New-TestDir
    $env:USERPROFILE = Join-Path $sandbox 'home'
    $env:LOCALAPPDATA = Join-Path $sandbox 'home/AppData/Local'
    $env:APPDATA = Join-Path $sandbox 'home/AppData/Roaming'
    $null = New-Item -ItemType Directory -Force -Path $env:LOCALAPPDATA, $env:APPDATA
    # A real sealgate-stdiod on this machine reads the real ~/.config (it
    # does not follow USERPROFILE): keep it out of reach of every run.
    $sep = [System.IO.Path]::PathSeparator
    $env:PATH = (($env:PATH -split $sep) | Where-Object { $_ -and -not (Test-Path (Join-Path $_ 'sealgate-stdiod')) }) -join $sep
    Write-Host "sandbox: $sandbox"
}

# Run the installer in a child of the same shell, capturing output + exit code.
function Run([string[]]$ScriptArgs) {
    $out = & $shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $Script @ScriptArgs 2>&1 | ForEach-Object { "$_" }
    return @{ Out = ($out -join "`n"); Rc = $LASTEXITCODE }
}

# Strings that belong to the Beeper installer only.
$beeperOnly = 'Beeper Desktop|mcp-remote|preauth|OAuth grant|winget|23373|Beeper Client API'

Write-Host ''
Write-Host '== 1. static'
Check 'parses without errors' {
    $t = $null; $e = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($Script, [ref]$t, [ref]$e)
    Assert (-not $e) (($e | ForEach-Object { "$($_.Extent.StartLineNumber): $($_.Message)" }) -join '; ')
}
Check 'no PowerShell 7-only syntax' {
    # Tokenize so block and line comments (which mention these constructs by
    # name) are not scanned, only code.
    $src = Get-Content -Path $Script -Raw
    $err = $null
    $tokens = [System.Management.Automation.PSParser]::Tokenize($src, [ref]$err)
    $code = ($tokens | Where-Object { $_.Type -ne 'Comment' } | ForEach-Object { $_.Content }) -join "`n"
    foreach ($bad in @('\?\?', '-SkipHttpErrorCheck', '-AsHashtable', 'Join-String', '-Parallel', '\$PSStyle')) {
        Assert (-not ($code -match $bad)) "found 7-only construct: $bad"
    }
}
Check 'every function it calls is defined, and none twice' {
    $t = $null; $e = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Script, [ref]$t, [ref]$e)
    $defs = @($ast.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) | ForEach-Object { $_.Name })
    $dups = @($defs | Group-Object | Where-Object { $_.Count -gt 1 } | ForEach-Object { $_.Name })
    Assert ($dups.Count -eq 0) "defined twice: $($dups -join ', ')"
    # Verb-Noun names only: native commands (sealgate-stdiod) have no verb.
    $calls = @($ast.FindAll({ $args[0] -is [System.Management.Automation.Language.CommandAst] }, $true) |
            ForEach-Object { $_.GetCommandName() } | Where-Object { $_ -cmatch '^[A-Z][a-z]+-[A-Z]' } | Sort-Object -Unique)
    # Windows-only cmdlets the installer calls; absent from pwsh on macOS/Linux.
    $windowsOnly = @('Get-ScheduledTask')
    $missing = @($calls | Where-Object { $defs -notcontains $_ -and $windowsOnly -notcontains $_ -and -not (Get-Command $_ -ErrorAction SilentlyContinue) })
    Assert ($missing.Count -eq 0) "called but not defined: $($missing -join ', ')"
}
Check 'no Beeper-only code left' {
    $src = Get-Content -Path $Script -Raw
    $err = $null
    $tokens = [System.Management.Automation.PSParser]::Tokenize($src, [ref]$err)
    $code = ($tokens | Where-Object { $_.Type -ne 'Comment' } | ForEach-Object { $_.Content }) -join "`n"
    if ($code -match $beeperOnly) { throw "found: $($matches[0])" }
    if ($code -match 'BEEPER_|MCP_PKG') { throw "found: $($matches[0])" }
}
Check 'no message-mcp download or update code left' {
    $src = Get-Content -Path $Script -Raw
    $err = $null
    $tokens = [System.Management.Automation.PSParser]::Tokenize($src, [ref]$err)
    $code = ($tokens | Where-Object { $_.Type -ne 'Comment' } | ForEach-Object { $_.Content }) -join "`n"
    foreach ($gone in @('MESSAGE_MCP_TAG', 'MESSAGE_MCP_DOWNLOAD_BASE', 'Install-MessageMcp', 'Ensure-MessageMcp', 'MIN_STDIOD_VERSION', 'message-mcp-windows-amd64', 'MCP_VERSION_FILE', 'Find-McpOnPath')) {
        Assert (-not ($code -match [regex]::Escape($gone))) "found: $gone"
    }
}
Check 'PSScriptAnalyzer reports no errors' {
    if (-not (Get-Module -ListAvailable PSScriptAnalyzer)) {
        Install-Module PSScriptAnalyzer -Scope CurrentUser -Force -AllowClobber
    }
    Import-Module PSScriptAnalyzer
    $r = @(Invoke-ScriptAnalyzer -Path $Script -Severity Error)
    Assert ($r.Count -eq 0) (($r | ForEach-Object { "$($_.Line): $($_.RuleName): $($_.Message)" }) -join '; ')
    $warn = @(Invoke-ScriptAnalyzer -Path $Script -Severity Warning)
    foreach ($w in $warn) { Write-Host "       warn $($w.Line): $($w.RuleName)" }
}

Write-Host ''
Write-Host '== 2. CLI surface'
Check '--help exits 0, names both one-liner forms and the messages flags' {
    $r = Run @('--help')
    Assert ($r.Rc -eq 0) "rc=$($r.Rc)"
    Assert ($r.Out -match 'irm https://raw\.githubusercontent\.com/.*install-messages\.ps1 \| iex') 'one-liner missing'
    Assert ($r.Out -match 'scriptblock') 'scriptblock form missing'
    foreach ($needle in @('MESSAGE_MCP_CHANNEL', 'npx -y https://github.com/Edison-Watch/message-mcp/releases/latest/download/message-mcp-npm.tgz --channel', '--node-version', '--purge', 'default messages)', '--no-skills', '--stdiod-tag')) {
        Assert ($r.Out -match [regex]::Escape($needle)) "help lacks $needle"
    }
    if ($r.Out -match $beeperOnly) { throw "Beeper text in help: $($matches[0])" }
    foreach ($gone in @('--oauth-wait', '--beeper-wait', '--no-preauth', '--mcp-tag', 'MESSAGE_MCP_TAG', 'MESSAGE_MCP_DOWNLOAD_BASE')) {
        Assert (-not ($r.Out -match [regex]::Escape($gone))) "help still lists $gone"
    }
}
Check 'a copy served by a deployment defaults to that deployment' {
    # What a SealGate dashboard does when it serves this script.
    $dir = New-TestDir
    try {
        $baked = Join-Path $dir 'install-messages.ps1'
        $src = (Get-Content -Raw $Script).Replace('__SEALGATE_BACKEND__', 'https://msg.example').Replace('__SEALGATE_SCRIPT_URL__', 'https://msg.example/install-messages.ps1').Replace('__SEALGATE_PROFILE__', 'msg-example')
        [System.IO.File]::WriteAllText($baked, $src)
        $out = & $shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $baked --help 2>&1 | ForEach-Object { "$_" }
    } finally {
        Remove-Item -Path $dir -Recurse -Force -ErrorAction SilentlyContinue
    }
    $text = $out -join "`n"
    Assert ($text -match 'default https://msg\.example\)') 'baked backend is not the default'
    Assert ($text -match 'irm https://msg\.example/install-messages\.ps1 \| iex') 'one-liner does not name the serving deployment'
}
Check 'run through irm | iex, it leaves the caller''s session as it found it' {
    # iex runs the script in the caller's own scope, so its preferences,
    # variables and functions would otherwise outlive the run. iex passes no
    # arguments, so the copy defaults to --help.
    $dir = New-TestDir
    try {
        $copy = Join-Path $dir 'install-messages.ps1'
        $src = Get-Content -Raw $Script
        $withHelp = $src.Replace('[string[]] $Arguments', "[string[]] `$Arguments = @('--help')")
        # Without the default the copy would run 'install' on this machine.
        Assert ($withHelp -ne $src) 'could not default the copy to --help'
        [System.IO.File]::WriteAllText($copy, $withHelp)
        $probe = Join-Path $dir 'probe.ps1'
        [System.IO.File]::WriteAllText($probe, @'
param([string]$Target)
$before = @(Get-Variable | ForEach-Object { $_.Name }) + 'before', 'fns', 'newVars', 'newFns', 'printed', 'ran', 'err', 'Matches'
$fns = @(Get-ChildItem function: | ForEach-Object { $_.Name })
$ErrorActionPreference = 'Continue'; $ProgressPreference = 'Continue'
# A script that failed early would also leave the session untouched, so the
# run itself has to be shown to have worked: no error, and the help printed.
$ran = $false; $err = ''
try {
    $printed = (Get-Content -Raw $Target | Invoke-Expression *>&1 | ForEach-Object { "$_" }) -join "`n"
    $ran = $printed -match 'Usage \(from PowerShell\):'
} catch { $err = $_.Exception.Message }
$newVars = @(Get-Variable | ForEach-Object { $_.Name } | Where-Object { $before -notcontains $_ })
$newFns = @(Get-ChildItem function: | ForEach-Object { $_.Name } | Where-Object { $fns -notcontains $_ })
"ran=$ran err=$err"
"$ErrorActionPreference|$ProgressPreference|$($newVars -join ',')|$($newFns.Count)"
'@)
        $out = (& $shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $probe -Target $copy 2>&1 | ForEach-Object { "$_" }) -join "`n"
    } finally {
        Remove-Item -Path $dir -Recurse -Force -ErrorAction SilentlyContinue
    }
    Assert ($out -match 'ran=True err=(\r?\n|$)') "the script did not run cleanly: $out"
    Assert ($out -match 'Continue\|Continue\|\|0') "session changed: $out"
}
# The launch the dashboard's catalog entry names, per channel.
$launcherUrl = 'https://github.com/Edison-Watch/message-mcp/releases/latest/download/message-mcp-npm.tgz'
function Get-JsonLine([string]$Out) { return (($Out -split "`n" | Where-Object { $_ -like '{*' } | Select-Object -First 1) | ConvertFrom-Json) }
function Assert-Launch($J, [string]$Channel) {
    Assert ($J.command -ceq 'npx') "command=$($J.command)"
    $got = @($J.args) -join ' '
    Assert ($got -ceq "-y $launcherUrl --channel $Channel") "args=$got"
    Assert (@($J.args).Count -eq 4) "args count=$(@($J.args).Count)"
    Assert ($J.channel -ceq $Channel) "channel=$($J.channel)"
}
Check 'mcp-url --json --demo prints valid JSON with the demo backend and the demo launch' {
    $r = Run @('mcp-url', '--json', '--demo')
    Assert ($r.Rc -eq 0) "rc=$($r.Rc)"
    $j = Get-JsonLine $r.Out
    Assert ($j.mcp_url -eq 'https://demo-dashboard.sealgate.ai/mcp') "mcp_url=$($j.mcp_url)"
    Assert ($j.server -eq 'messages') "server=$($j.server)"
    Assert-Launch $j 'demo'
    Assert (-not ($j.PSObject.Properties.Name -contains 'message_mcp')) "still names a binary: $($r.Out)"
}
Check 'mcp-url --json on the default backend: the stable launch' {
    $r = Run @('mcp-url', '--json')
    Assert ($r.Rc -eq 0) "rc=$($r.Rc)"
    Assert-Launch (Get-JsonLine $r.Out) 'stable'
}
Check 'mcp-url reports the launch as what it would submit, not what runs' {
    $j = Get-JsonLine (Run @('mcp-url', '--json')).Out
    Assert ($j.submitted -eq $false) "submitted=$($j.submitted)"
    $r = Run @('mcp-url')
    Assert ($r.Out -match 'is what this script submits; a server approved earlier keeps the launch it was approved with') $r.Out
}
Check 'a <name>-demo.<domain> backend is a demo backend too' {
    $r = Run @('mcp-url', '--json', '--sg-backend', 'https://acme-demo.example.com')
    Assert-Launch (Get-JsonLine $r.Out) 'demo'
}
Check 'MESSAGE_MCP_CHANNEL overrides the backend''s channel, any case' {
    $env:MESSAGE_MCP_CHANNEL = 'stable'
    try { $r = Run @('mcp-url', '--json', '--demo') } finally { Remove-Item Env:MESSAGE_MCP_CHANNEL }
    Assert-Launch (Get-JsonLine $r.Out) 'stable'
    $env:MESSAGE_MCP_CHANNEL = 'DEMO'
    try { $r = Run @('mcp-url', '--json') } finally { Remove-Item Env:MESSAGE_MCP_CHANNEL }
    Assert-Launch (Get-JsonLine $r.Out) 'demo'
}
Check 'an invalid MESSAGE_MCP_CHANNEL exits 1 with a fix line' {
    $env:MESSAGE_MCP_CHANNEL = 'beta'
    try { $r = Run @('mcp-url', '--json') } finally { Remove-Item Env:MESSAGE_MCP_CHANNEL }
    Assert ($r.Rc -eq 1) "rc=$($r.Rc)"
    Assert ($r.Out -match "MESSAGE_MCP_CHANNEL must be 'stable' or 'demo', not 'beta'") $r.Out
    Assert ($r.Out -match 'fix:') 'no fix line'
}
Check 'a bad MESSAGE_MCP_CHANNEL does not block commands that never use it' {
    $env:MESSAGE_MCP_CHANNEL = 'beta'
    try { $r = Run @('help') } finally { Remove-Item Env:MESSAGE_MCP_CHANNEL }
    Assert ($r.Rc -eq 0) "rc=$($r.Rc) out=$($r.Out)"
    Assert ($r.Out -notmatch 'MESSAGE_MCP_CHANNEL must be') $r.Out
}
Check '--mcp-tag is refused: message-mcp updates itself through the launcher' {
    $r = Run @('install', '--mcp-tag', 'v0.3.0')
    Assert ($r.Rc -eq 1) "rc=$($r.Rc)"
    Assert ($r.Out -match '--mcp-tag is no longer supported: message-mcp updates itself through its npm launcher') $r.Out
    Assert ($r.Out -match 'fix: .*MESSAGE_MCP_CHANNEL') $r.Out
}
Check 'SG_BACKEND and SERVER_NAME env vars steer mcp-url like the flags' {
    $env:SG_BACKEND = 'https://example.test/'
    $env:SERVER_NAME = 'msgs2'
    try { $r = Run @('mcp-url', '--json') } finally { Remove-Item Env:SG_BACKEND, Env:SERVER_NAME }
    Assert ($r.Out -match '"mcp_url":"https://example\.test/mcp"') $r.Out
    Assert ($r.Out -match '"server":"msgs2"') $r.Out
}
Check '--server-name overrides the default' {
    $r = Run @('mcp-url', '--json', '--server-name', 'texts')
    Assert ($r.Out -match '"server":"texts"') $r.Out
}
Check 'unknown flag exits 1 with a fix line' {
    $r = Run @('install', '--bogus')
    Assert ($r.Rc -eq 1) "rc=$($r.Rc)"
    Assert ($r.Out -match 'unknown flag: --bogus') $r.Out
    Assert ($r.Out -match 'fix:') 'no fix line'
}
Check 'Beeper-only flags are unknown here' {
    foreach ($f in @('--oauth-wait', '--beeper-wait', '--no-preauth')) {
        $r = Run @('install', $f, '5')
        Assert ($r.Rc -eq 1 -and $r.Out -match "unknown flag: $f") "${f}: $($r.Out)"
    }
}
Check 'flag without a value exits 1' {
    $r = Run @('install', '--node-version', '--no-open')
    Assert ($r.Rc -eq 1 -and $r.Out -match "needs a value") $r.Out
}
Check 'stray positional exits 1' {
    $r = Run @('doctor', 'extra')
    Assert ($r.Rc -eq 1 -and $r.Out -match 'unexpected argument: extra') $r.Out
}
Check 'unknown command exits 1, preauth included' {
    $r = Run @('bogus')
    Assert ($r.Rc -eq 1 -and $r.Out -match 'unknown command: bogus') $r.Out
    $r = Run @('preauth')
    Assert ($r.Rc -eq 1 -and $r.Out -match 'unknown command: preauth') $r.Out
}
Check '--from-source is refused' {
    $r = Run @('install', '--from-source')
    Assert ($r.Rc -eq 1 -and $r.Out -match 'not supported by the Windows installer') $r.Out
}
Check 'scriptblock one-liner form passes command and flags' {
    $out = & $shell -NoProfile -ExecutionPolicy Bypass -Command "& ([scriptblock]::Create((Get-Content -Raw '$Script'))) mcp-url --json --demo" 2>&1 | ForEach-Object { "$_" }
    Assert ($LASTEXITCODE -eq 0) "rc=$LASTEXITCODE"
    Assert (($out -join "`n") -match '"mcp_url":"https://demo-dashboard\.sealgate\.ai/mcp"') ($out -join "`n")
}
Check 'scriptblock one-liner form propagates a failure exit code' {
    $null = & $shell -NoProfile -ExecutionPolicy Bypass -Command "& ([scriptblock]::Create((Get-Content -Raw '$Script'))) bogus" 2>&1
    Assert ($LASTEXITCODE -ne 0) "rc=$LASTEXITCODE"
}
if (-not $onWindows) {
    Check 'install off Windows is refused, naming the bash installer' {
        $r = Run @('install', '--dry-run')
        Assert ($r.Rc -eq 1 -and $r.Out -match 'this installer is for Windows') $r.Out
        Assert ($r.Out -match 'install-messages\.sh') $r.Out
    }
}

Write-Host ''
Write-Host '== 3. dry run'
Check 'install --dry-run previews every step and changes nothing' {
    $localApp = if ($env:LOCALAPPDATA) { $env:LOCALAPPDATA } else { Join-Path $HOME 'AppData\Local' }
    $stdiodDir = Join-Path $localApp 'Programs\sealgate-stdiod'
    $nodeDir = Join-Path $localApp 'Programs\sealgate-stdiod\runtimes\node'
    $before = @((Test-Path $stdiodDir), (Test-Path $nodeDir))
    $argv = @('install', '--dry-run', '--demo', '--no-open')
    if ($onWindows) {
        $r = Run $argv
    } else {
        # The installer refuses to run off Windows, so the preview is driven
        # from its functions, with only the platform check stubbed out.
        $inner = ". '$Script'; function Require-SupportedPlatform {}; Initialize-Colors; try { Invoke-Main @('" + ($argv -join "','") + "') } catch { Write-Host ""x error: `$(`$_.Exception.Message)""; exit 1 }"
        $out = & $shell -NoProfile -NonInteractive -Command $inner 2>&1 | ForEach-Object { "$_" }
        $r = @{ Out = ($out -join "`n"); Rc = $LASTEXITCODE }
    }
    Assert ($r.Rc -eq 0) "rc=$($r.Rc)`n$($r.Out)"
    foreach ($needle in @(
            'Checking prerequisites',
            'would run: sealgate-stdiod login --backend https://demo-dashboard.sealgate.ai --no-open',
            'would run: sealgate-stdiod install',
            'SealGate side wired', "link my WhatsApp", 'mcp_url: https://demo-dashboard.sealgate.ai/mcp')) {
        Assert ($r.Out -match [regex]::Escape($needle)) "missing '$needle' in:`n$($r.Out)"
    }
    # Without an npx the preview names the Node download (a hosted Windows
    # runner ships Node, and a present npx is used as is).
    if (-not (Get-Command 'npx.cmd' -ErrorAction SilentlyContinue)) {
        Assert ($r.Out -match "dep 'npx' missing; would download the official Node\.js LTS zip into [^\n]*sealgate-stdiod[\\/]runtimes[\\/]node") "no Node preview:`n$($r.Out)"
    }
    if ($r.Out -match $beeperOnly) { throw "Beeper text in the preview: $($matches[0])" }
    Assert (-not ($r.Out -match 'message-mcp-windows-amd64|runtimes[\\/]message-mcp')) "the preview still downloads message-mcp:`n$($r.Out)"
    Assert (-not ($r.Out -match 'user PATH')) "the preview changes PATH:`n$($r.Out)"
    # Exactly the catalog launch on the demo channel, nothing after it.
    $want = "would run: sealgate-stdiod server add messages --display-name Messages --command npx --arg=-y --arg=$launcherUrl --arg=--channel --arg=demo"
    Assert ($r.Out -match ('(?m)' + [regex]::Escape($want) + '\s*$')) "server add is not the launcher launch:`n$($r.Out)"
    $after = @((Test-Path $stdiodDir), (Test-Path $nodeDir))
    Assert (($before -join ',') -eq ($after -join ',')) 'dry run created an install dir'
}

Write-Host ''
Write-Host '== 4. functions: launch, Node, 409s, legacy folders'
# Dot-sourcing the installer defines its functions and returns before the
# dispatch (its own guard), so its steps can be called one by one.
. $Script
Initialize-Colors
$script:ASSUME_YES = $true
$script:INSTALL_DEPS = $true

# The backend (and MESSAGE_MCP_CHANNEL) this run resolved the channel from.
function Use-Channel([string]$Backend, [string]$Override = '') {
    $script:SG_BACKEND = $Backend
    $script:MESSAGE_MCP_CHANNEL = $Override
    Resolve-McpChannel
}
function Get-AddLine([string]$Channel, [string]$Name = 'messages') {
    return "server add $Name --display-name Messages --command npx --arg=-y --arg=$launcherUrl --arg=--channel --arg=$Channel"
}
$savedFns = @{ Prof = ${function:Get-ProfileArgs}; Active = ${function:Get-StdiodActiveExe}; Saved = ${function:Get-StdiodSavedBackend} }
$savedExe = $script:STDIOD_EXE
$legacyHome = New-TestDir
try {
    ${function:Get-ProfileArgs} = { return @() }

    # Where the daemon can be: the Scheduled Task's exe, PATH, the install
    # records, the desktop app's folder, this script's own. Each check builds
    # its own folders; nothing real is consulted (the task is stubbed, PATH
    # loses every folder holding a sealgate-stdiod, SEALGATE_APP_PATHS
    # replaces the registry).
    function Test-FindStdiod([scriptblock]$Arrange) {
        $base = New-TestDir
        # Env names are case-sensitive off Windows, where the search path is PATH.
        $pv = if ($onWindows) { 'Path' } else { 'PATH' }
        $saved = @{ Sup = ${function:Get-StdiodSupervisedExe}; Home = $script:HOME_DIR; Exe = $script:STDIOD_EXE; Apps = $env:SEALGATE_APP_PATHS; Path = [Environment]::GetEnvironmentVariable($pv) }
        $sep = [System.IO.Path]::PathSeparator
        [Environment]::SetEnvironmentVariable($pv, ((($saved.Path -split $sep) | Where-Object { $_ -and -not (Test-Path (Join-Path $_ 'sealgate-stdiod*')) }) -join $sep))
        $script:supervisedExe = ''
        ${function:Get-StdiodSupervisedExe} = { return $script:supervisedExe }
        $script:HOME_DIR = Join-Path $base 'home'
        $script:STDIOD_EXE = Join-Path $base 'own\sealgate-stdiod.exe'
        $env:SEALGATE_APP_PATHS = Join-Path $base 'SealGate'
        try { return (& $Arrange $base) }
        finally {
            ${function:Get-StdiodSupervisedExe} = $saved.Sup; $script:HOME_DIR = $saved.Home; $script:STDIOD_EXE = $saved.Exe
            [Environment]::SetEnvironmentVariable($pv, $saved.Path)
            if ($null -eq $saved.Apps) { Remove-Item Env:SEALGATE_APP_PATHS -ErrorAction SilentlyContinue } else { $env:SEALGATE_APP_PATHS = $saved.Apps }
            Remove-Item -Recurse -Force $base -ErrorAction SilentlyContinue
        }
    }
    function New-Exe([string]$Path) { New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Path) | Out-Null; Set-Content -Path $Path -Value 'x'; return $Path }
    Check 'daemon lookup: the desktop app''s exe, with no task and nothing on PATH' {
        $r = Test-FindStdiod { param($b) $w = New-Exe (Join-Path $b 'SealGate\resources\bin\sealgate-stdiod.exe'); @{ Want = $w; Got = (Find-Stdiod) } }
        Assert ($r.Got -eq $r.Want) "got=$($r.Got) want=$($r.Want)"
    }
    Check 'daemon lookup: an exe named only by an install record' {
        $r = Test-FindStdiod {
            param($b)
            $w = New-Exe (Join-Path $b 'elsewhere\sealgate-stdiod.exe')
            $inst = Join-Path $script:HOME_DIR '.config\sealgate-stdiod\installs'
            New-Item -ItemType Directory -Force -Path $inst | Out-Null
            Set-Content -Path (Join-Path $inst 'desktop.json') -Value (@{ id = 'desktop'; bin = $w } | ConvertTo-Json)
            @{ Want = $w; Got = (Find-Stdiod) }
        }
        Assert ($r.Got -eq $r.Want) "got=$($r.Got) want=$($r.Want)"
    }
    Check 'daemon lookup: the Scheduled Task''s exe comes before the app''s and this script''s' {
        $r = Test-FindStdiod {
            param($b)
            New-Exe (Join-Path $b 'SealGate\resources\bin\sealgate-stdiod.exe') | Out-Null
            New-Exe $script:STDIOD_EXE | Out-Null
            $script:supervisedExe = '"' + (New-Exe (Join-Path $b 'task\sealgate-stdiod.exe')) + '"'
            @{ Want = $script:supervisedExe.Trim('"'); Got = (Find-Stdiod) }
        }
        Assert ($r.Got -eq $r.Want) "got=$($r.Got) want=$($r.Want)"
    }
    Check 'daemon lookup: this script''s own exe when nothing else is there' {
        $r = Test-FindStdiod { param($b) $w = New-Exe $script:STDIOD_EXE; @{ Want = $w; Got = (Find-Stdiod) } }
        Assert ($r.Got -eq $r.Want) "got=$($r.Got) want=$($r.Want)"
    }
    Check 'daemon lookup: none anywhere is empty, and PATH is left alone' {
        $before = $env:Path
        $r = Test-FindStdiod { param($b) Use-FoundStdiod; Find-Stdiod }
        Assert (-not $r) "found $r"
        Assert ($env:Path -eq $before) 'PATH changed'
    }
    Check 'daemon lookup: a copy on PATH comes before the app''s and this script''s' {
        $r = Test-FindStdiod {
            param($b)
            New-Exe (Join-Path $b 'SealGate\resources\bin\sealgate-stdiod.exe') | Out-Null
            New-Exe $script:STDIOD_EXE | Out-Null
            $onPath = Join-Path $b 'onpath'
            $name = if ($onWindows) { 'sealgate-stdiod.exe' } else { 'sealgate-stdiod' }
            $w = New-Exe (Join-Path $onPath $name)
            if (-not $onWindows) { chmod +x $w }
            [Environment]::SetEnvironmentVariable($pv, "$onPath$([System.IO.Path]::PathSeparator)$([Environment]::GetEnvironmentVariable($pv))")
            @{ Want = $w; Got = (Find-Stdiod) }
        }
        Assert ($r.Got -eq $r.Want) "got=$($r.Got) want=$($r.Want)"
    }
    Check 'daemon lookup: the one found goes first on PATH' {
        # The installer runs on Windows only, so it edits $env:Path; read it
        # inside the arrange block, before Test-FindStdiod restores PATH.
        $before = $env:Path
        try {
            $r = Test-FindStdiod { param($b) $w = New-Exe (Join-Path $b 'SealGate\resources\bin\sealgate-stdiod.exe'); Use-FoundStdiod; @{ Dir = (Split-Path -Parent $w); Path = [string]$env:Path } }
            Assert ($r.Path.StartsWith("$($r.Dir);")) "PATH starts: $($r.Path.Substring(0, [Math]::Min(120, $r.Path.Length)))"
        } finally { $env:Path = $before }
    }
    Check 'an API-key sign-in (the desktop app''s) counts as signed in' {
        $base = New-TestDir
        $savedCfg = ${function:Get-StdiodConfigPath}
        $script:cfgFile = Join-Path $base 'config.toml'
        ${function:Get-StdiodConfigPath} = { return $script:cfgFile }
        try {
            Set-Content -Path $script:cfgFile -Value "backend_url = `"https://sg.example`"`napi_key = `"x`""
            $apiKey = Test-StdiodLoggedIn
            Set-Content -Path $script:cfgFile -Value "backend_url = `"https://sg.example`"`nclient_access_token = `"x`""
            $browser = Test-StdiodLoggedIn
            Set-Content -Path $script:cfgFile -Value "backend_url = `"https://sg.example`""
            $none = Test-StdiodLoggedIn
            Set-Content -Path $script:cfgFile -Value "backend_url = `"https://sg.example`"`napi_key = `"`"`nclient_access_token = `"`""
            $empty = Test-StdiodLoggedIn
            Set-Content -Path $script:cfgFile -Value "backend_url = `"https://sg.example`"`napi_key = 'x'"
            $literal = Test-StdiodLoggedIn
            Set-Content -Path $script:cfgFile -Value "backend_url = `"https://sg.example`"`nAPI_KEY = `"x`""
            $upper = Test-StdiodLoggedIn
        } finally { ${function:Get-StdiodConfigPath} = $savedCfg; Remove-Item -Recurse -Force $base }
        Assert $apiKey 'api_key not counted'
        Assert $browser 'client_access_token not counted'
        Assert (-not $none) 'a config with no credential counted'
        Assert (-not $empty) 'an empty api_key or token counted'
        Assert $literal 'a literal-string api_key not counted'
        Assert (-not $upper) 'API_KEY counted (TOML keys are case-sensitive)'
    }
    Check 'server add argv on a stable backend: npx and the launcher, channel stable' {
        Use-Channel 'https://dashboard.sealgate.ai'
        $a = @(Get-ServerAddArgs 'messages')
        $want = @('server', 'add', 'messages', '--display-name', 'Messages', '--command', 'npx', '--arg=-y', "--arg=$launcherUrl", '--arg=--channel', '--arg=stable')
        Assert ($a.Count -eq $want.Count) "argv: $($a -join ' ')"
        for ($i = 0; $i -lt $want.Count; $i++) { Assert ($a[$i] -ceq $want[$i]) "argv[$i]=$($a[$i]), want $($want[$i])" }
    }
    Check 'server add argv on a demo backend: channel demo' {
        Use-Channel 'https://demo-dashboard.sealgate.ai'
        Assert ((@(Get-ServerAddArgs 'messages') -join ' ') -ceq (Get-AddLine 'demo')) (@(Get-ServerAddArgs 'messages') -join ' ')
        Use-Channel 'https://acme-demo.example.com'
        Assert ($script:MCP_CHANNEL -ceq 'demo') "channel=$($script:MCP_CHANNEL)"
        Use-Channel 'https://demo.example.com'
        Assert ($script:MCP_CHANNEL -ceq 'stable') "a host merely named demo is demo: $($script:MCP_CHANNEL)"
    }
    Check 'MESSAGE_MCP_CHANNEL overrides the backend either way' {
        Use-Channel 'https://demo-dashboard.sealgate.ai' 'stable'
        Assert ((@(Get-ServerAddArgs 'messages') -join ' ') -ceq (Get-AddLine 'stable')) (@(Get-ServerAddArgs 'messages') -join ' ')
        Use-Channel 'https://dashboard.sealgate.ai' 'Demo'
        Assert ((@(Get-ServerAddArgs 'messages') -join ' ') -ceq (Get-AddLine 'demo')) (@(Get-ServerAddArgs 'messages') -join ' ')
    }
    Check 'an invalid MESSAGE_MCP_CHANNEL dies with a fix' {
        $died = ''; $fix = ''
        try { Use-Channel 'https://dashboard.sealgate.ai' 'nightly' } catch { $died = $_.Exception.Message; $fix = $_.Exception.Data['fix'] }
        Assert ($died -match "MESSAGE_MCP_CHANNEL must be 'stable' or 'demo', not 'nightly'") "[$died]"
        Assert ($fix -match 'stable or demo') "fix: $fix"
    }
    Check 'the channel follows a saved demo session when no backend is named' {
        ${function:Get-StdiodSavedBackend} = { return 'https://demo-dashboard.sealgate.ai' }
        $script:SG_BACKEND_SET = $false
        $script:SG_BACKEND = 'https://dashboard.sealgate.ai'
        $script:MESSAGE_MCP_CHANNEL = ''
        $null = Resolve-Backend 6>&1
        Resolve-McpChannel
        Assert ($script:MCP_CHANNEL -ceq 'demo') "channel=$($script:MCP_CHANNEL) backend=$($script:SG_BACKEND)"
        ${function:Get-StdiodSavedBackend} = $savedFns.Saved
    }
    Check 'every arg goes in the --arg=VALUE form (clap would read -y and --channel as options)' {
        Use-Channel 'https://dashboard.sealgate.ai'
        $a = @(Get-ServerAddArgs 'messages')
        $i = [array]::IndexOf($a, '--command')
        Assert ($a[$i + 1] -ceq 'npx') "command: $($a[$i + 1])"
        $rest = @($a[($i + 2)..($a.Count - 1)])
        Assert ($rest.Count -eq 4) "args: $($rest -join ' ')"
        foreach ($x in $rest) { Assert ($x.StartsWith('--arg=')) "not --arg=: $x" }
    }
    Check 'the --json result names the command, args and channel, and no binary path' {
        Use-Channel 'https://demo-dashboard.sealgate.ai'
        $script:JSON = $true
        try { $line = (Write-Result | Out-String).Trim() } finally { $script:JSON = $false }
        $j = $line | ConvertFrom-Json
        Assert-Launch $j 'demo'
        Assert ($line -match '"args":\["-y",') "args is not a plain JSON array: $line"
        Assert (-not ($j.PSObject.Properties.Name -contains 'message_mcp')) $line
    }
    Check 'messages show the launch as one line' {
        Use-Channel 'https://dashboard.sealgate.ai'
        Assert ((Get-McpLaunchLine) -ceq "npx -y $launcherUrl --channel stable") (Get-McpLaunchLine)
    }

    # The Node step, as in install-beeper.ps1: npx.cmd on PATH, else the
    # official zip into the daemon's runtimes\node behind the consent gate.
    # A runner's own Node is hidden for these checks.
    $savedPath = $env:Path
    if ($onWindows) { $env:Path = (($env:Path -split ';') | Where-Object { $_ -and -not (Test-Path (Join-Path $_ 'npx.cmd')) }) -join ';' }
    try {
        Check 'Node: a missing npx is previewed as the per-user Node.js download' {
            Assert (-not (Test-Command 'npx.cmd')) 'could not hide npx.cmd'
            $script:DRY_RUN = $true
            try { $text = (Ensure-Node 6>&1 | ForEach-Object { "$_" }) -join "`n" } finally { $script:DRY_RUN = $false }
            Assert ($text -match "dep 'npx' missing; would download the official Node\.js LTS zip into [^\n]*sealgate-stdiod[\\/]runtimes[\\/]node") $text
        }
        Check 'Node: without --install-deps a missing npx is an error naming the fix' {
            $script:INSTALL_DEPS = $false; $script:INTERACTIVE = $false
            $died = ''; $fix = ''
            try { Ensure-Node } catch { $died = $_.Exception.Message; $fix = $_.Exception.Data['fix'] } finally { $script:INSTALL_DEPS = $true }
            Assert ($died -eq "'npx' is not installed") "[$died]"
            Assert ($fix -match 'nodejs\.org' -and $fix -match '--install-deps') "fix: $fix"
        }
        Check 'Node: an npx only on this session''s PATH does not count, the task cannot see it' {
            # npx.cmd resolves for this session, but not on the machine/user
            # PATH or in runtimes\node, which is all the Scheduled Task sees.
            $savedFns = @{ Cmd = ${function:Test-Command}; Task = ${function:Find-TaskVisibleNpx} }
            ${function:Test-Command} = { param([string]$Name) return ($Name -eq 'npx.cmd') }
            ${function:Find-TaskVisibleNpx} = { return $null }
            $script:DRY_RUN = $true
            try { $text = (Ensure-Node 6>&1 | ForEach-Object { "$_" }) -join "`n" }
            finally {
                $script:DRY_RUN = $false
                ${function:Test-Command} = $savedFns.Cmd; ${function:Find-TaskVisibleNpx} = $savedFns.Task
            }
            Assert ($text -match "is only on this session's PATH") $text
            Assert ($text -match "would download the official Node\.js LTS zip") $text
        }
        if ($onWindows) {
            Check 'Node: the task PATH comes back as one entry per directory' {
                $dirs = @(Get-TaskPathDirs)
                $machine = @(([Environment]::GetEnvironmentVariable('Path', 'Machine')) -split ';')
                Assert ($dirs.Count -ge $machine.Count) "got $($dirs.Count) entries for $($machine.Count) machine PATH entries"
                foreach ($d in $dirs) { Assert ($d -is [string]) "an entry is a $($d.GetType().FullName), not a string" }
            }
        }
        Check 'Node: an npx.cmd on the machine or user PATH is one the task can run' {
            # Two PATH entries, Node in the second: every entry must be searched.
            $base = Join-Path ([System.IO.Path]::GetTempPath()) ("mm-taskpath-" + [guid]::NewGuid())
            $a = Join-Path $base 'a'; $b = Join-Path $base 'b'
            New-Item -ItemType Directory -Path $a, $b | Out-Null
            Set-Content -Path (Join-Path $b 'npx.cmd') -Value '@echo off'
            $script:taskDirs = @($a, $b)
            $savedPathDirs = ${function:Get-TaskPathDirs}
            ${function:Get-TaskPathDirs} = { return $script:taskDirs }
            try { $found = Find-TaskVisibleNpx }
            finally { ${function:Get-TaskPathDirs} = $savedPathDirs; Remove-Item -Recurse -Force $base }
            Assert ($found -eq (Join-Path $b 'npx.cmd')) "found=$found"
        }
        Check 'Node: an npx.cmd in runtimes\node is one the task can run' {
            $savedDir = $script:NODE_DIR
            $script:NODE_DIR = Join-Path ([System.IO.Path]::GetTempPath()) ("mm-node-" + [guid]::NewGuid())
            New-Item -ItemType Directory -Path $script:NODE_DIR | Out-Null
            Set-Content -Path (Join-Path $script:NODE_DIR 'npx.cmd') -Value '@echo off'
            # The machine/user PATH is emptied so a runner's own Node cannot
            # answer first: only runtimes\node is left to find it in.
            $savedPathDirs = ${function:Get-TaskPathDirs}
            ${function:Get-TaskPathDirs} = { return @() }
            $want = Join-Path $script:NODE_DIR 'npx.cmd'
            try {
                $found = Find-TaskVisibleNpx
                Remove-Item -Force $want
                $none = Find-TaskVisibleNpx
            } finally {
                ${function:Get-TaskPathDirs} = $savedPathDirs
                Remove-Item -Recurse -Force $script:NODE_DIR; $script:NODE_DIR = $savedDir
            }
            Assert ($found -eq $want) "found=$found want=$want"
            Assert (-not $none) "found $none with no npx.cmd anywhere"
        }
        Check 'Node: --node-version pins the build, NODE_VERSION_FALLBACK is set' {
            $saved = $script:NODE_VERSION
            try {
                Assert (-not (Parse-Flags @('--node-version', 'v22.1.0'))) 'parsed as --help'
                Assert ($script:NODE_VERSION -eq 'v22.1.0') "NODE_VERSION=$($script:NODE_VERSION)"
            } finally { $script:NODE_VERSION = $saved }
            Assert ($script:NODE_VERSION_FALLBACK -match '^v\d+\.\d+\.\d+$') $script:NODE_VERSION_FALLBACK
        }
    } finally { $env:Path = $savedPath }
    if ($onWindows -and (Test-Command 'npx.cmd')) {
        Check 'Node: a present npx is used as is' {
            $text = (Ensure-Node 6>&1 | ForEach-Object { "$_" }) -join "`n"
            Assert (-not $text) "Ensure-Node said: $text"
        }
    }

    # A 409 from 'server add': this device's own pending request is withdrawn
    # and the add retried under the same name; a name held elsewhere falls
    # back to <name>-<uid3>. sealgate-stdiod is replaced by a stand-in that
    # answers from $answers and records each call.
    function Invoke-Submit409([scriptblock]$Answer, [bool]$Registered = $false) {
        $saved409 = @{
            Native = ${function:Invoke-Native}; Suffix = ${function:Get-StdiodUidSuffix}
            Reg = ${function:Test-ServerRegistered}
        }
        $script:SETTLE_WAIT = 0
        $script:calls409 = New-Object System.Collections.Generic.List[string]
        $script:answer409 = $Answer
        $script:registered409 = $Registered
        try {
            ${function:Invoke-Native} = { param([string]$File, [string[]]$ArgList)
                $line = $ArgList -join ' '
                $script:calls409.Add($line)
                $a = & $script:answer409 $line
                $script:LastRc = $a[0]
                return $a[1]
            }
            ${function:Get-StdiodUidSuffix} = { return 'u42' }
            ${function:Test-ServerRegistered} = { param([string]$Name) return ($script:registered409 -and $Name -eq 'messages') }
            $script:SERVER_NAME = 'messages'
            $script:DRY_RUN = $false
            $host409 = Submit-MessagesServer 6>&1 | ForEach-Object { "$_" }
            return @{ Calls = @($script:calls409); Out = ($host409 -join "`n"); Name = $script:SERVER_NAME }
        } finally {
            ${function:Invoke-Native} = $saved409.Native; ${function:Get-StdiodUidSuffix} = $saved409.Suffix
            ${function:Test-ServerRegistered} = $saved409.Reg
            $script:SERVER_NAME = 'messages'
        }
    }
    Use-Channel 'https://dashboard.sealgate.ai'
    Check 'a 409 on this device''s own pending request: withdrawn, resubmitted under the same name' {
        $script:added409 = 0
        $res = Invoke-Submit409 {
            param($line)
            if ($line -like 'server remove *') { return @(0, 'Withdrew pending request 7 for messages') }
            if ($line -like 'server add *') {
                $script:added409++
                if ($script:added409 -eq 1) { return @(1, 'error: HTTP 409 Conflict: name taken') }
                return @(0, 'Request 8 auto-approved')
            }
            return @(1, '')
        }
        $add = Get-AddLine 'stable'
        Assert (($res.Calls -join ' | ') -ceq "$add | server remove messages | $add") ($res.Calls -join ' | ')
        Assert ($res.Out -match "withdrew this device's pending request for 'messages'") $res.Out
        Assert ($res.Out -match [regex]::Escape("submitting it again with 'npx -y $launcherUrl --channel stable'")) $res.Out
        Assert ($res.Name -eq 'messages') "name=$($res.Name)"
        Assert ($res.Out -notmatch 'HTTP 409') "the handled 409 was shown raw:`n$($res.Out)"
        Assert ($res.Out -match [regex]::Escape("'messages' (npx -y $launcherUrl --channel stable) is registered")) $res.Out
        Assert ($script:SERVER_STATE -eq 'approved') "state=$($script:SERVER_STATE)"
    }
    Check 'a 409 while the backend still registers the device: the same name again, not renamed' {
        $script:added409 = 0
        $res = Invoke-Submit409 {
            param($line)
            if ($line -like 'server remove *') { return @(1, 'error: no pending request named messages') }
            if ($line -like 'server add messages *') {
                $script:added409++
                if ($script:added409 -le 2) { return @(1, 'error: HTTP 409 Conflict') }
                return @(0, 'Request 9 auto-approved')
            }
            return @(1, '')
        }
        Assert ($script:added409 -eq 3) "adds=$($script:added409)"
        Assert (-not (($res.Calls -join ' | ') -match 'messages-u42')) ($res.Calls -join ' | ')
        Assert ($res.Name -eq 'messages') "name=$($res.Name)"
        Assert ($res.Out -notmatch 'held by another device') $res.Out
        Assert ($script:SERVER_STATE -eq 'approved') "state=$($script:SERVER_STATE)"
    }
    Check 'an approved server is left alone; a channel override says it changes nothing' {
        $script:MESSAGE_MCP_CHANNEL = 'demo'; $script:SUBMITTED = $false
        try {
            $res = Invoke-Submit409 { param($line) return @(1, 'unexpected') } $true
        } finally { $script:MESSAGE_MCP_CHANNEL = '' }
        Assert (-not (($res.Calls -join ' | ') -match 'server add')) ($res.Calls -join ' | ')
        Assert ($res.Out -match 'MESSAGE_MCP_CHANNEL does not change an approved server') $res.Out
        Assert (-not $script:SUBMITTED) 'reported as submitted'
    }
    Check 'a 409 on a name held elsewhere: retried once as <name>-<uid3>' {
        $res = Invoke-Submit409 {
            param($line)
            if ($line -like 'server remove *') { return @(1, 'error: no pending request named messages') }
            if ($line -like 'server add messages *') { return @(1, 'error: HTTP 409 Conflict: name taken') }
            if ($line -like 'server add messages-u42 *') { return @(0, 'Submitted request 9 for approval') }
            return @(1, '')
        }
        $tryOnce = "$(Get-AddLine 'stable') | server remove messages"
        Assert (($res.Calls -join ' | ') -ceq "$tryOnce | $tryOnce | $tryOnce | $(Get-AddLine 'stable' 'messages-u42')") ($res.Calls -join ' | ')
        Assert ($res.Out -match "'messages' is held by another device or user on this backend; retrying as 'messages-u42'") $res.Out
        Assert ($res.Out -match 'may need an admin to approve it') $res.Out
        Assert ($res.Out -notmatch 'HTTP 409') "the handled 409 was shown raw:`n$($res.Out)"
        Assert ($script:SERVER_STATE -eq 'pending') "state=$($script:SERVER_STATE)"
    }

    # Legacy installs: an earlier version put message-mcp.exe in the daemon's
    # runtimes\message-mcp. Install leaves it (and the approved server) alone
    # with a hint; uninstall removes it.
    $oneExe = Join-Path (Join-Path (Join-Path $legacyHome 'Programs') 'sealgate-stdiod') 'sealgate-stdiod.exe'
    $deskExe = Join-Path (Join-Path (Join-Path (Join-Path $legacyHome 'SealGate') 'resources') 'bin') 'sealgate-stdiod.exe'
    $script:STDIOD_EXE = $oneExe
    ${function:Get-StdiodActiveExe} = { return $deskExe }.GetNewClosure()
    Check 'legacy folder: <exe dir>\runtimes\message-mcp, or resources\runtimes\message-mcp for the desktop app' {
        $one = Split-Path -Parent $oneExe
        Assert ((Get-LegacyMcpDirFor $oneExe) -eq (Join-Path $one 'runtimes\message-mcp')) "one-liner layout: $(Get-LegacyMcpDirFor $oneExe)"
        $res = Split-Path -Parent (Split-Path -Parent $deskExe)
        Assert ((Get-LegacyMcpDirFor $deskExe) -eq (Join-Path $res 'runtimes\message-mcp')) "desktop layout: $(Get-LegacyMcpDirFor $deskExe)"
    }
    Check 'legacy folders: only those that exist, each once' {
        Assert ((Get-LegacyMcpDirs).Count -eq 0) "found: $((Get-LegacyMcpDirs) -join ', ')"
        $null = New-Item -ItemType Directory -Force -Path (Get-LegacyMcpDirFor $oneExe)
        [System.IO.File]::WriteAllText((Join-Path (Get-LegacyMcpDirFor $oneExe) 'message-mcp.exe'), 'x')
        $d = @(Get-LegacyMcpDirs)
        Assert ($d.Count -eq 1 -and $d[0] -eq (Get-LegacyMcpDirFor $oneExe)) "found: $($d -join ', ')"
        $null = New-Item -ItemType Directory -Force -Path (Get-LegacyMcpDirFor $deskExe)
        Assert ((Get-LegacyMcpDirs).Count -eq 2) "found: $((Get-LegacyMcpDirs) -join ', ')"
    }
    Check 'install leaves an approved server alone and prints how to move it to the launcher' {
        $res = Invoke-Submit409 { param($line) return @(1, 'unexpected') } $true
        Assert ($res.Calls.Count -eq 0) "calls: $($res.Calls -join ' | ')"
        Assert ($res.Out -match "server 'messages' is already approved") $res.Out
        $hints = @($res.Out -split "`n" | Where-Object { $_ -match 'remove the server in the dashboard, then re-run' })
        Assert ($hints.Count -eq 1) "hint lines: $($hints.Count)`n$($res.Out)"
        Assert ($hints[0] -match [regex]::Escape("npx -y $launcherUrl --channel stable")) $hints[0]
        Assert ((Get-LegacyMcpDirs).Count -eq 2) 'install removed a legacy folder'
    }
    Check 'status/doctor name each legacy binary' {
        $text = (Show-LegacyMcp 6>&1 | ForEach-Object { "$_" }) -join "`n"
        Assert ($text -match [regex]::Escape("legacy message-mcp binary in $(Get-LegacyMcpDirFor $oneExe)")) $text
        Assert ($text -match [regex]::Escape("legacy message-mcp binary in $(Get-LegacyMcpDirFor $deskExe)")) $text
    }
    Check 'uninstall removes the legacy folders (a dry run only names them)' {
        $dirs = Get-LegacyMcpDirs
        $script:DRY_RUN = $true
        try { $text = (Remove-LegacyMcpFiles $dirs $false 6>&1 | ForEach-Object { "$_" }) -join "`n" } finally { $script:DRY_RUN = $false }
        Assert ($text -match 'would remove') $text
        Assert ((Get-LegacyMcpDirs).Count -eq 2) 'the dry run removed a folder'
        $ok = Remove-LegacyMcpFiles $dirs $false 6>$null
        Assert ($ok -eq $true) "result: $ok"
        Assert ((Get-LegacyMcpDirs).Count -eq 0) "left: $((Get-LegacyMcpDirs) -join ', ')"
    }
    Check 'without a legacy folder, an approved server gets no hint' {
        $res = Invoke-Submit409 { param($line) return @(1, 'unexpected') } $true
        Assert ($res.Out -match "server 'messages' is already approved") $res.Out
        Assert ($res.Out -notmatch 'remove the server in the dashboard') $res.Out
    }

    Check 'a state file is believed only while sealgate-stdiod still runs under its pid' {
        $savedPath = ${function:Get-StdiodStatePath}
        $savedName = ${function:Get-ProcessNameById}
        $stateFile = Join-Path ([IO.Path]::GetTempPath()) "stdiod-state-$PID.json"
        ${function:Get-StdiodStatePath} = { return $stateFile }.GetNewClosure()
        # pid 100: a running sealgate-stdiod; 200: another program; others: nothing.
        ${function:Get-ProcessNameById} = { param([int]$Id) switch ($Id) { 100 { 'sealgate-stdiod' } 200 { 'notepad' } default { '' } } }
        $write = { param($daemonPid)
            $json = '{"connection_state":"connected","servers":[{"name":"messages","pid":100}]'
            if ($null -ne $daemonPid) { $json += ',"pid":' + $daemonPid }
            Set-Content -Path $stateFile -Value ($json + '}')
        }
        try {
            & $write 300
            Assert ((Get-StdiodLiveConnectionState) -eq '') 'a stopped daemon''s state was believed'
            Assert (-not (Wait-StdiodConnected 1)) 'waited past a stopped daemon''s connected'
            & $write 200
            Assert ((Get-StdiodLiveConnectionState) -eq '') 'a reused pid (another program) was believed'
            & $write 100
            Assert (Wait-StdiodConnected 1) 'a running daemon''s connected was refused'
            & $write $null
            Assert ((Get-StdiodLiveConnectionState) -eq 'connected') 'a state without a pid (older daemon) was refused'
        } finally {
            ${function:Get-StdiodStatePath} = $savedPath
            ${function:Get-ProcessNameById} = $savedName
            Remove-Item $stateFile -Force -ErrorAction SilentlyContinue
        }
    }
    Check 'the stdiod install record id is its own and a valid stdiod name' {
        $script:SG_PROFILE = 'release'
        Assert ((Get-InstallerId) -eq 'messages-release') (Get-InstallerId)
        $script:SG_PROFILE = 'a' * 60
        $id = Get-InstallerId
        Assert ($id.Length -eq 48 -and $id -match '^messages-a+$') $id
        $script:SG_PROFILE = ''
    }
} finally {
    ${function:Get-ProfileArgs} = $savedFns.Prof
    ${function:Get-StdiodActiveExe} = $savedFns.Active
    ${function:Get-StdiodSavedBackend} = $savedFns.Saved
    $script:STDIOD_EXE = $savedExe
    $script:SG_BACKEND_SET = $false
    $script:SG_BACKEND = 'https://dashboard.sealgate.ai'
    $script:MESSAGE_MCP_CHANNEL = ''
    Resolve-McpChannel
    Remove-Item -Path $legacyHome -Recurse -Force -ErrorAction SilentlyContinue
}

if (-not $onWindows) {
    if ($sandbox) { Remove-Item -Path $sandbox -Recurse -Force -ErrorAction SilentlyContinue }
    Write-Host ''
    Write-Host 'sections 5 and 6 need Windows (Scheduled Task, the real daemon exe, Node''s Windows zip): skipped'
    Write-Host ''
    Write-Host "passed: $passes  failed: $($failures.Count)"
    if ($failures.Count -gt 0) {
        Write-Host ('failed: ' + ($failures -join ' | '))
        exit 1
    }
    exit 0
}

Write-Host ''
Write-Host '== 5. real dependency install'
$installDir = Join-Path $env:LOCALAPPDATA 'Programs\sealgate-stdiod'
$nodeDir = Join-Path $installDir 'runtimes\node'
$legacyDir = Join-Path $installDir 'runtimes\message-mcp'

Check 'Ensure-Deps downloads and verifies Node and sealgate-stdiod, and no message-mcp' {
    # Hosted runners ship Node, and a system npx wins over a download (as in
    # install-beeper.ps1). Hide it from this process so the real download
    # path runs, which is the one a fresh Windows box takes.
    $env:Path = (($env:Path -split ';') | Where-Object { $_ -and -not (Test-Path (Join-Path $_ 'npx.cmd')) }) -join ';'
    Assert (-not (Test-Command 'npx.cmd')) 'could not hide the runner Node from PATH'
    Ensure-Deps
    Assert (Test-Path (Join-Path $installDir 'sealgate-stdiod.exe')) 'sealgate-stdiod.exe missing'
    Assert (Test-Path (Join-Path $nodeDir 'npx.cmd')) 'runtimes\node\npx.cmd missing'
    Assert (Test-Path (Join-Path $nodeDir 'node.exe')) 'runtimes\node\node.exe missing'
    Assert (-not (Test-Path $legacyDir)) 'message-mcp was downloaded'
}
Check 'installed binaries run' {
    $v = Invoke-Native (Join-Path $installDir 'sealgate-stdiod.exe') @('--version')
    Assert ($script:LastRc -eq 0 -and $v -match 'sealgate-stdiod') "rc=$($script:LastRc) out=$v"
    Write-Host "       $v"
    $n = Invoke-Native (Join-Path $nodeDir 'node.exe') @('--version')
    Assert ($script:LastRc -eq 0 -and $n -match '^v\d+') "rc=$($script:LastRc) out=$n"
    Write-Host "       node $n"
    $x = Invoke-Native 'cmd.exe' @('/d', '/s', '/c', "`"`"$nodeDir\npx.cmd`" --version`"")
    Assert ($script:LastRc -eq 0 -and $x -match '^\d+\.') "rc=$($script:LastRc) out=$x"
    Write-Host "       npx $x"
}
Check 'both dirs are on the persisted user PATH and resolvable in this process' {
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment')
    $raw = [string]$key.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
    $key.Close()
    $entries = $raw -split ';'
    Assert ($entries -contains $installDir) "user PATH lacks $installDir : $raw"
    Assert ($entries -contains $nodeDir) "user PATH lacks runtimes\node : $raw"
    Assert (Test-Command 'sealgate-stdiod') 'sealgate-stdiod not resolvable'
    Assert (Test-Command 'npx.cmd') 'npx.cmd not resolvable'
}
Check 'Ensure-Deps is idempotent (second run downloads nothing)' {
    $s1 = (Get-Item (Join-Path $installDir 'sealgate-stdiod.exe')).LastWriteTimeUtc
    $n1 = (Get-Item (Join-Path $nodeDir 'node.exe')).LastWriteTimeUtc
    Ensure-Deps
    Assert ((Get-Item (Join-Path $installDir 'sealgate-stdiod.exe')).LastWriteTimeUtc -eq $s1) 'sealgate-stdiod was re-downloaded'
    Assert ((Get-Item (Join-Path $nodeDir 'node.exe')).LastWriteTimeUtc -eq $n1) 'Node was re-downloaded'
}
Check 'update --check: current right after install, exit 0, the daemon only' {
    $r = Run @('update', '--check', '--json')
    Assert ($r.Rc -eq 0) "rc=$($r.Rc) out=$($r.Out)"
    $j = Get-JsonLine $r.Out
    Assert (-not $j.update_available) $r.Out
    Assert ($j.stdiod.owner -eq 'oneliner') $r.Out
    Assert ($j.message_mcp.self_updating -eq $true) "message_mcp is not marked self-updating: $($r.Out)"
    Assert ($j.message_mcp.channel -eq 'stable') "message_mcp channel: $($r.Out)"
    Assert ($r.Out -match 'message-mcp updates itself') $r.Out
}
Check 'update --check: a newer daemon is an update, exit 10' {
    $r = Run @('update', '--check', '--json', '--stdiod-tag', 'v99.0.0')
    Assert ($r.Rc -eq 10) "rc=$($r.Rc) out=$($r.Out)"
    Assert ($r.Out -match '"stdiod":\{[^}]*"update_available":true') $r.Out
}
Check 'update never downgrades' {
    $r = Run @('update', '--check', '--json', '--stdiod-tag', 'v0.0.1')
    Assert ($r.Rc -eq 0) "rc=$($r.Rc) out=$($r.Out)"
    $j = Get-JsonLine $r.Out
    Assert (-not $j.update_available -and -not $j.stdiod.update_available) $r.Out
}
Check 'sealgate-stdiod install refuses without a credential (no task registered)' {
    $out = Invoke-Native 'sealgate-stdiod' @('install')
    Assert ($script:LastRc -ne 0) "install unexpectedly succeeded: $out"
    $null = Invoke-Native 'schtasks' @('/query', '/tn', 'SealGate stdiod')
    Assert ($script:LastRc -ne 0) 'a SealGate stdiod task exists'
}
Check 'doctor without a credential: exit 1, names install, reports npx and the launch' {
    Assert ((Get-StdiodCredentialState) -eq 'absent') "state=$(Get-StdiodCredentialState)"
    $r = Run @('doctor')
    Assert ($r.Rc -eq 1) "rc=$($r.Rc)"
    Assert ($r.Out -match 'not authorized') $r.Out
    Assert ($r.Out -match '\+ npx\.cmd') $r.Out
    Assert ($r.Out -match [regex]::Escape("Messages launch: npx -y $launcherUrl --channel stable")) $r.Out
    Assert ($r.Out -match 'no Scheduled Task installed') $r.Out
    if ($r.Out -match $beeperOnly) { throw "Beeper text in doctor: $($matches[0])" }
}
Check 'status reports npx, the launch, and a legacy binary when one is there' {
    $r = Run @('status')
    Assert ($r.Out -match 'npx: .*npx\.cmd') $r.Out
    Assert ($r.Out -match [regex]::Escape("Messages launch: npx -y $launcherUrl --channel stable")) $r.Out
    Assert ($r.Out -notmatch 'legacy message-mcp binary') $r.Out
    # What an earlier version of this script left; kept for section 6.
    $null = New-Item -ItemType Directory -Force -Path $legacyDir
    [System.IO.File]::WriteAllText((Join-Path $legacyDir 'message-mcp.exe'), 'x')
    $r = Run @('status')
    Assert ($r.Out -match [regex]::Escape("legacy message-mcp binary in $legacyDir")) $r.Out
}
Check 'an earlier version''s folder and user PATH entry are removed' {
    $old = Join-Path $env:LOCALAPPDATA 'Programs\sealgate-message-mcp'
    $null = New-Item -ItemType Directory -Force -Path $old
    [System.IO.File]::WriteAllText((Join-Path $old 'VERSION'), '0.0.1')
    Add-UserPath $old
    Assert (Test-UserPathHas $old) 'setup: not on the user PATH'
    Remove-OldMcpLayout
    Assert (-not (Test-UserPathHas $old)) "user PATH still lists $old"
    Assert (-not (Test-Path $old)) "$old still there"
}

Write-Host ''
Write-Host '== 6. past the human edge: stub credential, supervisor, full install, uninstall'
# The device login needs a person to approve in a browser, so it cannot finish
# here. A stub credential lets 'sealgate-stdiod install' register the
# Scheduled Task, and a full 'install' run goes through every step past login
# against a backend that answers nothing.
# Not sandboxed: it writes the real sealgate-stdiod config, registers the real
# Scheduled Task and purges %APPDATA%\message-mcp. A CI runner only.
if (-not $env:CI) { throw 'section 6 overwrites the real sealgate-stdiod config and purges %APPDATA%\message-mcp; run it on a CI runner only (set CI=1 to force)' }
$cfgRoot = Join-Path $env:USERPROFILE '.config\sealgate-stdiod'
$cfgFile = Join-Path $cfgRoot 'config.toml'
$sid = ((Invoke-Native 'whoami' @('/user', '/fo', 'csv', '/nh')) -split ',')[-1].Trim().Trim('"')
$taskName = "SealGate stdiod $sid"
Write-Host "  task name: $taskName"
function Test-Task { $null = Invoke-Native 'schtasks' @('/query', '/tn', $taskName); return ($script:LastRc -eq 0) }

Check 'full install run: every step past login, against a backend that answers nothing' {
    New-Item -ItemType Directory -Path $cfgRoot -Force | Out-Null
    @"
backend_url = "https://127.0.0.1:9"
client_access_token = "ci-invalid-token"
client_installation_id = "ci-test-installation"
device_id = "ci-runner-device"
"@ | Set-Content -Path $cfgFile -Encoding ASCII
    $env:CONNECT_WAIT = '10'
    try { $r = Run @('install', '--no-open', '--no-skills') } finally { Remove-Item Env:CONNECT_WAIT -ErrorAction SilentlyContinue }
    foreach ($l in ($r.Out -split "`n")) { if ($l -match '^\s*(>>|\+|!|-|action:|x error|fix:)') { Write-Host "       $l" } }
    Assert ($r.Rc -eq 0) "rc=$($r.Rc)"
    foreach ($needle in @(
            'using the backend this device is authorized to: https://127.0.0.1:9',
            'could not verify the saved credential',
            'npx and sealgate-stdiod present',
            'daemon installed and supervised',
            'has not connected yet',
            "not registering the 'messages' server",
            'SealGate side wired',
            'mcp_url: https://127.0.0.1:9/mcp')) {
        Assert ($r.Out -match [regex]::Escape($needle)) "missing '$needle'"
    }
    if ($r.Out -match $beeperOnly) { throw "Beeper text in install: $($matches[0])" }
    Assert (Test-Task) "task '$taskName' not registered"
    Assert (Test-Path (Join-Path $legacyDir 'message-mcp.exe')) 'install removed the legacy binary'
}

Check 'the server add call is the launcher launch, verbatim' {
    # A stand-in sealgate-stdiod first on PATH records the call the connected
    # path makes (the stub backend never connects, so install stops before it).
    $shim = New-TestDir
    $savedPath = $env:Path
    try {
        [System.IO.File]::WriteAllText((Join-Path $shim 'sealgate-stdiod.cmd'), "@echo off`r`necho %*>>`"%~dp0calls.log`"`r`necho Request 1 auto-approved`r`nexit /b 0`r`n")
        $env:Path = "$shim;$env:Path"
        $script:PROFILE_OK = $false; $script:SG_PROFILE = ''; $script:SG_PROFILE_WANTED = $null
        $script:SERVER_NAME = 'messages'
        foreach ($ch in @('stable', 'demo')) {
            Remove-Item (Join-Path $shim 'calls.log') -Force -ErrorAction SilentlyContinue
            $script:MCP_CHANNEL = $ch
            Submit-MessagesServer
            $calls = @(Get-Content (Join-Path $shim 'calls.log') | ForEach-Object { $_.Trim() })
            $add = @($calls | Where-Object { $_ -match '\bserver add\b' })
            Assert ($add.Count -eq 1) "server add calls: $($calls -join ' | ')"
            Assert ($add[0] -cmatch ('(^|\s)' + [regex]::Escape((Get-AddLine $ch)) + '$')) "recorded: $($add[0])"
        }
    } finally {
        $env:Path = $savedPath
        $script:MCP_CHANNEL = 'stable'
        $script:PROFILE_OK = $false; $script:SG_PROFILE = ''; $script:SG_PROFILE_WANTED = $null
        Remove-Item $shim -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# The record the run above wrote, named after this script and its profile.
$records = Join-Path $cfgRoot 'installs'
$mine = @(Get-ChildItem -Path $records -Filter 'messages-*.json' -ErrorAction SilentlyContinue)
Write-Host "  install records: $((@(Get-ChildItem -Path $records -Filter '*.json' -ErrorAction SilentlyContinue) | ForEach-Object Name) -join ', ')"

if ($mine.Count -ne 1) {
    Check 'install wrote its own stdiod install record' { throw "records: $($mine.Name -join ', ')" }
} else {
    $profileName = ([System.IO.Path]::GetFileNameWithoutExtension($mine[0].Name)) -replace '^messages-', ''
    Check 'uninstall with another install on the daemon: task kept, legacy binary removed' {
        # What install-beeper.ps1 leaves for the same profile.
        $other = Join-Path $records "oneliner-$profileName.json"
        $rec = [ordered]@{ id = "oneliner-$profileName"; profile = $profileName; bin = (Join-Path $installDir 'sealgate-stdiod.exe') }
        [System.IO.File]::WriteAllText($other, (ConvertTo-Json -InputObject $rec -Compress))
        try {
            $r = Run @('uninstall', '--yes')
            foreach ($l in ($r.Out -split "`n")) { if ($l -match '^\s*(>>|\+|!|-|action:|x error|fix:|Kept)') { Write-Host "       $l" } }
            Assert ($r.Rc -eq 0) "rc=$($r.Rc) out=$($r.Out)"
            Assert (Test-Task) 'the task was removed though another install uses it'
            Assert ($r.Out -match "kept the daemon running for: oneliner-$profileName") $r.Out
            Assert ($r.Out -match [regex]::Escape("removed $legacyDir")) $r.Out
            Assert (-not (Test-Path $legacyDir)) "$legacyDir still there"
            Assert (Test-Path (Join-Path $nodeDir 'npx.cmd')) 'uninstall removed Node, which other installs use'
            Assert (-not (Test-Path $mine[0].FullName)) 'this script''s install record is still there'
            Assert (Test-Path $other) 'the other install''s record was removed'
        } finally {
            Remove-Item $other -Force -ErrorAction SilentlyContinue
        }
    }
    Check 'uninstall as the last install: the task goes, and a legacy binary with it' {
        # Put this script's part back, then remove it with nothing else left.
        $env:CONNECT_WAIT = '5'
        try { $null = Run @('install', '--no-open', '--no-skills') } finally { Remove-Item Env:CONNECT_WAIT -ErrorAction SilentlyContinue }
        Assert (Test-Task) 'reinstall did not register the task'
        $null = New-Item -ItemType Directory -Force -Path $legacyDir
        [System.IO.File]::WriteAllText((Join-Path $legacyDir 'message-mcp.exe'), 'x')
        $r = Run @('uninstall', '--yes')
        Assert ($r.Rc -eq 0) "rc=$($r.Rc) out=$($r.Out)"
        Assert (-not (Test-Task)) 'the task is still registered'
        Assert (-not (Test-Path $legacyDir)) "$legacyDir still there"
    }
}
Check 'uninstall --purge refuses non-interactively without --yes, and deletes the data with it' {
    $data = Join-Path $env:APPDATA 'message-mcp'
    New-Item -ItemType Directory -Force -Path $data | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $data 'accounts.db'), 'x')
    $r = Run @('uninstall', '--purge')
    Assert ($r.Rc -eq 1 -and $r.Out -match 'refusing to run a confirming action non-interactively') $r.Out
    Assert (Test-Path $data) 'data deleted without --yes'
    # The daemon is already gone, so its own uninstall step may complain;
    # the data must go either way.
    $r = Run @('uninstall', '--purge', '--yes')
    Write-Host "       uninstall --purge --yes exit $($r.Rc)"
    Assert ($r.Out -match [regex]::Escape("removed $data")) $r.Out
    Assert (-not (Test-Path $data)) 'data still there after --purge --yes'
}
$null = Invoke-Native 'sealgate-stdiod' @('uninstall')

Write-Host ''
Write-Host "passed: $passes  failed: $($failures.Count)"
if ($failures.Count -gt 0) {
    Write-Host ('failed: ' + ($failures -join ' | '))
    exit 1
}
exit 0
