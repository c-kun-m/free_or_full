# Run the local companion with an inherited or masked, session-only API key.
[CmdletBinding()]
param(
    [ValidateNotNullOrEmpty()][string]$Models = 'deepseek-flash,deepseek-v4-pro',
    [string]$Listen = '127.0.0.1:4319',
    [string]$OllamaLocal = '',
    [string]$OllamaEmbedding = '',
    [string]$RagDir = '',
    [switch]$RagOllama,
    [switch]$ResearchIndex,
    [switch]$Vision,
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
if ($OllamaEmbedding) { $flags += @('--ollama-embedding', $OllamaEmbedding) }
if ($RagOllama -and ($RagDir -or -not $OllamaEmbedding)) { throw 'Use -RagOllama with -OllamaEmbedding and without -RagDir.' }
if ($ResearchIndex -and (-not $ResearchDir -or -not $RagDir)) { throw '-ResearchIndex requires -ResearchDir and -RagDir.' }
if ($RagDir) { $flags += @('--rag-dir', $RagDir) }
if ($RagOllama) { $flags += '--rag-ollama' }
if ($ResearchIndex) { $flags += '--research-index' }
if ($Vision) { $flags += '--deepseek-vision' }
if ($DailyFen -ne 0 -or $MonthlyFen -ne 0) {
    if ($DailyFen -lt 211 -or $MonthlyFen -lt 211) { throw 'CNY caps must each be at least 211 fen.' }
    $flags += @('--deepseek-daily-fen', $DailyFen, '--deepseek-monthly-fen', $MonthlyFen)
}
if ($ResearchDir) { $flags += @('--research-dir', $ResearchDir) }
$previous = $env:DEEPSEEK_API_KEY
$prompted = [string]::IsNullOrWhiteSpace($previous)
try {
    if ($prompted) {
        # A terminal may predate an environment settings change. Prefer an
        # explicit process value, then the current user, then the machine.
        $targets = @('Process')
        if ($env:OS -eq 'Windows_NT') { $targets += @('User','Machine') }
        foreach ($target in $targets) {
            foreach ($name in 'DEEPSEEK_API_KEY','ds-apikey') {
                $key = [Environment]::GetEnvironmentVariable($name, $target)
                if (-not [string]::IsNullOrWhiteSpace($key)) {
                    $env:DEEPSEEK_API_KEY = $key
                    break
                }
            }
            if (-not [string]::IsNullOrWhiteSpace($env:DEEPSEEK_API_KEY)) { break }
        }
        $key = $null
        if ([string]::IsNullOrWhiteSpace($env:DEEPSEEK_API_KEY)) {
            $secret = Read-Host -Prompt 'DeepSeek API key (hidden, this run only)' -AsSecureString
            try {
                $env:DEEPSEEK_API_KEY = [System.Net.NetworkCredential]::new('', $secret).Password
            } finally {
                $secret.Dispose()
            }
        }
    }
    if ([string]::IsNullOrWhiteSpace($env:DEEPSEEK_API_KEY)) { throw 'A DeepSeek API key is required.' }
    & $binary @flags
    if ($LASTEXITCODE -ne 0) { throw "Assistant exited with code $LASTEXITCODE" }
} finally {
    if ($prompted) { $env:DEEPSEEK_API_KEY = $previous }
}
