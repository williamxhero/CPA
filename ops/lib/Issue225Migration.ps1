# Only called with the local stack stopped. Unknown provenance preserves all
# restrictions. Never use a YAML serializer to rewrite the live configuration.
function Invoke-CPAStreamingMigration {
    param([string]$Root, [switch]$Rollback, [switch]$Apply)
    $live = Join-Path $Root 'runtime/CPA-Core/config.yaml'
    $prior = Join-Path $Root '.runtime/issue224/rollback/config.yaml'
    $saved = Join-Path $Root '.runtime/issue225/rollback/config.yaml'
    if (-not [IO.File]::Exists($prior)) {return 'preserved-unverified'}
    $utf = [Text.UTF8Encoding]::new($false,$true)
    $original = $utf.GetString([IO.File]::ReadAllBytes($prior))
    if ($original.Contains('aggregate-chat-models:') -or $original.Contains('internal-streaming:')) {return 'preserved-unverified'}
    $lf = [string][char]10
    if ($original.Contains(([string][char]13 + $lf))) { $lf = [string][char]13 + $lf }
    $expected = $original
    $lists = @{
        'opencode' = '["grok-4.7", "kimi-k3.1-pro", "minimax-m4"]'
        'qwen' = '["glm-5.4", "deepseek-v4.1-flash", "qwen4-max"]'
    }
    foreach ($k in $lists.Keys) {
        $anchor = $lf + '    cpa-credential-' + $k + ':' + $lf
        if ($expected.IndexOf($anchor,[StringComparison]::Ordinal) -lt 0 -or
            $expected.IndexOf($anchor,[StringComparison]::Ordinal) -ne $expected.LastIndexOf($anchor,[StringComparison]::Ordinal)) {return 'preserved-unverified'}
        $expected = $expected.Replace($anchor, $anchor + '      aggregate-chat-models: ' + $lists[$k] + $lf)
    }
    if ($Rollback) {
        if (-not [IO.File]::Exists($saved) -or !$utf.GetString([IO.File]::ReadAllBytes($saved)).Equals($expected)) {return 'preserved-unverified'}
        $original,$expected = $expected,$original
    }
    $current = $utf.GetString([IO.File]::ReadAllBytes($live))
    if ($current.Equals($original)) {return 'unchanged'}
    if (!$current.Equals($expected)) {return 'preserved-manual'}
    if (!$Apply) {return 'eligible'}
    if (!$Rollback) {
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($saved))
        if (![IO.File]::Exists($saved)) { [IO.File]::Copy($live,$saved,$false) }
        if (!$utf.GetString([IO.File]::ReadAllBytes($saved)).Equals($current)) {throw 'Streaming rollback backup mismatch'}
    }
    $tmp = $live + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        [IO.File]::WriteAllBytes($tmp,$utf.GetBytes($original))
        if (!$utf.GetString([IO.File]::ReadAllBytes($live)).Equals($current)) {throw 'Streaming config changed'}
        [IO.File]::Replace($tmp,$live,[NullString]::Value)
    } finally {
        if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) }
    }
    if ($Rollback) {return 'restored'}
    return 'migrated'
}
