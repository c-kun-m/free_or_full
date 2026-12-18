# Run the local companion with an inherited or masked, session-only API key.
[CmdletBinding()]
param(
    [string]$Models = 'deepseek-flash',
    [string]$Listen = '127.0.0.1:4319',
    [string]$OllamaLocal = '',
    [int]$DailyFen = 0,
    [int]$MonthlyFen = 0,
    [string]$ResearchDir = '',
    [string]$Data = ''
)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$binary = Join-Path $root '.local/assistant.exe'
if (-not (Test-Path -LiteralPath $binary -PathType Leaf)) {
    $binary = Join-Path $root 'windows/assistant.exe'
}
if (-not (Test-Path -LiteralPath $binary -PathType Leaf)) {
    throw 'Build .local/assistant.exe first. See docs/HARNESS_VALIDATION.md.'
}
if (-not $Data) { $Data = Join-Path $root '.local/go-live' }
$flags = @('--deepseek', $Models, '--listen', $Listen, '--data', $Data)
if ($OllamaLocal) { $flags += @('--ollama-local', $OllamaLocal) }
if ($DailyFen -ne 0 -or $MonthlyFen -ne 0) {
    if ($DailyFen -lt 211 -or $MonthlyFen -lt 211) { throw 'CNY caps must each be at least 211 fen.' }
    $flags += @('--deepseek-daily-fen', $DailyFen, '--deepseek-monthly-fen', $MonthlyFen)
}
if ($ResearchDir) { $flags += @('--research-dir', $ResearchDir) }
$prompted = -not $env:DEEPSEEK_API_KEY
try {
    if ($prompted) {
        $secret = Read-Host -Prompt 'DeepSeek API key (hidden, this run only)' -AsSecureString
        try {
            $env:DEEPSEEK_API_KEY = [System.Net.NetworkCredential]::new('', $secret).Password
        } finally {
            $secret.Dispose()
        }
    }
    & $binary @flags
    if ($LASTEXITCODE -ne 0) { throw "Assistant exited with code $LASTEXITCODE" }
} finally {
    if ($prompted) { Remove-Item -LiteralPath Env:DEEPSEEK_API_KEY -ErrorAction SilentlyContinue }
}
