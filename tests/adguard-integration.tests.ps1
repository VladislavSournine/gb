# Real AdGuard Home integration test: ADGUARD_EXE=<path to AdGuardHome> pwsh -File tests/adguard-integration.tests.ps1
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../block-games.ps1"   # dot-source: loads functions, does not run

if (-not $env:ADGUARD_EXE) { Write-Host 'INFO  ADGUARD_EXE not set, integration test skipped' -ForegroundColor Yellow; exit 0 }
if ($IsWindows -or $env:OS -eq 'Windows_NT') {
    Write-Host 'INFO  Windows can only use port 53, integration test skipped' -ForegroundColor Yellow; exit 0
}

$script:failed = 0
function Assert-Equal($Name, $Expected, $Actual) {
    $e = ($Expected | Out-String).Trim(); $a = ($Actual | Out-String).Trim()
    if ($e -ceq $a) { Write-Host "PASS  $Name" -ForegroundColor Green }
    else { Write-Host "FAIL  $Name`n  expected: $e`n  actual:   $a" -ForegroundColor Red; $script:failed++ }
}

function Resolve-Test($name) {
    $out = & dig +short +time=2 +tries=1 '@127.0.0.1' -p 5354 $name A 2>$null
    (@($out) | Where-Object { $_ } | Select-Object -First 1) -as [string]
}

$tmp = Join-Path ([IO.Path]::GetTempPath()) ('gb-agh-' + [guid]::NewGuid().ToString('N'))
$proc = $null
try {
    New-Item -ItemType Directory -Path $tmp | Out-Null
    $rules = Join-Path $tmp 'gb-rules.txt'
    $yamlPath = Join-Path $tmp 'AdGuardHome.yaml'
    $rulesText = ConvertTo-AdGuardRules -Lines @('friv.com') -Allow @('kinogo.ru') -Zones @('.ru')
    [IO.File]::WriteAllText($rules, ((@($rulesText) -join "`n") + "`n"))
    $yamlText = New-AdGuardYaml -Upstream @('1.1.1.1') -User 'gb' -PasswordHash $AdGuardPasswordHash -RulesPath $rules -DnsPort 5354 -HttpAddress '127.0.0.1:3001' -BindHosts @('127.0.0.1')
    [IO.File]::WriteAllText($yamlPath, $yamlText)

    & $env:ADGUARD_EXE -w $tmp -c $yamlPath --no-check-update --check-config *> $null
    Assert-Equal 'agh: --check-config exits 0' 0 $LASTEXITCODE

    $proc = Start-Process -FilePath $env:ADGUARD_EXE -ArgumentList @('-w', $tmp, '-c', $yamlPath, '--no-check-update') -PassThru -RedirectStandardOutput (Join-Path $tmp 'out.log') -RedirectStandardError (Join-Path $tmp 'err.log')

    $deadline = (Get-Date).AddSeconds(30); $ready = $false
    while ((Get-Date) -lt $deadline) {
        if ((Resolve-Test 'gb-health.invalid') -eq '0.0.0.0') { $ready = $true; break }
        Start-Sleep -Milliseconds 500
    }
    Assert-Equal 'agh: health probe answers 0.0.0.0 within 30 s' $true $ready
    Start-Sleep -Seconds 3   # AdGuard answers unfiltered for a few seconds after start

    foreach ($n in @('friv.com', 'www.friv.com', 'any.ru', 'gb-health.invalid')) {
        Assert-Equal "blocked: $n" '0.0.0.0' (Resolve-Test $n)
    }
    foreach ($case in @(@('allow beats zone', 'kinogo.ru'), @('not blocked: github.com', 'github.com'))) {
        $r = Resolve-Test $case[1]
        Assert-Equal $case[0] $true ([bool]$r -and $r -ne '0.0.0.0')
    }
}
finally {
    if ($proc -and -not $proc.HasExited) { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue; $proc.WaitForExit(5000) | Out-Null }
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:failed) { Write-Host "$script:failed test(s) failed" -ForegroundColor Red; exit 1 }
Write-Host 'All tests passed' -ForegroundColor Green
