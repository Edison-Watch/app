#Requires -Version 5.1
<#
.SYNOPSIS
  CI checks for install-messages.ps1 on a real Windows runner.

.DESCRIPTION
  Run by .github/workflows/stdiod-installer-messages-windows.yml under BOTH Windows
  PowerShell 5.1 and PowerShell 7, since the installer promises to work on
  the 5.1 that every Windows box ships. Nothing here needs a SealGate account,
  a browser or a real message-mcp release: the device login is a human step,
  and message-mcp is served from a fake release built here (a stub
  message-mcp.exe in a zip, with its checksums.txt), reached through
  MESSAGE_MCP_DOWNLOAD_BASE.

  Sections 1 to 4 also run on macOS/Linux under pwsh (the installer itself
  refuses to run there; these sections call its functions directly):
    1. static: parse, PSScriptAnalyzer (errors only), 5.1-only syntax, no
       Beeper-only code left
    2. CLI surface: help, mcp-url, flag errors, exit codes, one-liner forms
    3. dry run: the full install preview must not touch the machine
    4. message-mcp download against the fake release: verify, unpack, stable
       path, VERSION receipt, update, no downgrade, checksum refusals
  Windows only:
    5. real deps: sealgate-stdiod downloaded and verified, message-mcp from
       the fake release, update --check for both, doctor without a credential
    6. past the human edge: stub credential, Scheduled Task, a full install
       run, and uninstall keeping a daemon another install still uses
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
    if ($code -match 'BEEPER_|MCP_PKG|NODE_VERSION|Install-NodeUserspace') { throw "found: $($matches[0])" }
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
    foreach ($needle in @('--mcp-tag', 'MESSAGE_MCP_TAG', '--purge', 'default messages)', '--no-skills', '--stdiod-tag')) {
        Assert ($r.Out -match [regex]::Escape($needle)) "help lacks $needle"
    }
    if ($r.Out -match $beeperOnly) { throw "Beeper text in help: $($matches[0])" }
    foreach ($gone in @('--oauth-wait', '--beeper-wait', '--no-preauth', '--node-version')) {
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
Check 'mcp-url --json --demo prints valid JSON with the demo backend and the stable exe path' {
    $r = Run @('mcp-url', '--json', '--demo')
    Assert ($r.Rc -eq 0) "rc=$($r.Rc)"
    $j = ($r.Out -split "`n" | Where-Object { $_ -like '{*' } | Select-Object -First 1) | ConvertFrom-Json
    Assert ($j.mcp_url -eq 'https://demo-dashboard.sealgate.ai/mcp') "mcp_url=$($j.mcp_url)"
    Assert ($j.server -eq 'messages') "server=$($j.server)"
    Assert ($j.message_mcp -match 'sealgate-stdiod[\\/]runtimes[\\/]message-mcp[\\/]message-mcp\.exe$') "message_mcp=$($j.message_mcp)"
    Assert ($j.command -ceq 'message-mcp') "command=$($j.command)"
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
    $r = Run @('install', '--mcp-tag', '--no-open')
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
    $mcpDir = Join-Path $localApp 'Programs\sealgate-stdiod\runtimes\message-mcp'
    $before = @((Test-Path $stdiodDir), (Test-Path $mcpDir))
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
            'Checking prerequisites', "dep 'message-mcp' missing; would download message-mcp-windows-amd64.zip",
            'would run: sealgate-stdiod login --backend https://demo-dashboard.sealgate.ai --no-open',
            'would run: sealgate-stdiod install', 'runtimes',
            'SealGate side wired', "link my WhatsApp", 'mcp_url: https://demo-dashboard.sealgate.ai/mcp')) {
        Assert ($r.Out -match [regex]::Escape($needle)) "missing '$needle' in:`n$($r.Out)"
    }
    if ($r.Out -match $beeperOnly) { throw "Beeper text in the preview: $($matches[0])" }
    Assert ($r.Out -match "unpack message-mcp\.exe into [^\n]*sealgate-stdiod[\\/]runtimes[\\/]message-mcp") "message-mcp not headed for the daemon's runtimes folder:`n$($r.Out)"
    Assert (-not ($r.Out -match 'user PATH')) "the preview changes PATH:`n$($r.Out)"
    # Exactly the marketplace launch: the bare command, nothing after it.
    Assert ($r.Out -match '(?m)would run: sealgate-stdiod server add messages --display-name Messages --command message-mcp\s*$') "server add is not the bare launch:`n$($r.Out)"
    $after = @((Test-Path $stdiodDir), (Test-Path $mcpDir))
    Assert (($before -join ',') -eq ($after -join ',')) 'dry run created an install dir'
}

Write-Host ''
Write-Host '== 4. message-mcp from a fake release'
# Dot-sourcing the installer defines its functions and returns before the
# dispatch (its own guard), so its steps can be called one by one.
. $Script
Initialize-Colors
$script:ASSUME_YES = $true
$script:INSTALL_DEPS = $true

