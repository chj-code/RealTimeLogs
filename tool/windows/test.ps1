# Runs Flutter tests on CI. Failures are also written as GitHub annotations, which stay readable
# from the public API and run page even when the full job log requires signing in.
param([Parameter(Mandatory, ValueFromRemainingArguments)][string[]]$Tests)
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path "$PSScriptRoot/../..").Path
$report = Join-Path $root "build/test-report-$([guid]::NewGuid().ToString('N')).json"
New-Item -ItemType Directory -Force (Split-Path $report) | Out-Null
Push-Location $root
try {
    flutter test --no-pub --dart-define=WORKSPACE_TOOLS_DISABLED=true --file-reporter "json:$report" @Tests
    $code = $LASTEXITCODE
} finally {
    Pop-Location
}
if ($code -eq 0) { exit 0 }

function Escape-Annotation([string]$Text) {
    $Text.Replace('%', '%25').Replace("`r", '%0D').Replace("`n", '%0A')
}
$names = @{}
$prints = @{}
$failures = [Collections.Generic.List[object]]::new()
if (Test-Path -LiteralPath $report) {
    foreach ($line in Get-Content -LiteralPath $report -Encoding utf8) {
        if (!$line.StartsWith('{')) { continue }
        $item = $line | ConvertFrom-Json
        switch ($item.type) {
            'testStart' { $names[$item.test.id] = $item.test.name }
            'print' { $prints[$item.testID] += "$($item.message)`n" }
            'error' { $failures.Add($item) }
        }
    }
}
# GitHub keeps at most 10 error annotations per step.
foreach ($failure in $failures | Select-Object -First 10) {
    $name = $names[$failure.testID]
    $output = "$($prints[$failure.testID])"
    # 第一个异常通常是根因，保留开头。
    if ($output.Length -gt 6000) { $output = $output.Substring(0, 6000) + '…' }
    $stack = (($failure.stackTrace -split "`n") | Select-Object -First 12) -join "`n"
    $message = "$($failure.error)`n$stack`n$output"
    $title = (Escape-Annotation $name).Replace(':', '%3A').Replace(',', '%2C')
    Write-Output "::error title=${title}::$(Escape-Annotation $message)"
}
if ($failures.Count -eq 0) {
    Write-Output '::error title=flutter test::测试失败，但没有生成可解析的失败记录'
}
exit $code
