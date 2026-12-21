#Requires -Version 5.1
<#
.SYNOPSIS
  CI checks for install-beeper.ps1 on a real Windows runner.

.DESCRIPTION
  Run by .github/workflows/stdiod-installer-windows.yml under BOTH Windows
  PowerShell 5.1 and PowerShell 7, since the installer promises to work on
  the 5.1 that every Windows box ships. Nothing here needs a SealGate account
  or a browser: the device login and the Beeper OAuth prompt are human steps,
  so the checks stop at the edge of what a runner can do and assert the exact
  failure the installer must produce there.

  Sections:
    1. static: parse, PSScriptAnalyzer (errors only), 5.1-only syntax
    2. CLI surface: help, mcp-url, flag errors, exit codes, one-liner forms
    3. dry run: the full install preview must not touch the machine
    4. real deps: Node + sealgate-stdiod downloaded, verified, on PATH, and
       'sealgate-stdiod install' refuses cleanly without a credential
    5. Beeper detection: absent -> '', then (when winget can) installed -> exe
#>
param(
    [string] $Script = (Join-Path $PSScriptRoot 'install-beeper.ps1'),
    # winget on hosted runners is sometimes unusable; the Beeper install check
    # is then skipped rather than failed.
    [switch] $SkipWinget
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
    $dir = Join-Path ([System.IO.Path]::GetTempPath()) ("install-beeper-test-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $dir
    return $dir
}

# The host running this test is the one under test (powershell.exe or pwsh).
$shell = (Get-Process -Id $PID).Path
Write-Host "shell: $shell ($($PSVersionTable.PSVersion))"
Write-Host "script: $Script"

# Run the installer in a child of the same shell, capturing output + exit code.
function Run([string[]]$ScriptArgs) {
    $out = & $shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $Script @ScriptArgs 2>&1 | ForEach-Object { "$_" }
    return @{ Out = ($out -join "`n"); Rc = $LASTEXITCODE }
}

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
Check '--help exits 0 and names both one-liner forms' {
    $r = Run @('--help')
    Assert ($r.Rc -eq 0) "rc=$($r.Rc)"
    Assert ($r.Out -match 'irm https://raw\.githubusercontent\.com/.*install-beeper\.ps1 \| iex') 'one-liner missing'
    Assert ($r.Out -match 'scriptblock') 'scriptblock form missing'
}
Check 'a copy served by a deployment defaults to that deployment' {
    # What GET <dashboard>/install.ps1 does on the SealGate backend.
    $dir = New-TestDir
    try {
        $baked = Join-Path $dir 'install-beeper.ps1'
        $src = (Get-Content -Raw $Script).Replace('__SEALGATE_BACKEND__', 'https://beeper.example').Replace('__SEALGATE_SCRIPT_URL__', 'https://beeper.example/install.ps1').Replace('__SEALGATE_PROFILE__', 'beeper-example')
        [System.IO.File]::WriteAllText($baked, $src)
        $out = & $shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $baked --help 2>&1 | ForEach-Object { "$_" }
    } finally {
        Remove-Item -Path $dir -Recurse -Force -ErrorAction SilentlyContinue
    }
    $text = $out -join "`n"
    Assert ($text -match 'default https://beeper\.example\)') 'baked backend is not the default'
    Assert ($text -match 'irm https://beeper\.example/install\.ps1 \| iex') 'one-liner does not name the serving deployment'
}
Check 'run through irm | iex, it leaves the caller''s session as it found it' {
    # iex runs the script in the caller's own scope, so its preferences,
    # variables and functions would otherwise outlive the run. iex passes no
    # arguments, so the copy defaults to --help.
    $dir = New-TestDir
    try {
        $copy = Join-Path $dir 'install-beeper.ps1'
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
Check 'mcp-url --json --demo prints valid JSON with the demo backend' {
    $r = Run @('mcp-url', '--json', '--demo')
    Assert ($r.Rc -eq 0) "rc=$($r.Rc)"
    $j = ($r.Out -split "`n" | Where-Object { $_ -like '{*' } | Select-Object -First 1) | ConvertFrom-Json
    Assert ($j.mcp_url -eq 'https://demo-dashboard.sealgate.ai/mcp') "mcp_url=$($j.mcp_url)"
    Assert ($j.server -eq 'beeper') "server=$($j.server)"
}
Check 'SG_BACKEND env var steers mcp-url like the flag' {
    $env:SG_BACKEND = 'https://example.test/'
    try { $r = Run @('mcp-url', '--json') } finally { Remove-Item Env:SG_BACKEND }
    Assert ($r.Out -match '"mcp_url":"https://example\.test/mcp"') $r.Out
}
Check 'unknown flag exits 1 with a fix line' {
    $r = Run @('install', '--bogus')
    Assert ($r.Rc -eq 1) "rc=$($r.Rc)"
    Assert ($r.Out -match 'unknown flag: --bogus') $r.Out
    Assert ($r.Out -match 'fix:') 'no fix line'
}
Check 'flag without a value exits 1' {
    $r = Run @('install', '--sg-backend', '--no-open')
    Assert ($r.Rc -eq 1 -and $r.Out -match "needs a value") $r.Out
}
Check 'stray positional exits 1' {
    $r = Run @('doctor', 'extra')
    Assert ($r.Rc -eq 1 -and $r.Out -match 'unexpected argument: extra') $r.Out
}
Check 'unknown command exits 1' {
    $r = Run @('bogus')
    Assert ($r.Rc -eq 1 -and $r.Out -match 'unknown command: bogus') $r.Out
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
# The piped form ('irm URL | iex') takes no arguments and so runs a real
# install, which blocks at the browser login on a runner. Its parse path is the
# same [scriptblock]::Create(text) the scriptblock form above exercises.

Write-Host ''
Write-Host '== 3. dry run'
Check 'install --dry-run previews every step and changes nothing' {
    $before = Test-Path (Join-Path $env:LOCALAPPDATA 'Programs\sealgate-stdiod')
    $r = Run @('install', '--dry-run', '--demo', '--no-open')
    Assert ($r.Rc -eq 0) "rc=$($r.Rc)`n$($r.Out)"
    foreach ($needle in @(
            'Checking prerequisites', 'Beeper Desktop', 'would run: sealgate-stdiod login --backend https://demo-dashboard.sealgate.ai --no-open',
            'would run: sealgate-stdiod install', 'would run: sealgate-stdiod server add beeper', '--arg=@beeper/mcp-remote',
            'SealGate side wired', 'mcp_url: https://demo-dashboard.sealgate.ai/mcp')) {
        Assert ($r.Out -match [regex]::Escape($needle)) "missing '$needle' in:`n$($r.Out)"
    }
    $after = Test-Path (Join-Path $env:LOCALAPPDATA 'Programs\sealgate-stdiod')
    Assert ($before -eq $after) 'dry run created the install dir'
}

Write-Host ''
Write-Host '== 4. real dependency install'
# Dot-sourcing the installer defines its functions and returns before the
# dispatch (its own guard), so the dependency step can be called for real.
. $Script
Initialize-Colors
$script:ASSUME_YES = $true
$script:INSTALL_DEPS = $true
$installDir = Join-Path $env:LOCALAPPDATA 'Programs\sealgate-stdiod'

Check 'Ensure-Deps downloads and verifies Node and sealgate-stdiod' {
    # Hosted runners ship Node, and a system npx wins over a download (same as
    # the bash script). Hide it from this process so the real download path
    # runs, which is the one a fresh Windows box takes.
    $env:Path = (($env:Path -split ';') | Where-Object { $_ -and -not (Test-Path (Join-Path $_ 'npx.cmd')) }) -join ';'
    Assert (-not (Test-Command 'npx.cmd')) 'could not hide the runner Node from PATH'
    Ensure-Deps
    Assert (Test-Path (Join-Path $installDir 'sealgate-stdiod.exe')) 'sealgate-stdiod.exe missing'
    Assert (Test-Path (Join-Path $installDir 'runtimes\node\npx.cmd')) 'runtimes\node\npx.cmd missing'
    Assert (Test-Path (Join-Path $installDir 'runtimes\node\node.exe')) 'runtimes\node\node.exe missing'
}
Check 'installed binaries run' {
    $v = Invoke-Native (Join-Path $installDir 'sealgate-stdiod.exe') @('--version')
    Assert ($script:LastRc -eq 0 -and $v -match 'sealgate-stdiod') "rc=$($script:LastRc) out=$v"
    Write-Host "       $v"
    $n = Invoke-Native (Join-Path $installDir 'runtimes\node\node.exe') @('--version')
    Assert ($script:LastRc -eq 0 -and $n -match '^v\d+') "rc=$($script:LastRc) out=$n"
    Write-Host "       node $n"
    $x = Invoke-Native 'cmd.exe' @('/d', '/s', '/c', "`"`"$installDir\runtimes\node\npx.cmd`" --version`"")
    Assert ($script:LastRc -eq 0 -and $x -match '^\d+\.') "rc=$($script:LastRc) out=$x"
    Write-Host "       npx $x"
}
Check 'both dirs are on the persisted user PATH and resolvable in this process' {
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment')
    $raw = [string]$key.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
    $key.Close()
    $entries = $raw -split ';'
    Assert ($entries -contains $installDir) "user PATH lacks $installDir : $raw"
    Assert ($entries -contains (Join-Path $installDir 'runtimes\node')) "user PATH lacks runtimes\node : $raw"
    Assert (Test-Command 'sealgate-stdiod') 'sealgate-stdiod not resolvable'
    Assert (Test-Command 'npx.cmd') 'npx.cmd not resolvable'
}
Check 'Ensure-Deps is idempotent (second run downloads nothing)' {
    $stamp = (Get-Item (Join-Path $installDir 'sealgate-stdiod.exe')).LastWriteTimeUtc
    Ensure-Deps
    Assert ((Get-Item (Join-Path $installDir 'sealgate-stdiod.exe')).LastWriteTimeUtc -eq $stamp) 'binary was re-downloaded'
}
Check 'update --check: current right after install, exit 0' {
    $r = Run @('update', '--check', '--json')
    Assert ($r.Rc -eq 0) "rc=$($r.Rc) out=$($r.Out)"
    Assert ($r.Out -match '"update_available":false') $r.Out
    Assert ($r.Out -match '"owner":"oneliner"') $r.Out
}
Check 'update --check: a newer pinned release is an update, exit 10' {
    $r = Run @('update', '--check', '--json', '--stdiod-tag', 'v99.0.0')
    Assert ($r.Rc -eq 10) "rc=$($r.Rc) out=$($r.Out)"
    Assert ($r.Out -match '"update_available":true') $r.Out
    Assert ($r.Out -match "action: run: .* update") $r.Out
}
Check 'update never downgrades: an older pinned release is not an update' {
    $r = Run @('update', '--check', '--json', '--stdiod-tag', 'v0.0.1')
    Assert ($r.Rc -eq 0) "rc=$($r.Rc) out=$($r.Out)"
    Assert ($r.Out -match '"update_available":false') $r.Out
    Assert ($r.Out -match 'left as is') $r.Out
}
Check 'from the previous release, update moves to the newest and writes the install receipt' {
    # "Newest" is whatever update itself targets: GitHub's Latest release,
    # resolved by the same function. That need not be the highest version
    # (a hotfix on an older line, or Latest set by hand), so the test must
    # not pick it on its own. Start from the highest stable release older
    # than it that carries an exe for this machine, installed directly
    # (update itself never goes backwards).
    $latest = Get-LatestStdiodTag
    if (-not $latest) { throw 'could not resolve the Latest stable release' }
    $asset = (Get-StdiodReleaseAsset).Asset
    $rels = Invoke-RestMethod -Uri "https://api.github.com/repos/$($script:STDIOD_REPO)/releases?per_page=100" -UseBasicParsing -TimeoutSec 20
    $withExe = @($rels | Where-Object { -not $_.draft -and -not $_.prerelease -and (@($_.assets | Where-Object { $_.name -eq $asset }).Count -gt 0) } |
            ForEach-Object { [string]$_.tag_name })
    if ($withExe -notcontains $latest) { Write-Host "       skipped: the Latest release ($latest) carries no $asset"; return }
    $older = @($withExe | Where-Object { Test-StdiodNewer $_ $latest } | Sort-Object { Get-TagSortKey $_ } -Descending)
    if ($older.Count -lt 1) { Write-Host "       skipped: no stable release older than $latest carries $asset"; return }
    $prev = $older[0]
    $script:STDIOD_TAG = $prev; $script:STDIOD_TARGET_RESOLVED = $false
    try { Assert (Install-StdiodPrebuilt) "could not install $prev" }
    finally { $script:STDIOD_TAG = ''; $script:STDIOD_TARGET_RESOLVED = $false }
    $v = Invoke-Native (Join-Path $installDir 'sealgate-stdiod.exe') @('--version')
    Assert ($v -match [regex]::Escape(($prev -replace '^v', ''))) "after installing ${prev}: $v"
    $r = Run @('update')
    Assert ($r.Rc -eq 0) "to newest: rc=$($r.Rc) out=$($r.Out)"
    $v = Invoke-Native (Join-Path $installDir 'sealgate-stdiod.exe') @('--version')
    Assert ($v -match [regex]::Escape(($latest -replace '^v', ''))) "after update to ${latest}: $v"
    # The receipt goes in the config root (Write-InstallReceipt), which since
    # named profiles is no longer the folder of the sign-in.
    $receipt = Get-Content -Raw (Join-Path (Get-StdiodRoot) 'install-receipt.json') | ConvertFrom-Json
    Assert ($receipt.tag -eq $latest -and $receipt.source -eq 'oneliner') "receipt: $($receipt | ConvertTo-Json -Compress)"
}
Check 'sealgate-stdiod install refuses without a credential (no task registered)' {
    $out = Invoke-Native 'sealgate-stdiod' @('install')
    Assert ($script:LastRc -ne 0) "install unexpectedly succeeded: $out"
    Write-Host "       $((($out -split "`n") | Select-Object -Last 1))"
    $null = Invoke-Native 'schtasks' @('/query', '/tn', 'SealGate stdiod')
    Assert ($script:LastRc -ne 0) 'a SealGate stdiod task exists'
}
Check 'credential state reads absent, doctor exits 1 naming install' {
    Assert ((Get-StdiodCredentialState) -eq 'absent') "state=$(Get-StdiodCredentialState)"
    $r = Run @('doctor')
    Assert ($r.Rc -eq 1) "rc=$($r.Rc)"
    Assert ($r.Out -match 'not authorized') $r.Out
    Assert ($r.Out -match 'Beeper Client API not reachable') $r.Out
}
Check 'status exit code 4 (no supervisor unit) is surfaced by doctor' {
    $r = Run @('doctor')
    Assert ($r.Out -match 'no Scheduled Task installed') $r.Out
}

Write-Host ''
Write-Host '== 5. Beeper detection'
Check 'Beeper absent: no exe, no API' {
    Assert ((Get-BeeperDesktopExe) -eq '') "found: $(Get-BeeperDesktopExe)"
    Assert ((Get-BeeperApiBase) -eq '') "found: $(Get-BeeperApiBase)"
}
Check 'the Beeper signer check rejects lookalike certificates' {
    # Self-signed stand-ins: a real Beeper certificate is checked below, from
    # the actual download. Each of these passed the old substring check.
    function New-Cert([string]$Subject, [string[]]$Ekus) {
        $rsa = [System.Security.Cryptography.RSA]::Create(2048)
        $req = New-Object System.Security.Cryptography.X509Certificates.CertificateRequest(
            $Subject, $rsa, [System.Security.Cryptography.HashAlgorithmName]::SHA256,
            [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
        $oids = New-Object System.Security.Cryptography.OidCollection
        foreach ($e in $Ekus) { [void]$oids.Add((New-Object System.Security.Cryptography.Oid($e))) }
        $req.CertificateExtensions.Add((New-Object System.Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension($oids, $false)))
        return $req.CreateSelfSigned([DateTimeOffset]::Now, [DateTimeOffset]::Now.AddDays(1))
    }
    $codeSigning = '1.3.6.1.5.5.7.3.3'
    $cases = @(
        @('CN=Automattic Inc., O=Automattic Inc. Holdings, C=US', @($codeSigning)),
        @('CN=Automattic Inc., O=Automattic Inc., C=US', @($codeSigning)),
        @('CN=Automattic Inc., O=Automattic Inc., C=US', @($codeSigning, $script:BEEPER_IDENTITY_EKU))
    )
    foreach ($case in $cases) {
        $why = Test-BeeperSigner (New-Cert $case[0] $case[1])
        Assert ($why -ne '') "accepted a lookalike: $($case[0])"
    }
}
Check 'Get-ExeArch reads an exe built for this machine as this machine' {
    $arch = Get-ExeArch $shell
    Assert ($arch -eq (Get-Arch)) "shell exe read as '$arch', machine is '$(Get-Arch)'"
}
if ($SkipWinget) {
    Write-Host '  skip the ARM64 Beeper installer download (-SkipWinget)'
} else {
    Check 'the ARM64 download is a Beeper installer signed by the signer the script requires' {
        # What Install-BeeperDesktopDirect checks before it runs anything. Not
        # run here: this runner is x64.
        $dir = New-TestDir
        try {
            $setup = Join-Path $dir 'beeper-setup.exe'
            Assert (Get-File ($script:BEEPER_DOWNLOAD -f 'arm64') $setup) 'download failed'
            $sig = Get-AuthenticodeSignature -FilePath $setup
            Assert ($sig.Status -eq 'Valid') "signature: $($sig.Status)"
            $why = Test-BeeperSigner $sig.SignerCertificate
            Assert ($why -eq '') $why
            # Not Get-ExeArch on the installer: it is an x86 stub for every
            # build. The build is the app archive inside it, named for its arch.
            $sevenZip = Get-Command 7z -ErrorAction SilentlyContinue
            if (-not $sevenZip) { $sevenZip = Get-Command 'C:\Program Files\7-Zip\7z.exe' -ErrorAction SilentlyContinue }
            if ($sevenZip) {
                $listing = (& $sevenZip.Source l $setup) -join "`n"
                Assert ($listing -match 'app-arm64\.7z') 'the installer does not carry the arm64 app'
                # The x64 installer's archive is app-64.7z, not app-x64.7z.
                Assert ($listing -notmatch 'app-64\.7z') 'the installer carries the x64 app'
            } else {
                Write-Host '       7-Zip not on this runner: the build inside was not checked'
            }
        } finally {
            Remove-Item -Path $dir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}
if ($SkipWinget) {
    Write-Host '  skip winget install of Beeper Desktop (-SkipWinget)'
} elseif (-not (Test-Command 'winget')) {
    Write-Host '  skip winget install of Beeper Desktop (winget not available on this runner)'
} else {
    Check 'Install-BeeperDesktop via winget, then detection finds the exe' {
        $script:INSTALL_DEPS = $true; $script:ASSUME_YES = $true
        $ok = Install-BeeperDesktop
        if (-not $ok) {
            # winget itself failing on a hosted runner is an environment
            # problem, and the installer handled it with the manual step.
            Write-Host '       winget could not install Beeper here; detection of an installed app not exercised'
            return
        }
        $exe = Get-BeeperDesktopExe
        Assert ($exe -ne '' -and (Test-Path $exe)) "exe not found after install"
        Write-Host "       found $exe ($(Get-ExeArch $exe))"
    }
}

Write-Host ''
Write-Host '== 6. past the human edge: login start, stub credential, supervisor, full install, OAuth plumbing'
# The device login needs a person to approve in a browser, so it cannot finish
# here. Everything around it can run for real: the login is started and killed
# once it prints its approval URL, then a stub credential lets 'sealgate-stdiod
# install' register the Scheduled Task and the daemon report its reauth state,
# and a full 'install' run goes through every step past login against a
# backend that answers nothing.
$demo = 'https://demo-dashboard.sealgate.ai'
# The sign-in for the demo backend: since named profiles, in its profile's
# folder (profiles\demo), which the installer works out the same way. A stub
# written to the config root would be moved there by the next daemon command,
# out of reach of the checks below.
$script:SG_BACKEND = $demo
$script:PROFILE_OK = $false; $script:SG_PROFILE = ''; $script:SG_PROFILE_WANTED = $null
$cfgFile = Get-StdiodConfigPath
$cfgDir = Split-Path -Parent $cfgFile
Write-Host "  sign-in: $cfgFile"
$sid = ((Invoke-Native 'whoami' @('/user', '/fo', 'csv', '/nh')) -split ',')[-1].Trim().Trim('"')
$taskName = "SealGate stdiod $sid"
Write-Host "  task name: $taskName"

Check 'sealgate-stdiod login --no-open prints the approval URL and user code, then is killed' {
    $outF = Join-Path $env:TEMP 'sg-login-out.txt'
    $errF = Join-Path $env:TEMP 'sg-login-err.txt'
    Remove-Item $outF, $errF -Force -ErrorAction SilentlyContinue
    $p = Start-Process -FilePath 'sealgate-stdiod' -ArgumentList @('login', '--backend', $demo, '--no-open') `
        -RedirectStandardOutput $outF -RedirectStandardError $errF -NoNewWindow -PassThru
    $deadline = (Get-Date).AddSeconds(45)
    $text = ''
    while ((Get-Date) -lt $deadline) {
        $text = Read-SharedFile $outF
        if ($text -match 'Waiting for authorization') { break }
        if ($p.HasExited) { break }
        Start-Sleep -Seconds 1
    }
    if (-not $p.HasExited) { Stop-Process -Id $p.Id -Force }
    $errText = Read-SharedFile $errF
    Assert ($text -match 'Open this URL to authorize') "no approval URL. stdout: $text stderr: $errText"
    Assert ($text -match 'https://demo-dashboard\.sealgate\.ai/\S+') "URL not on the demo backend: $text"
    Assert ($text -match 'User code:\s*\S+') "no user code: $text"
    Assert ($text -match 'Waiting for authorization') "did not reach polling: $text"
    # Not echoed: the code is unapproved and expires, but the log is public.
    Write-Host '       approval URL and user code printed by the daemon (not echoed here)'
    Assert (-not (Test-Path $cfgFile)) 'a config.toml appeared without an approval'
}

Check 'stub credential: the backend rejects it and the installer reads that state' {
    New-Item -ItemType Directory -Path $cfgDir -Force | Out-Null
    @"
backend_url = "$demo"
client_access_token = "ci-invalid-token"
client_installation_id = "ci-test-installation"
device_id = "ci-runner-device"
"@ | Set-Content -Path $cfgFile -Encoding ASCII
    $script:STDIOD_CRED_STATE = ''
    $out = Invoke-Native 'sealgate-stdiod' @('server', 'list', '--json')
    Write-Host "       server list rc=$($script:LastRc): $((($out -split "`n") | Select-Object -Last 1))"
    $state = Get-StdiodCredentialState
    Write-Host "       credential state: $state"
    Assert ($state -in @('dead', 'unknown')) "state=$state"
    if ($state -eq 'dead') {
        $r = Run @('doctor')
        Assert ($r.Out -match 'expired or revoked') $r.Out
        Assert ($r.Out -match '--relogin') $r.Out
    }
}

Check 'Ensure-StdiodSupervised registers the Scheduled Task; the daemon runs and reports its state' {
    $script:CONNECT_WAIT = 20
    $script:STDIOD_CONNECTED = $false
    Ensure-StdiodSupervised
    $null = Invoke-Native 'schtasks' @('/query', '/tn', $taskName)
    Assert ($script:LastRc -eq 0) "task '$taskName' not registered"
    $st = Get-StdiodStateField 'connection_state'
    Write-Host "       connection_state after $($script:CONNECT_WAIT)s: [$st]"
    $null = Invoke-Native 'sealgate-stdiod' @('status')
    Write-Host "       status exit code: $($script:LastRc) (0 running, 3 installed but not running)"
    $logs = Invoke-Native 'sealgate-stdiod' @('logs', '-n', '8')
    Write-Host '       daemon log tail:'
    foreach ($l in (($logs -split "`n") | Select-Object -Last 6)) { Write-Host "         $l" }
    Assert (-not $script:STDIOD_CONNECTED) 'a stub token must not reach connected'
    Assert ($st -ne 'connected') "state=$st with a stub token"
}

Check 'sealgate-stdiod uninstall removes the task' {
    $null = Invoke-Native 'sealgate-stdiod' @('uninstall')
    Assert ($script:LastRc -eq 0) 'uninstall failed'
    $null = Invoke-Native 'schtasks' @('/query', '/tn', $taskName)
    Assert ($script:LastRc -ne 0) 'task still registered after uninstall'
}

Check 'Beeper starts with no handle on the caller''s output pipe, its output in the log' {
    # A run whose output goes through a pipe must end when the installer
    # does, not when Beeper exits. A stand-in that prints a marker and sleeps
    # is started the way Beeper is, from a child whose stdout and stderr are
    # piped here; the pipes must close while the stand-in still runs.
    $marker = 'standin-' + [guid]::NewGuid().ToString('N')
    $inner = ". '$Script'; `$id = Start-BeeperDesktop '$shell' @('-NoProfile', '-NonInteractive', '-Command', 'Write-Output $marker; Start-Sleep 60'); Write-Output `"pid=`$id`""
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $shell
    $psi.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand ' + [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($inner))
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    try {
        $p = [System.Diagnostics.Process]::Start($psi)
        $out = $p.StandardOutput.ReadToEndAsync()
        $err = $p.StandardError.ReadToEndAsync()
        $closed = [System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]@($out, $err), 30000)
        Assert $closed 'the output pipes were still open 30s after the launch: the stand-in inherited them'
        $p.WaitForExit()
        Assert ($p.ExitCode -eq 0) "launcher rc=$($p.ExitCode): $($err.Result.Trim())"
        Assert ($out.Result -match 'pid=(\d+)') "no pid printed: $($out.Result.Trim()) $($err.Result.Trim())"
        $standin = Get-Process -Id ([int]$Matches[1]) -ErrorAction SilentlyContinue
        Assert ($null -ne $standin) 'the stand-in was not running when the pipes closed'
        Assert (-not ("$($out.Result)$($err.Result)" -match $marker)) "the stand-in's output reached the caller"
        $logged = $false
        $deadline = (Get-Date).AddSeconds(30)
        while (-not $logged -and (Get-Date) -lt $deadline) {
            foreach ($f in @(Get-ChildItem -Path ([System.IO.Path]::GetTempPath()) -Filter 'sealgate-beeper-*.out.log' -ErrorAction SilentlyContinue)) {
                try {
                    $fs = [System.IO.File]::Open($f.FullName, 'Open', 'Read', 'ReadWrite, Delete')
                    try { if ((New-Object System.IO.StreamReader($fs)).ReadToEnd() -match $marker) { $logged = $true } } finally { $fs.Close() }
                } catch { Write-Verbose "skipping $($f.Name): $($_.Exception.Message)" }
            }
            if (-not $logged) { Start-Sleep -Milliseconds 500 }
        }
        Assert $logged "the stand-in's output is not in a sealgate-beeper-*.out.log file"
    } finally {
        Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -like "*$marker*" } |
            ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    }
}

Check 'full install run: every step past login, against a backend that answers nothing' {
    # The saved session points at a closed port, so the credential reads as
    # unknown (kept, not re-logged) and the run proceeds through supervisor,
    # connection wait, the Beeper launch and the final summary.
    (Get-Content -Path $cfgFile -Raw) -replace [regex]::Escape($demo), 'https://127.0.0.1:9' | Set-Content -Path $cfgFile -Encoding ASCII
    $env:CONNECT_WAIT = '10'
    $env:BEEPER_WAIT = '3'
    try { $r = Run @('install', '--no-open') } finally { Remove-Item Env:CONNECT_WAIT, Env:BEEPER_WAIT -ErrorAction SilentlyContinue }
    foreach ($l in ($r.Out -split "`n")) { if ($l -match '^\s*(>>|\+|!|-|action:|x error|fix:)') { Write-Host "       $l" } }
    Assert ($r.Rc -eq 0) "rc=$($r.Rc)"
    foreach ($needle in @(
            'using the backend this device is authorized to: https://127.0.0.1:9',
            'could not verify the saved credential',
            'daemon installed and supervised',
            'has not connected yet',
            "not registering the 'beeper' server",
            'SealGate side wired',
            'mcp_url: https://127.0.0.1:9/mcp')) {
        Assert ($r.Out -match [regex]::Escape($needle)) "missing '$needle'"
    }
    $null = Invoke-Native 'sealgate-stdiod' @('uninstall')
    Get-Process -Name 'Beeper*' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
}

Check 'OAuth priming against a fake Beeper listener ends within its wait and leaves no node behind' {
    $listener = Start-Job -ScriptBlock {
        $l = New-Object System.Net.HttpListener
        $l.Prefixes.Add('http://127.0.0.1:23373/')
        $l.Start()
        $end = (Get-Date).AddSeconds(120)
        # One pending BeginGetContext at a time: a new one per idle second
        # would leave the old ones pending, the next request would go to the
        # oldest (which nothing ends), and the probe would never get an answer.
        $ar = $null
        while ((Get-Date) -lt $end) {
            if (-not $ar) { $ar = $l.BeginGetContext($null, $null) }
            if (-not $ar.AsyncWaitHandle.WaitOne(1000)) { continue }
            $ctx = $l.EndGetContext($ar)
            $ar = $null
            $ctx.Response.StatusCode = 404
            $ctx.Response.Close()
        }
        $l.Stop()
    }
    try {
        # Start-Job spawns a whole new PowerShell process before the listener
        # binds, which on a loaded runner can take well over 20s.
        $deadline = (Get-Date).AddSeconds(90)
        $base = ''
        while ((Get-Date) -lt $deadline -and -not $base) {
            if ($listener.State -eq 'Failed' -or $listener.State -eq 'Completed') { break }
            $base = Get-BeeperApiBase
            if (-not $base) { Start-Sleep -Seconds 1 }
        }
        if ($base -ne 'http://127.0.0.1:23373') {
            $jobOut = (Receive-Job $listener -ErrorAction SilentlyContinue 2>&1 | ForEach-Object { "$_" }) -join ' | '
            throw "probe found [$base]; listener job state=$($listener.State) output=$jobOut"
        }
        $before = @(Get-Process -Name 'node' -ErrorAction SilentlyContinue | ForEach-Object Id)
        $script:OAUTH_WAIT = 30
        $sw = [Diagnostics.Stopwatch]::StartNew()
        Invoke-PrimeOauthGrant
        $sw.Stop()
        Write-Host "       priming took $([int]$sw.Elapsed.TotalSeconds)s (wait was $($script:OAUTH_WAIT)s)"
        Assert ($sw.Elapsed.TotalSeconds -lt 60) 'priming overran its wait'
        Start-Sleep -Seconds 2
        $after = @(Get-Process -Name 'node' -ErrorAction SilentlyContinue | Where-Object { $before -notcontains $_.Id })
        Assert ($after.Count -eq 0) "node processes left behind: $($after.Count)"
    } finally {
        Stop-Job $listener -ErrorAction SilentlyContinue
        Remove-Job $listener -Force -ErrorAction SilentlyContinue
    }
}

Write-Host ''
Write-Host "passed: $passes  failed: $($failures.Count)"
if ($failures.Count -gt 0) {
    Write-Host ('failed: ' + ($failures -join ' | '))
    exit 1
}
exit 0