# The fake release: one folder per tag under $rel, each with the zip and a
# checksums.txt, as on GitHub. On Windows the stub is a real exe that answers
# --version; elsewhere any bytes do, and --version is answered below.
$rel = New-TestDir
$asset = 'message-mcp-windows-amd64.zip'
function New-StubExe([string]$Path, [string]$Version) {
    if ($onWindows) {
        $csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
        if (-not (Test-Path $csc)) { $csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe' }
        $src = "$Path.cs"
        [System.IO.File]::WriteAllText($src, "class P { static int Main(string[] a) { System.Console.WriteLine(""message-mcp $Version""); return 0; } }")
        $null = & $csc /nologo /target:exe "/out:$Path" $src
        if ($LASTEXITCODE -ne 0) { throw "csc failed for $Path" }
        Remove-Item $src -Force
    } else {
        [System.IO.File]::WriteAllText($Path, "stub message-mcp $Version")
    }
}
# $Layout: 'ok', 'badsum' (checksums.txt names another hash), 'nosums' (no
# checksums.txt), 'absent' (checksums.txt lists only another asset),
# 'nested' (the exe in a subfolder of the zip).
function New-FakeRelease([string]$Tag, [string]$Layout = 'ok') {
    $dir = Join-Path $rel $Tag
    $stage = Join-Path $dir 'stage'
    $null = New-Item -ItemType Directory -Force -Path $stage
    $exeDir = if ($Layout -eq 'nested') { Join-Path $stage 'bin' } else { $stage }
    $null = New-Item -ItemType Directory -Force -Path $exeDir
    New-StubExe (Join-Path $exeDir 'message-mcp.exe') ($Tag -replace '^v', '')
    [System.IO.File]::WriteAllText((Join-Path $stage 'LICENSE'), 'test')
    $zip = Join-Path $dir $asset
    Compress-Archive -Path (Join-Path $stage '*') -DestinationPath $zip -Force
    Remove-Item $stage -Recurse -Force
    $hash = (Get-FileHash -Path $zip -Algorithm SHA256).Hash.ToLowerInvariant()
    switch ($Layout) {
        'badsum' { $hash = ('0' * 64) }
        'absent' { }
    }
    $name = if ($Layout -eq 'absent') { 'message-mcp-linux-amd64.tar.gz' } else { $asset }
    if ($Layout -ne 'nosums') {
        [System.IO.File]::WriteAllText((Join-Path $dir 'checksums.txt'), "$hash  $name`n$('1' * 64)  message-mcp-darwin-arm64.tar.gz`n")
    }
}
New-FakeRelease 'v0.0.1'
New-FakeRelease 'v0.0.2'
New-FakeRelease 'v0.0.3' 'badsum'
New-FakeRelease 'v0.0.4' 'nosums'
New-FakeRelease 'v0.0.5' 'absent'
New-FakeRelease 'v0.0.6' 'nested'
$relUrl = [System.Uri]::new($rel).AbsoluteUri

if (-not $onWindows) {
    # No Windows exe runs here: answer message-mcp.exe --version the way the
    # real one does, and fail every other native call.
    function Invoke-Native([string]$File, [string[]]$ArgList) {
        if ($File -like '*message-mcp.exe' -and $ArgList -contains '--version') { $script:LastRc = 0; return 'message-mcp 0.0.0-stub' }
        $script:LastRc = 127
        return "command not found: $File"
    }
}

# A private install folder for this section.
$mcpHome = New-TestDir
$saved = @{ Dir = $script:MCP_DIR; Exe = $script:MCP_EXE; Ver = $script:MCP_VERSION_FILE }
$script:MCP_DIR = Join-Path $mcpHome 'Programs\sealgate-stdiod\runtimes\message-mcp'
$script:MCP_EXE = Join-Path $script:MCP_DIR 'message-mcp.exe'
$script:MCP_VERSION_FILE = Join-Path $script:MCP_DIR 'VERSION'
$script:MESSAGE_MCP_DOWNLOAD_BASE = $relUrl
function Use-McpTag([string]$Tag) {
    $script:MESSAGE_MCP_TAG = $Tag
    $script:MCP_TARGET_RESOLVED = $false
    $script:MCP_TARGET_TAG = ''
    $script:MCP_NO_RELEASE = $false
    $script:MCP_UPGRADED = $false
}
function Get-ExeHash { return (Get-FileHash -Path $script:MCP_EXE -Algorithm SHA256).Hash }

try {
    Check 'missing message-mcp is installed from the release, verified, at the stable path' {
        Use-McpTag 'v0.0.1'
        Ensure-MessageMcp
        Assert (Test-Path $script:MCP_EXE) 'message-mcp.exe missing'
        Assert ((Get-Content -Raw $script:MCP_VERSION_FILE).Trim() -eq '0.0.1') "VERSION: $(Get-Content -Raw $script:MCP_VERSION_FILE)"
        Assert ((Get-MessageMcpInstalledVersion) -eq '0.0.1') "installed: $(Get-MessageMcpInstalledVersion)"
        Assert (-not $script:MCP_UPGRADED) 'a first install counts as an upgrade (it would restart the daemon)'
        Assert (-not (Test-Path (Join-Path $script:MCP_DIR 'LICENSE'))) 'the zip''s other files were copied too'
        $left = @(Get-ChildItem $script:MCP_DIR | Where-Object { $_.Name -match '\.(new|old)-' })
        Assert ($left.Count -eq 0) "leftovers: $($left.Name -join ', ')"
        $tmp = @(Get-ChildItem ([System.IO.Path]::GetTempPath()) -Filter 'install-messages-mcp-*' -ErrorAction SilentlyContinue)
        Assert ($tmp.Count -eq 0) "temp folders left: $($tmp.Name -join ', ')"
    }
    Check 'the same release again changes nothing' {
        $h = Get-ExeHash
        $stamp = (Get-Item $script:MCP_EXE).LastWriteTimeUtc
        Use-McpTag 'v0.0.1'
        Ensure-MessageMcp
        Assert ((Get-Item $script:MCP_EXE).LastWriteTimeUtc -eq $stamp) 'the exe was rewritten'
        Assert ((Get-ExeHash) -eq $h) 'the exe changed'
    }
    Check 'a newer release (tag given without v) replaces the exe in place and marks an upgrade' {
        $h = Get-ExeHash
        Use-McpTag '0.0.2'
        Ensure-MessageMcp
        Assert ((Get-MessageMcpInstalledVersion) -eq '0.0.2') "installed: $(Get-MessageMcpInstalledVersion)"
        Assert ((Get-ExeHash) -ne $h) 'the exe did not change'
        Assert $script:MCP_UPGRADED 'not marked as an upgrade'
    }
    Check 'an older release is not a downgrade target' {
        $h = Get-ExeHash
        Use-McpTag 'v0.0.1'
        Ensure-MessageMcp
        Assert ((Get-MessageMcpInstalledVersion) -eq '0.0.2') "installed: $(Get-MessageMcpInstalledVersion)"
        Assert ((Get-ExeHash) -eq $h) 'the exe changed'
    }
    Check 'checksum mismatch: refused with a fix line, installed exe untouched' {
        $h = Get-ExeHash
        Use-McpTag 'v0.0.3'
        $died = ''
        try { Ensure-MessageMcp } catch { $died = $_.Exception.Message; $fix = $_.Exception.Data['fix'] }
        Assert ($died -match 'checksum mismatch for message-mcp-windows-amd64\.zip') "no refusal: [$died]"
        Assert ($died -match 'expected 0{64}') $died
        Assert ($fix -match '--mcp-tag') "fix: $fix"
        Assert ((Get-ExeHash) -eq $h) 'the exe changed'
        Assert ((Get-MessageMcpInstalledVersion) -eq '0.0.2') "installed: $(Get-MessageMcpInstalledVersion)"
    }
    Check 'asset missing from checksums.txt: refused as a mismatch' {
        Use-McpTag 'v0.0.5'
        $died = ''
        try { $null = Install-MessageMcp } catch { $died = $_.Exception.Message }
        Assert ($died -match 'checksum mismatch.*expected <absent>') "no refusal: [$died]"
    }
    Check 'no checksums.txt: the unverified download is refused' {
        Use-McpTag 'v0.0.4'
        $ok = Install-MessageMcp *>&1 | ForEach-Object { $_ }
        Assert ($ok -contains $false) "installed without checksums: $ok"
        Assert ((Get-MessageMcpInstalledVersion) -eq '0.0.2') "installed: $(Get-MessageMcpInstalledVersion)"
    }
    Check 'an update that cannot be verified dies and keeps the installed one' {
        Use-McpTag 'v0.0.4'
        $died = ''
        try { Ensure-MessageMcp } catch { $died = $_.Exception.Message }
        Assert ($died -match 'could not update message-mcp to v0\.0\.4.*0\.0\.2 is still installed') "[$died]"
    }
    Check 'exe not at the zip root: refused' {
        Use-McpTag 'v0.0.6'
        $ok = Install-MessageMcp *>&1 | ForEach-Object { $_ }
        Assert ($ok -contains $false) "installed a nested exe: $ok"
        Assert ((Get-MessageMcpInstalledVersion) -eq '0.0.2') "installed: $(Get-MessageMcpInstalledVersion)"
    }
    Check 'a tag the release folder does not have: refused' {
        Use-McpTag 'v9.9.9'
        $ok = Install-MessageMcp *>&1 | ForEach-Object { $_ }
        Assert ($ok -contains $false) "installed from nothing: $ok"
    }
    Check 'no release at all: a fresh install says so and does not fall back' {
        Remove-Item $script:MCP_DIR -Recurse -Force
        Use-McpTag ''
        # What Get-LatestMessageMcpTag reports for a repo without releases.
        $script:MCP_TARGET_RESOLVED = $true; $script:MCP_TARGET_TAG = ''; $script:MCP_NO_RELEASE = $true
        $died = ''
        try { Ensure-MessageMcp } catch { $died = $_.Exception.Message }
        Assert ($died -match 'message-mcp has no release yet') "[$died]"
        Assert (-not (Test-Path $script:MCP_EXE)) 'something was installed'
    }
    Check 'served over HTTP (not file://), the download works the same' {
        $py = @('python3', 'python') | Where-Object { Get-Command $_ -ErrorAction SilentlyContinue } | Select-Object -First 1
        if (-not $py) { throw 'no python on this machine for a local HTTP server' }
        $l = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0); $l.Start(); $port = $l.LocalEndpoint.Port; $l.Stop()
        $srv = Start-Process -FilePath (Get-Command $py).Source -ArgumentList @('-m', 'http.server', "$port", '--bind', '127.0.0.1', '--directory', $rel) -PassThru -RedirectStandardOutput (Join-Path $mcpHome 'http.out') -RedirectStandardError (Join-Path $mcpHome 'http.err')
        try {
            $up = $false
            for ($i = 0; $i -lt 40 -and -not $up; $i++) {
                try { $null = Invoke-WebRequest -Uri "http://127.0.0.1:$port/v0.0.1/checksums.txt" -UseBasicParsing -TimeoutSec 2; $up = $true } catch { Start-Sleep -Milliseconds 250 }
            }
            Assert $up 'the local HTTP server did not come up'
            $script:MESSAGE_MCP_DOWNLOAD_BASE = "http://127.0.0.1:$port"
            Use-McpTag 'v0.0.2'
            Ensure-MessageMcp
            Assert ((Get-MessageMcpInstalledVersion) -eq '0.0.2') "installed: $(Get-MessageMcpInstalledVersion)"
            Use-McpTag 'v0.0.3'
            $died = ''
            try { Ensure-MessageMcp } catch { $died = $_.Exception.Message }
            Assert ($died -match 'checksum mismatch') "no refusal over HTTP: [$died]"
        } finally {
            Stop-Process -Id $srv.Id -Force -ErrorAction SilentlyContinue
            $script:MESSAGE_MCP_DOWNLOAD_BASE = $relUrl
        }
    }
    Check 'the registered command is the bare marketplace launch, no path and no args' {
        $a = Get-ServerAddArgs 'messages'
        $i = [array]::IndexOf($a, '--command')
        Assert ($i -ge 0 -and $a[$i + 1] -ceq 'message-mcp' -and $i + 2 -eq $a.Count) "args: $($a -join ' ')"
        Assert (-not ($a -match '^--arg')) "args: $($a -join ' ')"
        Assert ($a -contains 'Messages') "no display name: $($a -join ' ')"
    }
    Check 'the command resolves the way the daemon resolves it: first folder wins, PATHEXT order' {
        $first = Join-Path $mcpHome 'other'; $ours = Join-Path $mcpHome 'ours'
        $null = New-Item -ItemType Directory -Force -Path $first, $ours
        [System.IO.File]::WriteAllText((Join-Path $ours 'message-mcp.exe'), 'x')
        Assert ((Find-McpOnPath @($first, $ours)) -eq (Join-Path $ours 'message-mcp.exe')) 'not found in the second folder'
        [System.IO.File]::WriteAllText((Join-Path $first 'message-mcp.cmd'), 'x')
        Assert ((Find-McpOnPath @($first, $ours)) -eq (Join-Path $first 'message-mcp.cmd')) 'an earlier folder does not shadow'
        [System.IO.File]::WriteAllText((Join-Path $first 'message-mcp.exe'), 'x')
        Assert ((Find-McpOnPath @($first, $ours)) -eq (Join-Path $first 'message-mcp.exe')) '.exe does not come before .cmd'
        Assert ((Find-McpOnPath @((Join-Path $mcpHome 'none'))) -eq '') 'found in an empty PATH'
    }
    Check 'message-mcp goes in the runtimes folder the daemon at hand searches' {
        $one = Join-Path (Join-Path $mcpHome 'Programs') 'sealgate-stdiod'
        Assert ((Get-McpDirFor (Join-Path $one 'sealgate-stdiod.exe')) -eq (Join-Path $one 'runtimes\message-mcp')) 'one-liner layout'
        $res = Join-Path (Join-Path $mcpHome 'SealGate') 'resources'
        $desk = Join-Path (Join-Path $res 'bin') 'sealgate-stdiod.exe'
        Assert ((Get-McpDirFor $desk) -eq (Join-Path $res 'runtimes\message-mcp')) "desktop layout: $(Get-McpDirFor $desk)"
    }
    Check 'the daemon searches PATH first, then its runtimes folders (PATH wins)' {
        $bin = Join-Path $mcpHome 'daemon'
        $rt = Join-Path (Join-Path $bin 'runtimes') 'message-mcp'
        $null = New-Item -ItemType Directory -Force -Path $rt
        [System.IO.File]::WriteAllText((Join-Path $rt 'message-mcp.exe'), 'x')
        $dirs = Get-RuntimeDirsFor (Join-Path $bin 'sealgate-stdiod.exe')
        Assert ($dirs -contains $rt) "runtimes dirs: $($dirs -join ', ')"
        Assert ((Find-McpOnPath (@() + $dirs)) -eq (Join-Path $rt 'message-mcp.exe')) 'not found in runtimes'
        $onPath = Join-Path $mcpHome 'onpath'
        $null = New-Item -ItemType Directory -Force -Path $onPath
        [System.IO.File]::WriteAllText((Join-Path $onPath 'message-mcp.exe'), 'x')
        Assert ((Find-McpOnPath (@($onPath) + $dirs)) -eq (Join-Path $onPath 'message-mcp.exe')) 'PATH does not win over runtimes'
    }
    Check 'the minimum daemon version is the first one that searches runtimes\message-mcp' {
        Assert ($script:MIN_STDIOD_VERSION -eq '0.6.29') $script:MIN_STDIOD_VERSION
        $savedV = ${function:Get-StdiodInstalledVersion}; $savedO = ${function:Get-StdiodOwner}
        try {
            ${function:Get-StdiodOwner} = { return 'oneliner' }
            ${function:Get-StdiodInstalledVersion} = { return '0.6.28' }
            $out = (Test-StdiodFindsMcp 6>&1 | ForEach-Object { "$_" }) -join "`n"
            Assert ($out -match 'False') "0.6.28 accepted: $out"
            Assert ($out -match 'needs 0\.6\.29 or newer') $out
            Assert ($out -match 'action: update it once 0\.6\.29 is released') $out
            ${function:Get-StdiodInstalledVersion} = { return '0.6.29' }
            Assert (Test-StdiodFindsMcp) '0.6.29 refused'
        } finally { ${function:Get-StdiodInstalledVersion} = $savedV; ${function:Get-StdiodOwner} = $savedO }
    }
    # A 409 from 'server add': this device's own pending request is withdrawn
    # and the add retried under the same name; a name held elsewhere falls
    # back to <name>-<uid3>. sealgate-stdiod is replaced by a stand-in that
    # answers from $answers and records each call.
    function Invoke-Submit409([scriptblock]$Answer) {
        $saved409 = @{
            Native = ${function:Invoke-Native}; Suffix = ${function:Get-StdiodUidSuffix}
            Reg = ${function:Test-ServerRegistered}; Prof = ${function:Get-ProfileArgs}
        }
        $script:SETTLE_WAIT = 0
        $script:calls409 = New-Object System.Collections.Generic.List[string]
        $script:answer409 = $Answer
        try {
            ${function:Invoke-Native} = { param([string]$File, [string[]]$ArgList)
                $line = $ArgList -join ' '
                $script:calls409.Add($line)
                $a = & $script:answer409 $line
                $script:LastRc = $a[0]
                return $a[1]
            }
            ${function:Get-StdiodUidSuffix} = { return 'u42' }
            ${function:Test-ServerRegistered} = { return $false }
            ${function:Get-ProfileArgs} = { return @() }
            $script:SERVER_NAME = 'messages'
            $script:DRY_RUN = $false
            $host409 = Submit-MessagesServer 6>&1 | ForEach-Object { "$_" }
            return @{ Calls = @($script:calls409); Out = ($host409 -join "`n"); Name = $script:SERVER_NAME }
        } finally {
            ${function:Invoke-Native} = $saved409.Native; ${function:Get-StdiodUidSuffix} = $saved409.Suffix
            ${function:Test-ServerRegistered} = $saved409.Reg; ${function:Get-ProfileArgs} = $saved409.Prof
            $script:SERVER_NAME = 'messages'
        }
    }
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
        Assert (($res.Calls -join ' | ') -ceq 'server add messages --display-name Messages --command message-mcp | server remove messages | server add messages --display-name Messages --command message-mcp') ($res.Calls -join ' | ')
        Assert ($res.Out -match "withdrew this device's pending request for 'messages'") $res.Out
        Assert ($res.Name -eq 'messages') "name=$($res.Name)"
        Assert ($res.Out -notmatch 'HTTP 409') "the handled 409 was shown raw:`n$($res.Out)"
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
    Check 'a 409 on a name held elsewhere: retried once as <name>-<uid3>' {
        $res = Invoke-Submit409 {
            param($line)
            if ($line -like 'server remove *') { return @(1, 'error: no pending request named messages') }
            if ($line -like 'server add messages *') { return @(1, 'error: HTTP 409 Conflict: name taken') }
            if ($line -like 'server add messages-u42 *') { return @(0, 'Submitted request 9 for approval') }
            return @(1, '')
        }
        $tryOnce = 'server add messages --display-name Messages --command message-mcp | server remove messages'
        Assert (($res.Calls -join ' | ') -ceq "$tryOnce | $tryOnce | $tryOnce | server add messages-u42 --display-name Messages --command message-mcp") ($res.Calls -join ' | ')
        Assert ($res.Out -match "'messages' is held by another device or user on this backend; retrying as 'messages-u42'") $res.Out
        Assert ($res.Out -match 'may need an admin to approve it') $res.Out
        Assert ($res.Out -notmatch 'HTTP 409') "the handled 409 was shown raw:`n$($res.Out)"
        Assert ($script:SERVER_STATE -eq 'pending') "state=$($script:SERVER_STATE)"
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
    $script:MCP_DIR = $saved.Dir; $script:MCP_EXE = $saved.Exe; $script:MCP_VERSION_FILE = $saved.Ver
    Use-McpTag ''
    Remove-Item -Path $mcpHome -Recurse -Force -ErrorAction SilentlyContinue
}

if (-not $onWindows) {
    Remove-Item -Path $rel -Recurse -Force -ErrorAction SilentlyContinue
    if ($sandbox) { Remove-Item -Path $sandbox -Recurse -Force -ErrorAction SilentlyContinue }
    Write-Host ''
    Write-Host 'sections 5 and 6 need Windows (Scheduled Task, the real daemon exe): skipped'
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
$mcpDir = Join-Path $installDir 'runtimes\message-mcp'
# Child runs (Run) read these; this process has them set already.
$env:MESSAGE_MCP_DOWNLOAD_BASE = $relUrl
$env:MESSAGE_MCP_TAG = 'v0.0.1'
$script:MESSAGE_MCP_DOWNLOAD_BASE = $relUrl
Use-McpTag 'v0.0.1'

Check 'Ensure-Deps downloads and verifies sealgate-stdiod and message-mcp, and no Node' {
    Ensure-Deps
    Assert (Test-Path (Join-Path $installDir 'sealgate-stdiod.exe')) 'sealgate-stdiod.exe missing'
    Assert (Test-Path (Join-Path $mcpDir 'message-mcp.exe')) 'message-mcp.exe missing'
    Assert (-not (Test-Path (Join-Path $installDir 'runtimes\node'))) 'Node was installed'
}
Check 'installed binaries run' {
    $v = Invoke-Native (Join-Path $installDir 'sealgate-stdiod.exe') @('--version')
    Assert ($script:LastRc -eq 0 -and $v -match 'sealgate-stdiod') "rc=$($script:LastRc) out=$v"
    Write-Host "       $v"
    $m = Invoke-Native (Join-Path $mcpDir 'message-mcp.exe') @('--version')
    Assert ($script:LastRc -eq 0 -and $m -match '^message-mcp 0\.0\.1') "rc=$($script:LastRc) out=$m"
}
Check 'the daemon dir is on the persisted user PATH; message-mcp''s runtimes folder is not' {
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment')
    $raw = [string]$key.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
    $key.Close()
    Assert (($raw -split ';') -contains $installDir) "user PATH lacks $installDir : $raw"
    Assert (-not (Test-UserPathHas $mcpDir)) "user PATH lists $mcpDir : $raw"
    Assert (Test-Command 'sealgate-stdiod') 'sealgate-stdiod not resolvable'
}
Check 'Ensure-Deps is idempotent (second run downloads nothing)' {
    $s1 = (Get-Item (Join-Path $installDir 'sealgate-stdiod.exe')).LastWriteTimeUtc
    $m1 = (Get-Item (Join-Path $mcpDir 'message-mcp.exe')).LastWriteTimeUtc
    Ensure-Deps
    Assert ((Get-Item (Join-Path $installDir 'sealgate-stdiod.exe')).LastWriteTimeUtc -eq $s1) 'sealgate-stdiod was re-downloaded'
    Assert ((Get-Item (Join-Path $mcpDir 'message-mcp.exe')).LastWriteTimeUtc -eq $m1) 'message-mcp was re-downloaded'
}
Check 'update --check: both current right after install, exit 0' {
    $r = Run @('update', '--check', '--json')
    Assert ($r.Rc -eq 0) "rc=$($r.Rc) out=$($r.Out)"
    $j = ($r.Out -split "`n" | Where-Object { $_ -like '{*' } | Select-Object -First 1) | ConvertFrom-Json
    Assert (-not $j.update_available) $r.Out
    Assert ($j.stdiod.owner -eq 'oneliner') $r.Out
    Assert ($j.message_mcp.installed -eq '0.0.1' -and $j.message_mcp.latest -eq '0.0.1') $r.Out
}
Check 'update --check: a newer message-mcp is an update, exit 10' {
    $r = Run @('update', '--check', '--json', '--mcp-tag', 'v0.0.2')
    Assert ($r.Rc -eq 10) "rc=$($r.Rc) out=$($r.Out)"
    Assert ($r.Out -match '"message_mcp":\{[^}]*"update_available":true') $r.Out
    Assert ($r.Out -match 'update available: message-mcp 0\.0\.1 -> 0\.0\.2') $r.Out
}
Check 'update --check: a newer daemon is an update, exit 10' {
    $r = Run @('update', '--check', '--json', '--stdiod-tag', 'v99.0.0')
    Assert ($r.Rc -eq 10) "rc=$($r.Rc) out=$($r.Out)"
    Assert ($r.Out -match '"stdiod":\{[^}]*"update_available":true') $r.Out
}
Check 'update never downgrades either one' {
    $r = Run @('update', '--check', '--json', '--stdiod-tag', 'v0.0.1', '--mcp-tag', 'v0.0.0')
    Assert ($r.Rc -eq 0) "rc=$($r.Rc) out=$($r.Out)"
    $j = ($r.Out -split "`n" | Where-Object { $_ -like '{*' } | Select-Object -First 1) | ConvertFrom-Json
    Assert (-not $j.update_available -and -not $j.stdiod.update_available -and -not $j.message_mcp.update_available) $r.Out
    Assert ($r.Out -match 'message-mcp 0\.0\.1 is newer than the newest release \(0\.0\.0\); left as is') $r.Out
}
Check 'update moves message-mcp to the newer release (no task yet: nothing to restart)' {
    $r = Run @('update', '--mcp-tag', 'v0.0.2')
    Assert ($r.Rc -eq 0) "rc=$($r.Rc) out=$($r.Out)"
    Assert ((Get-Content -Raw (Join-Path $mcpDir 'VERSION')).Trim() -eq '0.0.2') (Get-Content -Raw (Join-Path $mcpDir 'VERSION'))
    $m = Invoke-Native (Join-Path $mcpDir 'message-mcp.exe') @('--version')
    Assert ($m -match '^message-mcp 0\.0\.2') $m
    Assert ($r.Out -match 'no Scheduled Task yet') $r.Out
}
Check 'update refuses a bad checksum and keeps the installed message-mcp' {
    $r = Run @('update', '--mcp-tag', 'v0.0.3')
    Assert ($r.Rc -eq 1) "rc=$($r.Rc) out=$($r.Out)"
    Assert ($r.Out -match 'checksum mismatch') $r.Out
    Assert ((Get-Content -Raw (Join-Path $mcpDir 'VERSION')).Trim() -eq '0.0.2') 'VERSION changed'
}
$env:MESSAGE_MCP_TAG = 'v0.0.2'
Use-McpTag 'v0.0.2'
Check 'sealgate-stdiod install refuses without a credential (no task registered)' {
    $out = Invoke-Native 'sealgate-stdiod' @('install')
    Assert ($script:LastRc -ne 0) "install unexpectedly succeeded: $out"
    $null = Invoke-Native 'schtasks' @('/query', '/tn', 'SealGate stdiod')
    Assert ($script:LastRc -ne 0) 'a SealGate stdiod task exists'
}
Check 'doctor without a credential: exit 1, names install, reports message-mcp' {
    Assert ((Get-StdiodCredentialState) -eq 'absent') "state=$(Get-StdiodCredentialState)"
    $r = Run @('doctor')
    Assert ($r.Rc -eq 1) "rc=$($r.Rc)"
    Assert ($r.Out -match 'not authorized') $r.Out
    Assert ($r.Out -match 'message-mcp 0\.0\.2 at ') $r.Out
    Assert ($r.Out -match 'no Scheduled Task installed') $r.Out
    if ($r.Out -match $beeperOnly) { throw "Beeper text in doctor: $($matches[0])" }
}
Check 'status shows the installed message-mcp and where the bare command resolves' {
    $r = Run @('status')
    Assert ($r.Out -match 'message-mcp 0\.0\.2 at ') $r.Out
    Assert ($r.Out -match [regex]::Escape("'message-mcp' resolves to $(Join-Path $mcpDir 'message-mcp.exe')")) $r.Out
}
Check 'the daemon search list is flat: PATH folders, then runtimes' {
    $script:MCP_HOST_EXE = Join-Path $installDir 'sealgate-stdiod.exe'
    $dirs = Get-DaemonSearchDirs
    Assert ($dirs.Count -gt 1) "only $($dirs.Count) entry: [$($dirs -join '|')]"
    Assert (-not ($dirs | Where-Object { $_ -match ' [A-Za-z]:\\' })) "a nested list was joined into one entry: [$($dirs -join '|')]"
    Assert ($dirs[-1] -ieq $mcpDir) "the runtimes folder is not last: [$($dirs -join '|')]"
}
Check 'the daemon resolves the bare command to the runtimes folder' {
    $script:MCP_HOST_EXE = Join-Path $installDir 'sealgate-stdiod.exe'
    $hit = Find-McpOnPath (Get-DaemonSearchDirs)
    Assert ($hit -ieq (Join-Path $mcpDir 'message-mcp.exe')) "resolves to [$hit]"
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
Check 'doctor warns when another message-mcp comes first on PATH' {
    $other = New-TestDir
    try {
        Copy-Item (Join-Path $mcpDir 'message-mcp.exe') (Join-Path $other 'message-mcp.exe')
        Add-UserPath $other
        $r = Run @('doctor')
        Assert ($r.Out -match [regex]::Escape("'message-mcp' resolves to $(Join-Path $other 'message-mcp.exe'), which the daemon finds before")) $r.Out
    } finally {
        Remove-UserPath $other
        Remove-Item $other -Recurse -Force -ErrorAction SilentlyContinue
    }
    $r = Run @('doctor')
    Assert ($r.Out -match [regex]::Escape("'message-mcp' resolves to $(Join-Path $mcpDir 'message-mcp.exe')")) "not back to ours: $($r.Out)"
}
Check 'the agent skill step is skipped with a note when there is no npx' {
    $savedPath = $env:Path
    try {
        $env:Path = (($env:Path -split ';') | Where-Object { $_ -and -not (Test-Path (Join-Path $_ 'npx.cmd')) -and -not (Test-Path (Join-Path $_ 'npx')) }) -join ';'
        $out = Ensure-AgentSkill 6>&1 | ForEach-Object { "$_" }
        $text = $out -join "`n"
        Assert ($text -match 'Node is not installed') $text
        Assert ($text -match 'sealgate-stdiod setup install-skills') $text
    } finally { $env:Path = $savedPath }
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
            'message-mcp 0.0.2 is current',
            'daemon installed and supervised',
            'has not connected yet',
            "not registering the 'messages' server",
            'SealGate side wired',
            'mcp_url: https://127.0.0.1:9/mcp')) {
        Assert ($r.Out -match [regex]::Escape($needle)) "missing '$needle'"
    }
    if ($r.Out -match $beeperOnly) { throw "Beeper text in install: $($matches[0])" }
    Assert (Test-Task) "task '$taskName' not registered"
    Assert (Test-Path (Join-Path $mcpDir 'message-mcp.exe')) "message-mcp.exe not in $mcpDir after install"
    Assert (-not (Test-UserPathHas $mcpDir)) "install put $mcpDir on the user PATH"
}

Check 'the server add call is the bare marketplace launch' {
    # A stand-in sealgate-stdiod first on PATH records the call the connected
    # path makes (the stub backend never connects, so install stops before it).
    $shim = New-TestDir
    $savedPath = $env:Path
    try {
        [System.IO.File]::WriteAllText((Join-Path $shim 'sealgate-stdiod.cmd'), "@echo off`r`necho %*>>`"%~dp0calls.log`"`r`necho Request 1 auto-approved`r`nexit /b 0`r`n")
        $env:Path = "$shim;$env:Path"
        $script:PROFILE_OK = $false; $script:SG_PROFILE = ''; $script:SG_PROFILE_WANTED = $null
        $script:SERVER_NAME = 'messages'
        Submit-MessagesServer
        $calls = @(Get-Content (Join-Path $shim 'calls.log') | ForEach-Object { $_.Trim() })
        $add = @($calls | Where-Object { $_ -match '\bserver add\b' })
        Assert ($add.Count -eq 1) "server add calls: $($calls -join ' | ')"
        Assert ($add[0] -cmatch '(^|\s)server add messages --display-name Messages --command message-mcp$') "recorded: $($add[0])"
    } finally {
        $env:Path = $savedPath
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
    Check 'uninstall with another install on the daemon: task kept, message-mcp removed' {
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
            Assert (-not (Test-Path $mcpDir)) "$mcpDir still there"
            Assert (-not (Test-Path $mine[0].FullName)) 'this script''s install record is still there'
            Assert (Test-Path $other) 'the other install''s record was removed'
        } finally {
            Remove-Item $other -Force -ErrorAction SilentlyContinue
        }
    }
    Check 'uninstall as the last install: the task goes' {
        # Put this script's part back, then remove it with nothing else left.
        $env:CONNECT_WAIT = '5'
        try { $null = Run @('install', '--no-open', '--no-skills') } finally { Remove-Item Env:CONNECT_WAIT -ErrorAction SilentlyContinue }
        Assert (Test-Task) 'reinstall did not register the task'
        $r = Run @('uninstall', '--yes')
        Assert ($r.Rc -eq 0) "rc=$($r.Rc) out=$($r.Out)"
        Assert (-not (Test-Task)) 'the task is still registered'
        Assert (-not (Test-Path $mcpDir)) "$mcpDir still there"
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
Remove-Item Env:MESSAGE_MCP_DOWNLOAD_BASE, Env:MESSAGE_MCP_TAG -ErrorAction SilentlyContinue
Remove-Item -Path $rel -Recurse -Force -ErrorAction SilentlyContinue

Write-Host ''
Write-Host "passed: $passes  failed: $($failures.Count)"
if ($failures.Count -gt 0) {
    Write-Host ('failed: ' + ($failures -join ' | '))
    exit 1
}
exit 0
