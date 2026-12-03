<#
.SYNOPSIS
    Validate the fork requirements registry of one or more child repositories.

.DESCRIPTION
    The authoritative machine-readable registry is docs/fork/requirements.json
    in each child repository. This checker validates the registry without
    compiling or running the mapped tests:

      * id is unique and matches \A[A-Z]+-[0-9]{2}\z
      * priority is P0, P1 or P2
      * tests are present (P2 may be empty only with a manual: reason in notes)
      * every test node has a supported source declaration; no tests are collected or run
      * every mapped test file contains fork-requirement: <ID>
      * every path in files exists and stays within its repository (except CORE-15 hub: anchors)
      * every active P0 has a forbid rule and no rule matches tracked/existing text files
      * docs/fork/REQUIREMENTS.md matches the rendered view
      * retired requirements carry deletion evidence in notes

    -Render rewrites docs/fork/REQUIREMENTS.md from the registry and then runs
    the same checks. -SelfTest builds temporary fixtures for the five required
    red classes plus one green class and exits non-zero if any expectation is
    not met. -Json emits a machine-readable summary instead of the human report.

.PARAMETER RepoPath
    One or more child repository paths, or all to use the CPA-* directories
    under HubPath.

.PARAMETER HubPath
    Trusted hub checkout for the allowlisted CORE-15 hub: references.
    Defaults to the checkout containing this checker, not a neighbor of RepoPath.

.PARAMETER Render
    Rewrite docs/fork/REQUIREMENTS.md before checking.

.PARAMETER SelfTest
    Run the checker's own fixture expectations. RepoPath is ignored.

.PARAMETER Json
    Emit JSON instead of the grouped human report.

.EXAMPLE
    powershell -File ops\check-fork-requirements.ps1 -RepoPath all
    powershell -File ops\check-fork-requirements.ps1 -RepoPath CPA-Core-ex -Render
    powershell -File ops\check-fork-requirements.ps1 -SelfTest
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)][string[]]$RepoPath = @(),
    [switch]$Render,
    [switch]$SelfTest,
    [switch]$Json,
    [string]$HubPath
)

$ErrorActionPreference = 'Stop'
if (-not $HubPath) { $HubPath = Split-Path -Parent $PSScriptRoot }
$script:RegistryRelativePath = 'docs/fork/requirements.json'
$script:RenderRelativePath = 'docs/fork/REQUIREMENTS.md'
$script:RequiredFields = @('id', 'title', 'priority', 'contract', 'surface', 'files', 'tests', 'forbid', 'guard', 'notes')
$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Add-Failure {
    param(
        $Failures,
        [string]$Id,
        [string]$File,
        [string]$Reason
    )
    if (-not $Id) { $Id = '-' }
    if (-not $File) { $File = '-' }
    $Failures.Add([pscustomobject][ordered]@{ id = $Id; file = $File; reason = $Reason }) | Out-Null
}

function Get-RepoRelativePath {
    param([string]$Repo, [string]$Path)
    $full = [IO.Path]::GetFullPath($Path)
    $base = [IO.Path]::GetFullPath($Repo).TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    if ($full.StartsWith($base, [StringComparison]::OrdinalIgnoreCase)) {
        return ($full.Substring($base.Length) -replace '\\', '/')
    }
    return ($full -replace '\\', '/')
}

function Resolve-LocalAnchor {
    param([string]$Root, [string]$Path, [switch]$AllowRoot, [hashtable]$CheckedDirectories)

    $relative = $Path.Replace('\', '/') -replace '^\./', ''
    if ($AllowRoot -and $relative -in @('.', '')) { return $Root }
    if (-not $relative -or $relative -match '[:<>"|?*\x00-\x1f]') { return }
    $full = $Root
    foreach ($part in $relative.Split('/')) {
        # Do not permit Win32 normalization, alternate streams, devices, or Git internals.
        if (-not $part -or $part -match '[. ]$|^\.git$|^(CON|AUX|NUL|PRN|COM[0-9\u00b9\u00b2\u00b3]|LPT[0-9\u00b9\u00b2\u00b3])(?:\.|$)') { return }
        $full = [IO.Path]::Combine($full, $part)
        if ($CheckedDirectories -and $CheckedDirectories.ContainsKey($full)) { continue }
        $item = Get-Item -LiteralPath $full -Force -ErrorAction SilentlyContinue
        if ($item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return }
        if ($item -and $item.PSIsContainer) {
            if (Test-Path -LiteralPath (Join-Path $full '.git')) { return }
            if ($null -ne $CheckedDirectories) { $CheckedDirectories[$full] = $true }
        }
    }
    return $full
}

function Resolve-RegistryAnchor {
    param([string]$Repo, [string]$Id, [string]$Path, [string]$Kind, $Failures)

    if ($Path.StartsWith('hub:', [StringComparison]::Ordinal)) {
        $relative = $Path.Substring(4)
        $testAnchor = 'ops/tests/DeployLocalCpaCore.Tests.ps1'
        $allowed = $Id -ceq 'CORE-15' -and (
            ($Kind -ceq 'pester' -and $relative -ceq $testAnchor) -or
            ($Kind -ceq 'file' -and $relative -cin @('ops/deploy-local-cpa-core.ps1', $testAnchor)))
        if (-not $allowed) {
            Add-Failure $Failures $Id $Path 'hub path not allowed: only the CORE-15 deployment script and Pester file are allowlisted'
            return
        }
        if (-not (Test-Path -LiteralPath $HubPath -PathType Container)) {
            Add-Failure $Failures $Id $Path 'hub checkout missing: supply -HubPath'
            return
        }
        $full = Resolve-LocalAnchor (Resolve-Path -LiteralPath $HubPath).ProviderPath $relative
    }
    else {
        $full = Resolve-LocalAnchor $Repo $Path -AllowRoot:($Kind -ceq 'go')
    }
    if (-not $full) {
        Add-Failure $Failures $Id $Path 'path must stay inside its repository (relative path, no traversal, reparse points or nested repositories)'
        return
    }
    return $full
}

function Test-IsRetired {
    param($Requirement)
    $property = $Requirement.PSObject.Properties['retired']
    return [bool]($property -and ($Requirement.retired -eq $true))
}

function Get-LineNumber {
    param([string]$Text, [int]$Index)
    $line = 1
    for ($i = 0; $i -lt $Index; $i++) {
        if ($Text[$i] -eq [char]10) { $line++ }
    }
    return $line
}

function Get-CandidateFiles {
    param([string]$Repo)

    $files = New-Object System.Collections.ArrayList
    $gitDirectory = Join-Path $Repo '.git'
    if (Test-Path -LiteralPath $gitDirectory) {
        $listing = & git -C $Repo ls-files -z 2>$null
        if ($LASTEXITCODE -eq 0) {
            $checkedDirectories = @{}
            $joined = if ($null -eq $listing) { '' } else { @($listing) -join "`n" }
            foreach ($relative in ($joined -split "`0")) {
                if (-not $relative) { continue }
                if ($relative -match '(?:^|/)node_modules(?:/|$)') { continue }
                $full = Resolve-LocalAnchor $Repo $relative -CheckedDirectories $checkedDirectories
                if ($full -and (Test-Path -LiteralPath $full -PathType Leaf)) {
                    $files.Add($full) | Out-Null
                }
            }
            return @($files | Sort-Object -Unique)
        }
    }

    $directories = New-Object 'System.Collections.Generic.Stack[string]'
    $directories.Push($Repo)
    while ($directories.Count -gt 0) {
        foreach ($item in @(Get-ChildItem -LiteralPath ($directories.Pop()) -Force)) {
            if ($item.Name -in @('.git', 'node_modules') -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { continue }
            if ($item.PSIsContainer) {
                if (-not (Test-Path -LiteralPath (Join-Path $item.FullName '.git'))) { $directories.Push($item.FullName) }
            }
            else { $files.Add($item.FullName) | Out-Null }
        }
    }
    return @($files | Sort-Object -Unique)
}

function Find-ForbidMatches {
    param(
        [string]$Repo,
        $Rules,
        [string]$RegistryFullPath,
        [string]$RenderFullPath,
        $Failures
    )

    if ($Rules.Count -eq 0) { return }

    $excluded = @(
        [IO.Path]::GetFullPath($RegistryFullPath),
        [IO.Path]::GetFullPath($RenderFullPath)
    )
    $binaryExtensions = @(
        '.png', '.jpg', '.jpeg', '.gif', '.webp', '.bmp', '.ico', '.pdf', '.zip', '.gz', '.bz2', '.xz',
        '.7z', '.rar', '.exe', '.dll', '.pdb', '.so', '.dylib', '.a', '.lib', '.obj', '.woff', '.woff2',
        '.ttf', '.otf', '.eot', '.mp3', '.mp4', '.mov', '.avi', '.wasm', '.class', '.jar', '.bin'
    )

    foreach ($file in @(Get-CandidateFiles -Repo $Repo)) {
        $full = [IO.Path]::GetFullPath($file)
        $isExcluded = $false
        foreach ($path in $excluded) {
            if ([string]::Equals($full, $path, [StringComparison]::OrdinalIgnoreCase)) {
                $isExcluded = $true
                break
            }
        }
        if ($isExcluded) { continue }

        $extension = [IO.Path]::GetExtension($full).ToLowerInvariant()
        if ($binaryExtensions -contains $extension) { continue }

        try {
            $text = [IO.File]::ReadAllText($full)
        }
        catch {
            Add-Failure $Failures '-' (Get-RepoRelativePath $Repo $full) "forbid source could not be read: $($_.Exception.Message)"
            continue
        }
        $probeLength = [Math]::Min(8192, $text.Length)
        if ($probeLength -gt 0 -and $text.Substring(0, $probeLength).IndexOf([char]0) -ge 0) { continue }

        $pending = $false
        foreach ($rule in $Rules) {
            if (-not $rule.Reported) { $pending = $true; break }
        }
        if (-not $pending) { break }

        foreach ($rule in $Rules) {
            if ($rule.Reported) { continue }

            try {
                $match = $rule.Regex.Match($text)
            }
            catch [System.Text.RegularExpressions.RegexMatchTimeoutException] {
                Add-Failure $Failures $rule.Id $script:RegistryRelativePath "forbid regex timed out: $($rule.Pattern)"
                $rule.Reported = $true
                continue
            }
            if (-not $match.Success) { continue }

            $lineNumber = Get-LineNumber -Text $text -Index $match.Index
            $relative = Get-RepoRelativePath -Repo $Repo -Path $full
            Add-Failure $Failures $rule.Id "${relative}:${lineNumber}" "forbid pattern matched: $($rule.Pattern)"
            $rule.Reported = $true
        }
    }
}

function Test-GoTestNode {
    param(
        [string]$Repo,
        [string]$Id,
        [string]$PackagePath,
        [string]$Directory,
        [string]$TestName,
        $Failures
    )

    if (-not (Test-Path -LiteralPath $directory -PathType Container)) {
        Add-Failure $Failures $Id $PackagePath "test node not found in source: $PackagePath::$TestName (package directory missing)"
        return
    }

    $testPattern = '(?m)^func[ \t]+' + [regex]::Escape($TestName) + '\s*\('
    $matchedFiles = New-Object System.Collections.ArrayList
    foreach ($file in @(Get-ChildItem -LiteralPath $directory -Filter '*_test.go' -File | Sort-Object Name)) {
        if ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
        $testText = [IO.File]::ReadAllText($file.FullName)
        if ($testText -cmatch $testPattern) {
            $matchedFiles.Add($file) | Out-Null
        }
    }
    if ($matchedFiles.Count -eq 0) {
        Add-Failure $Failures $Id $PackagePath "test node not found in source: $PackagePath::$TestName"
        return
    }

    $markerPattern = '(?m)^[ \t]*//[ \t]*fork-requirement:[ \t]*' + [regex]::Escape($Id) + '[ \t]*\r?$'
    foreach ($file in $matchedFiles) {
        if ([IO.File]::ReadAllText($file.FullName) -cmatch $markerPattern) { return }
    }

    $firstFile = Get-RepoRelativePath -Repo $Repo -Path $matchedFiles[0].FullName
    Add-Failure $Failures $Id $firstFile "fork-requirement marker missing: expected 'fork-requirement: $Id'"
}

function Test-WebDeclaration {
    param([string]$Text, [string[]]$Path, [string]$Id)

    # Deliberately limited source recognizer, not a JS parser or a Vitest collector.
    # Treat non-suite grouping as opaque for the purpose of locating declarations.
    $literal = @'
(?:'[^'\\\r\n]*'|"[^"\\\r\n]*")
'@
    $tokens = @'
(?mx)
    (?<suite> ^[\t ]* describe (?:\.(?:skip|only))? \s*\(\s* (?<suiteName> LITERAL ) \s*,\s*
        (?: (?:async\s+)? \(\s*\)\s*=> | (?:async\s+)?function\s*\(\s*\) ) \s*\{ )
  | (?<case> ^[\t ]* (?:it|test) (?:\.(?:skip|only|todo))? \s*\(\s* (?<caseName> LITERAL ) \s*(?=[,)]))
  | (?<comment> //[^\r\n]* | /\*[\s\S]*?\*/ )
  | (?<quoted> '(?:\\[\s\S]|[^'\\\r\n])*' | "(?:\\[\s\S]|[^"\\\r\n])*" | `(?:\\[\s\S]|[^`\\])*` )
  | (?<regex> (?<=[(=,:;!&|?{\[>]) [\t ]* / (?![/*]) (?:\\[^\r\n]|\[(?:\\[^\r\n]|[^\]\\\r\n])*\]|[^/\[\\\r\n])+ / [a-z]* )
  | (?<delimiter> [(){}\[\]] )
'@
    $scopes = [Collections.Generic.Stack[object]]::new()
    $currentPath = @()
    $count = 0
    $hasMarker = $false
    $markerPattern = '\A(?:/\*\s*fork-requirement:[ \t]*' + [regex]::Escape($Id) + '\s*\*/|//[ \t]*fork-requirement:[ \t]*' + [regex]::Escape($Id) + '[ \t]*)\z'
    foreach ($token in [regex]::Matches($Text, $tokens.Replace('LITERAL', $literal))) {
        if ($token.Groups['suite'].Success -or $token.Groups['case'].Success) {
            $suite = $token.Groups['suite'].Success
            $label = if ($suite) { $token.Groups['suiteName'].Value } else { $token.Groups['caseName'].Value }
            $name = $label.Substring(1, $label.Length - 2)
            $eligible = $scopes.Count -eq 0 -or $scopes.Peek().Suite
            if ($suite) {
                $scopes.Push(@{ Close = ')'; Suite = $false })
                $scopes.Push(@{ Close = '}'; Suite = $eligible })
                if ($eligible) { $currentPath += $name }
            }
            else {
                $scopes.Push(@{ Close = ')'; Suite = $false })
                if ($eligible -and $Path.Length -eq $currentPath.Length + 1 -and $name -ceq $Path[-1]) {
                    $sameSuite = $true
                    for ($i = 0; $i -lt $currentPath.Length; $i++) {
                        if ($currentPath[$i] -cne $Path[$i]) { $sameSuite = $false; break }
                    }
                    if ($sameSuite) { $count++ }
                }
            }
        }
        elseif ($token.Groups['delimiter'].Success) {
            switch ($token.Value) {
                '(' { $scopes.Push(@{ Close = ')'; Suite = $false }) }
                '[' { $scopes.Push(@{ Close = ']'; Suite = $false }) }
                '{' { $scopes.Push(@{ Close = '}'; Suite = $false }) }
                default {
                    if ($scopes.Count -eq 0 -or $scopes.Peek().Close -ne $token.Value) { return @{ Found = $false; HasMarker = $hasMarker } }
                    if ($scopes.Pop().Suite) { $currentPath = @($currentPath | Select-Object -SkipLast 1) }
                }
            }
        }
        elseif ($token.Groups['comment'].Success -and $token.Value -cmatch $markerPattern) { $hasMarker = $true }
    }
    return @{ Found = ($scopes.Count -eq 0 -and $count -eq 1); HasMarker = $hasMarker }
}

function Test-FrontendTestNode {
    param(
        [string]$Id,
        [string]$TestFile,
        [string]$TestPath,
        [string]$Full,
        $Failures
    )

    $relative = $TestFile
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
        Add-Failure $Failures $Id $relative "test node not found in source: $TestFile::$TestPath (mapped file missing)"
        return
    }

    $parts = @($TestPath -split ' > ')
    $text = [IO.File]::ReadAllText($full)
    $declaration = Test-WebDeclaration $text $parts $Id
    if (-not $declaration.Found) {
        Add-Failure $Failures $Id $relative "test node not found in source: ${TestFile}::$TestPath (missing, ambiguous or unsupported declaration)"
        return
    }

    if (-not $declaration.HasMarker) {
        Add-Failure $Failures $Id $relative "fork-requirement marker missing: expected 'fork-requirement: $Id'"
    }
}

function Test-UnittestMethod {
    param([string]$Text, [string]$Name)

    # Mask string literals and comments while preserving line/indent boundaries.
    $ignored = @'
(?s)"""(?:\\.|(?!""").)*"""|'''(?:\\.|(?!''').)*'''|"(?:\\.|[^"\\\r\n])*"|'(?:\\.|[^'\\\r\n])*'|\#[^\r\n]*
'@
    $source = [regex]::Replace($Text, $ignored, { param($m) $m.Value -replace '[^\r\n]', ' ' })
    $class, $method = $Name -split '\.', 2
    $header = '(?m)^class[ \t]+' + [regex]::Escape($class) + '[ \t]*\([ \t]*unittest\.TestCase[ \t]*\)[ \t]*:[ \t]*\r?$'
    foreach ($match in [regex]::Matches($source, $header)) {
        $indent = $null
        foreach ($line in ($source.Substring($match.Index + $match.Length) -split '\r?\n')) {
            if ($line -notmatch '\S') { continue }
            if ($line -cnotmatch '^( +)\S') { break }
            if ($null -eq $indent) { $indent = $Matches[1].Length }
            if ($Matches[1].Length -lt $indent) { break }
            if ($line -cmatch ('^ {' + $indent + '}def[ \t]+' + [regex]::Escape($method) + '[ \t]*\(')) { return $true }
        }
    }
    return $false
}

function Test-PowerShellNode {
    param([string]$Text, [string]$Kind, [string]$Name)

    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$tokens, [ref]$errors)
    if ($errors.Count -gt 0) { return $false }
    if ($Kind -ceq 'case') {
        foreach ($parameter in $ast.ParamBlock.Parameters) {
            if ($parameter.Name.VariablePath.UserPath -ine 'Case') { continue }
            foreach ($attribute in $parameter.Attributes) {
                if ($attribute -isnot [System.Management.Automation.Language.AttributeAst] -or $attribute.TypeName.Name -ine 'ValidateSet') { continue }
                foreach ($argument in $attribute.PositionalArguments) {
                    if ($argument -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $argument.Value -ceq $Name) { return $true }
                }
            }
        }
        return $false
    }

    $cases = $ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ieq 'It'
    }, $true)
    $matchesByName = 0
    foreach ($case in $cases) {
        $elements = $case.CommandElements
        if ($elements.Count -lt 3 -or $case.InvocationOperator -ne 'Unknown') { continue }
        $label = $elements[1]
        if ($label -is [System.Management.Automation.Language.StringConstantExpressionAst] -and
            $label.StringConstantType -in @('SingleQuoted', 'DoubleQuoted') -and $label.Value -ceq $Name -and
            @($elements | Where-Object { $_ -is [System.Management.Automation.Language.ScriptBlockExpressionAst] }).Count -gt 0) {
            $matchesByName++
        }
    }
    return ($matchesByName -eq 1)
}

function Test-ExplicitTestNode {
    param([string]$FullPath, [string]$File, [string]$Id, [string]$Kind, [string]$Name, $Failures)

    if (-not (Test-Path -LiteralPath $FullPath -PathType Leaf)) {
        Add-Failure $Failures $Id $File "test node not found in source: ${File}::${Kind}:$Name (mapped file missing)"
        return
    }
    $text = [IO.File]::ReadAllText($FullPath)
    $found = if ($Kind -ceq 'unittest') { Test-UnittestMethod $text $Name } else { Test-PowerShellNode $text $Kind $Name }
    if (-not $found) {
        Add-Failure $Failures $Id $File "test node not found in source: ${File}::${Kind}:$Name (missing, ambiguous or unsupported declaration)"
        return
    }
    $marker = '(?m)^[ \t]*#[ \t]*fork-requirement:[ \t]*' + [regex]::Escape($Id) + '[ \t]*\r?$'
    if ($text -cnotmatch $marker) {
        Add-Failure $Failures $Id $File "fork-requirement marker missing: expected 'fork-requirement: $Id'"
    }
}

function Test-TestNode {
    param(
        [string]$Repo,
        [string]$Id,
        [string]$Node,
        $Failures
    )

    $parts = $Node -split '::', 2
    if ($parts.Count -ne 2) {
        Add-Failure $Failures $Id $script:RegistryRelativePath "invalid test node (expected <package>::<TestName> or <file>::<test name>): $Node"
        return
    }
    $left = $parts[0].Trim()
    $right = $parts[1].Trim()
    if (-not $left -or -not $right) {
        Add-Failure $Failures $Id $script:RegistryRelativePath "invalid test node (empty package/file or test name): $Node"
        return
    }

    if ($left -match '\.(ts|tsx|js|jsx|mjs|cjs|vue)$') {
        $full = Resolve-RegistryAnchor $Repo $Id $left 'web' $Failures
        if ($full) { Test-FrontendTestNode -Id $Id -TestFile $left -TestPath $right -Full $full -Failures $Failures }
        return
    }

    if ($right -cmatch '\A(unittest|pester|case):(.+)\z') {
        $kind = $Matches[1]
        $name = $Matches[2]
        $valid = switch ($kind) {
            'unittest' { $left -match '\.py$' -and $name -cmatch '\A[A-Za-z_][A-Za-z_0-9]*\.test[A-Za-z_0-9]*\z' }
            'pester' { $left -match '\.Tests\.ps1$' -and -not [string]::IsNullOrWhiteSpace($name) }
            'case' { $left -match '\.test\.ps1$' -and $name -cmatch '\A[A-Za-z][A-Za-z_0-9-]*\z' }
        }
        if ($valid) {
            $full = Resolve-RegistryAnchor $Repo $Id $left $kind $Failures
            if ($full) { Test-ExplicitTestNode $full $left $Id $kind $name $Failures }
            return
        }
    }
    elseif ($right -cmatch '\ATest[A-Za-z_0-9]+\z' -and $left -notmatch '\.(py|ps1)$') {
        $full = Resolve-RegistryAnchor $Repo $Id $left 'go' $Failures
        if ($full) { Test-GoTestNode -Repo $Repo -Id $Id -PackagePath $left -Directory $full -TestName $right -Failures $Failures }
        return
    }
    Add-Failure $Failures $Id $script:RegistryRelativePath "invalid test node format: $Node (expected Go, Vitest, unittest:, pester: or case:)"
}

function Get-GuardStatus {
    param($Requirement, [bool]$Retired)

    if ($Retired) { return 'retired' }
    $verified = ''
    if ($null -ne $Requirement.guard -and $Requirement.guard.PSObject.Properties['verified']) {
        $verified = [string]$Requirement.guard.verified
    }
    if ($verified) { return "verified $verified" }
    return 'unverified'
}

function Format-MarkdownCell {
    param([string]$Value)
    if ($null -eq $Value) { return '' }
    $cell = ($Value -replace "`r`n", '<br>') -replace "`n", '<br>'
    return $cell.Replace('|', '\|').Trim()
}

function New-RenderContent {
    param([object[]]$Requirements)

    $lines = @(
        '# Fork requirements'
        ''
        '> Generated from `docs/fork/requirements.json` by `ops/check-fork-requirements.ps1 -Render`. Do not edit by hand.'
        ''
        '| ID | Priority | Contract | Tests | Guard |'
        '| --- | --- | --- | --- | --- |'
    )

    foreach ($requirement in $Requirements) {
        $id = [string]$requirement.id
        $priority = [string]$requirement.priority
        $contract = Format-MarkdownCell ([string]$requirement.contract)
        $retired = Test-IsRetired $requirement

        $tests = @()
        if ($requirement.tests -is [System.Array]) { $tests = @($requirement.tests) }
        if ($tests.Count -gt 0) {
            $renderedTests = @()
            foreach ($test in $tests) {
                $renderedTests += ('`' + (Format-MarkdownCell ([string]$test)) + '`')
            }
            $testsCell = $renderedTests -join '<br>'
        }
        elseif ($retired) {
            $testsCell = '-'
        }
        else {
            $testsCell = 'manual'
        }

        $guard = Format-MarkdownCell (Get-GuardStatus -Requirement $requirement -Retired $retired)
        $lines += "| $id | $priority | $contract | $testsCell | $guard |"
    }

    $lines += ''
    return (($lines -join "`n") + "`n")
}

function ConvertTo-NormalizedText {
    param([string]$Text)
    if ($null -eq $Text) { return '' }
    return (($Text -replace "`r`n", "`n").TrimEnd([char]10))
}

function Test-RenderedView {
    param(
        [string]$Repo,
        [string]$RenderFullPath,
        [object[]]$Requirements,
        $Failures
    )

    $relative = $script:RenderRelativePath
    $expected = ConvertTo-NormalizedText (New-RenderContent -Requirements $Requirements)
    if (-not (Test-Path -LiteralPath $RenderFullPath -PathType Leaf)) {
        $id = if ($Requirements.Count -gt 0) { [string]$Requirements[0].id } else { '(view)' }
        Add-Failure $Failures $id $relative 'rendered view missing'
        return
    }

    $actual = ConvertTo-NormalizedText ([IO.File]::ReadAllText($RenderFullPath))
    if ($actual -ceq $expected) { return }

    $expectedLines = $expected -split "`n"
    $actualLines = $actual -split "`n"
    $lineCount = [Math]::Max($expectedLines.Count, $actualLines.Count)
    $lineNumber = 1
    $changedId = ''
    for ($i = 0; $i -lt $lineCount; $i++) {
        $expectedLine = if ($i -lt $expectedLines.Count) { $expectedLines[$i] } else { '' }
        $actualLine = if ($i -lt $actualLines.Count) { $actualLines[$i] } else { '' }
        if ($expectedLine -cne $actualLine) {
            $lineNumber = $i + 1
            if ($expectedLine -match '^\|\s*([A-Z]+-\d\d)\s*\|') { $changedId = $matches[1] }
            elseif ($actualLine -match '^\|\s*([A-Z]+-\d\d)\s*\|') { $changedId = $matches[1] }
            break
        }
    }
    if (-not $changedId -and $Requirements.Count -gt 0) { $changedId = [string]$Requirements[0].id }
    Add-Failure $Failures $changedId $relative "rendered view is stale at line $lineNumber"
}

function Test-Repository {
    param([string]$Repo, [bool]$RenderView)

    $failures = New-Object System.Collections.ArrayList
    $result = [pscustomobject][ordered]@{
        repository      = (Split-Path -Leaf $Repo)
        requirementsPath = $script:RegistryRelativePath
        ok              = $false
        requirementCount = 0
        retiredCount    = 0
        failures        = $failures
    }

    $registryFull = Resolve-RegistryAnchor $Repo '-' $script:RegistryRelativePath 'registry' $failures
    $renderFull = Resolve-RegistryAnchor $Repo '-' $script:RenderRelativePath 'render' $failures
    if (-not $registryFull -or -not $renderFull) { return $result }
    if (-not (Test-Path -LiteralPath $registryFull -PathType Leaf)) {
        Add-Failure $failures '-' $script:RegistryRelativePath "requirements registry missing: $registryFull"
        return $result
    }

    try {
        $raw = [IO.File]::ReadAllText($registryFull)
        $document = $raw | ConvertFrom-Json
    }
    catch {
        Add-Failure $failures '-' $script:RegistryRelativePath "invalid JSON: $($_.Exception.Message)"
        return $result
    }

    if ($null -eq $document -or -not ($document.PSObject.Properties.Name -contains 'requirements')) {
        Add-Failure $failures '-' $script:RegistryRelativePath "requirements must be an array at the top level"
        return $result
    }
    if (-not ($document.requirements -is [System.Array])) {
        Add-Failure $failures '-' $script:RegistryRelativePath 'requirements must be an array'
        return $result
    }

    $requirements = @($document.requirements)
    if ($requirements.Count -eq 0) {
        Add-Failure $failures '-' $script:RegistryRelativePath 'requirements must not be empty'
        return $result
    }
    $result.requirementCount = $requirements.Count
    $seenIds = @{}
    $forbidRules = New-Object System.Collections.ArrayList

    for ($index = 0; $index -lt $requirements.Count; $index++) {
        $requirement = $requirements[$index]
        $properties = @($requirement.PSObject.Properties.Name)
        $id = if ($properties -contains 'id') { [string]$requirement.id } else { '' }
        $displayId = if (-not [string]::IsNullOrWhiteSpace($id)) { $id } else { "(requirement #$($index + 1))" }

        foreach ($field in $script:RequiredFields) {
            if ($properties -notcontains $field) {
                Add-Failure $failures $displayId $script:RegistryRelativePath "missing field: $field"
            }
        }
        if ($properties -notcontains 'id') { continue }
        if ([string]::IsNullOrWhiteSpace($id)) {
            Add-Failure $failures $displayId $script:RegistryRelativePath 'invalid id: must not be empty'
            continue
        }
        if ($requirement.id -isnot [string] -or $id -cnotmatch '\A[A-Z]+-[0-9]{2}\z') {
            Add-Failure $failures $id $script:RegistryRelativePath "invalid id: '$id' (expected \A[A-Z]+-[0-9]{2}\z)"
            continue
        }
        if ($seenIds.ContainsKey($id)) {
            Add-Failure $failures $id $script:RegistryRelativePath "duplicate id: '$id'"
        }
        else {
            $seenIds[$id] = $true
        }

        if ($properties -contains 'priority') {
            $priority = [string]$requirement.priority
            if (@('P0', 'P1', 'P2') -notcontains $priority) {
                Add-Failure $failures $id $script:RegistryRelativePath "invalid priority: '$priority' (expected P0, P1 or P2)"
            }
        }
        else {
            $priority = ''
        }

        $retired = $false
        if ($properties -contains 'retired') {
            if ($requirement.retired -is [bool]) {
                $retired = [bool]$requirement.retired
            }
            else {
                Add-Failure $failures $id $script:RegistryRelativePath 'retired must be a boolean'
            }
        }
        if ($retired) { $result.retiredCount++ }

        $notes = if ($properties -contains 'notes') { [string]$requirement.notes } else { '' }

        if ($properties -contains 'surface' -and -not ($requirement.surface -is [System.Array])) {
            Add-Failure $failures $id $script:RegistryRelativePath 'surface must be an array'
        }
        if ($properties -contains 'guard' -and -not ($requirement.guard -is [System.Management.Automation.PSCustomObject] -or $requirement.guard -is [System.Collections.IDictionary])) {
            Add-Failure $failures $id $script:RegistryRelativePath 'guard must be an object'
        }

        if ($retired) {
            $hasRetireWord = $notes -match '(?i)(retir|delet|remov|删除|退役|移除)'
            $hasCommit = $notes -match '(?i)\b[0-9a-f]{7,40}\b'
            if (-not $hasRetireWord -or -not $hasCommit) {
                Add-Failure $failures $id $script:RegistryRelativePath 'retired notes missing deletion evidence (retired/deleted wording plus a commit id)'
            }
        }

        $tests = @()
        $testsValid = $true
        if ($properties -contains 'tests') {
            if ($requirement.tests -is [System.Array]) {
                $tests = @($requirement.tests)
            }
            else {
                $testsValid = $false
                Add-Failure $failures $id $script:RegistryRelativePath 'tests must be an array'
            }
        }

        if (-not $retired -and $testsValid) {
            if ($tests.Count -eq 0) {
                if ($priority -eq 'P2') {
                    if ($notes -notmatch '(?i)manual:\s*\S') {
                        Add-Failure $failures $id $script:RegistryRelativePath 'manual reason missing: P2 with empty tests requires notes containing manual: <reason>'
                    }
                }
                else {
                    Add-Failure $failures $id $script:RegistryRelativePath "tests must not be empty: $priority requires at least one mapped test node"
                }
            }
            foreach ($test in $tests) {
                if ($test -isnot [string] -or [string]::IsNullOrWhiteSpace($test)) {
                    Add-Failure $failures $id $script:RegistryRelativePath 'empty test node'
                    continue
                }
                Test-TestNode -Repo $Repo -Id $id -Node ([string]$test) -Failures $failures
            }
        }

        $files = @()
        $filesValid = $true
        if ($properties -contains 'files') {
            if ($requirement.files -is [System.Array]) {
                $files = @($requirement.files)
            }
            else {
                $filesValid = $false
                Add-Failure $failures $id $script:RegistryRelativePath 'files must be an array'
            }
        }

        if (-not $retired -and $filesValid) {
            foreach ($file in $files) {
                if ($file -isnot [string] -or [string]::IsNullOrWhiteSpace($file)) {
                    Add-Failure $failures $id $script:RegistryRelativePath 'protected file path must be a non-empty string'
                    continue
                }
                $relative = $file.Replace('\', '/')
                # Do not normalize an explicit hub qualifier before matching its allowlist.
                if ($file.StartsWith('hub:', [StringComparison]::Ordinal)) { $relative = $file }
                $full = Resolve-RegistryAnchor $Repo $id $relative 'file' $failures
                if ($full -and -not (Test-Path -LiteralPath $full -PathType Leaf)) {
                    Add-Failure $failures $id $relative 'file missing'
                }
            }
        }

        if ($properties -contains 'forbid') {
            if ($requirement.forbid -is [System.Array]) {
                $forbidPatterns = @($requirement.forbid)
                if (-not $retired -and $priority -eq 'P0' -and $forbidPatterns.Count -eq 0) {
                    Add-Failure $failures $id $script:RegistryRelativePath 'forbid must not be empty: active P0 requires at least one pattern'
                }
            }
            else {
                $forbidPatterns = @()
                Add-Failure $failures $id $script:RegistryRelativePath 'forbid must be an array of regular expressions'
            }
            foreach ($patternValue in $forbidPatterns) {
                $pattern = [string]$patternValue
                if ($patternValue -isnot [string]) {
                    Add-Failure $failures $id $script:RegistryRelativePath 'forbid pattern must be a string'
                    continue
                }
                if ([string]::IsNullOrWhiteSpace($pattern)) {
                    Add-Failure $failures $id $script:RegistryRelativePath 'empty forbid pattern'
                    continue
                }
                try {
                    # Do not infer literals or options from a regex's source text.
                    $regex = [regex]::new($pattern, [Text.RegularExpressions.RegexOptions]::Multiline, [TimeSpan]::FromSeconds(2))
                    $forbidRules.Add([pscustomobject]@{
                            Id       = $id
                            Pattern  = $pattern
                            Regex    = $regex
                            Reported = $false
                        }) | Out-Null
                }
                catch {
                    Add-Failure $failures $id $script:RegistryRelativePath "invalid forbid regex: '$pattern' ($($_.Exception.Message))"
                }
            }
        }
    }

    Find-ForbidMatches -Repo $Repo -Rules $forbidRules -RegistryFullPath $registryFull -RenderFullPath $renderFull -Failures $failures

    if ($RenderView) {
        try {
            [IO.File]::WriteAllText($renderFull, (New-RenderContent -Requirements $requirements), $script:Utf8NoBom)
        }
        catch {
            Add-Failure $failures '-' $script:RenderRelativePath "rendered view could not be written: $($_.Exception.Message)"
        }
    }

    Test-RenderedView -Repo $Repo -RenderFullPath $renderFull -Requirements $requirements -Failures $failures

    $result.ok = ($failures.Count -eq 0)
    return $result
}

function Write-HumanReport {
    param($Results)

    foreach ($result in $Results) {
        if ($result.failures.Count -eq 0) {
            Write-Output ("[{0}] ok: {1} requirements, {2} retired" -f $result.repository, $result.requirementCount, $result.retiredCount)
            continue
        }
        Write-Output ("[{0}] FAIL: {1} failure(s), {2} requirements, {3} retired" -f $result.repository, $result.failures.Count, $result.requirementCount, $result.retiredCount)
        foreach ($failure in $result.failures) {
            Write-Output ("  FAIL [{0}] {1} {2} reason={3}" -f $result.repository, $failure.id, $failure.file, $failure.reason)
        }
    }
}

function New-SelfTestFixture {
    $root = Join-Path ([IO.Path]::GetTempPath()) ('cpa-fork-requirements-selftest-' + [guid]::NewGuid().ToString('N'))
    $repo = Join-Path $root 'CPA-SelfTest'
    $registryDir = Join-Path $repo 'docs\fork'
    $goDir = Join-Path $repo 'internal\sample'
    foreach ($directory in @($registryDir, $goDir)) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }

    $registryPath = Join-Path $registryDir 'requirements.json'
    $goPath = Join-Path $goDir 'sample.go'
    $goTestPath = Join-Path $goDir 'sample_test.go'
    $protectedPath = Join-Path $registryDir 'protected.md'

    [IO.File]::WriteAllText($protectedPath, "# Protected`n`nDo not delete this contract fixture.`n", $script:Utf8NoBom)
    [IO.File]::WriteAllText($goPath, "package sample`n`nfunc Sample() string { return `"sample`" }`n", $script:Utf8NoBom)
    [IO.File]::WriteAllText($goTestPath, @'
package sample

import "testing"

// fork-requirement: FIX-01
func TestSampleGuard(t *testing.T) {
	if Sample() != "sample" {
		t.Fatal("sample changed")
	}
}
'@, $script:Utf8NoBom)

    $registry = [ordered]@{
        requirements = @(
            [ordered]@{
                id       = 'FIX-01'
                title    = 'Sample guard'
                priority = 'P0'
                contract = 'The sample contract stays local to the fork.'
                surface  = @('internal/sample')
                files    = @('internal/sample/sample.go', 'docs/fork/protected.md')
                tests    = @('./internal/sample::TestSampleGuard')
                forbid   = @('UPSTREAM_LEGACY_BALANCE_TOKEN')
                guard    = [ordered]@{ verified = '2026-12-02'; revert_commits = @('abc1234') }
                notes    = ''
            }
        )
    }
    [IO.File]::WriteAllText($registryPath, (($registry | ConvertTo-Json -Depth 12) + "`n"), $script:Utf8NoBom)

    return [pscustomobject]@{
        Root          = $root
        Repo          = $repo
        RegistryPath  = $registryPath
        GoPath        = $goPath
        GoTestPath    = $goTestPath
        ProtectedPath = $protectedPath
    }
}

function Invoke-SelfCheck {
    param([string]$Repo, [switch]$RenderView)

    # An invoked script has its own scope; exit sets LASTEXITCODE without spawning a console.
    $childOutput = & $PSCommandPath -RepoPath $Repo -Render:$RenderView 2>&1 | Out-String
    $childExit = $LASTEXITCODE
    return [pscustomobject]@{ ExitCode = $childExit; Output = $childOutput }
}

function Invoke-SelfTestScenario {
    param(
        [string]$Name,
        [bool]$ExpectGreen,
        [string]$ExpectedReason,
        [scriptblock]$Mutate
    )

    $fixture = New-SelfTestFixture
    $exitCode = 'n/a'
    $reportReason = if ($ExpectGreen) { 'none' } else { $ExpectedReason }
    $reportId = if ($ExpectGreen) { 'none' } else { 'FIX-01' }
    $checkOutput = ''
    $ok = $false

    try {
        $renderResult = Invoke-SelfCheck -Repo $fixture.Repo -RenderView
        if ($renderResult.ExitCode -ne 0) {
            $reportReason = 'fixture render failed'
            $checkOutput = $renderResult.Output
        }
        else {
            if ($Mutate) { & $Mutate $fixture }
            $checkResult = Invoke-SelfCheck -Repo $fixture.Repo
            $exitCode = $checkResult.ExitCode
            $checkOutput = $checkResult.Output
            if ($ExpectGreen) {
                $ok = ($checkResult.ExitCode -eq 0) -and ($checkResult.Output -notmatch 'reason=')
            }
            else {
                $ok = ($checkResult.ExitCode -ne 0) -and
                    ($checkResult.Output -match 'FIX-01') -and
                    ($checkResult.Output -match ('reason=' + [regex]::Escape($ExpectedReason)))
            }
        }
    }
    catch {
        $reportReason = 'exception: ' + $_.Exception.Message
    }
    finally {
        if (Test-Path -LiteralPath $fixture.Root) {
            Remove-Item -LiteralPath $fixture.Root -Recurse -Force
        }
    }

    $status = if ($ok) { 'PASS' } else { 'FAIL' }
    Write-Host ("selftest [{0}]: {1} (exit={2}, id={3}, reason={4})" -f $Name, $status, $exitCode, $reportId, $reportReason)
    if (-not $ok -and $checkOutput) {
        $oneLine = (($checkOutput -replace "`r", '') -replace "`n", ' | ').Trim()
        Write-Host ("  output: {0}" -f $oneLine)
    }
    return $ok
}

function Invoke-SelfTest {
    $results = @()

    $results += Invoke-SelfTestScenario -Name 'test-node-missing' -ExpectedReason 'test node not found' -Mutate {
        param($fixture)
        $text = [IO.File]::ReadAllText($fixture.GoTestPath) -replace 'func TestSampleGuard\(', 'func TestSampleGuardRenamed('
        [IO.File]::WriteAllText($fixture.GoTestPath, $text, $script:Utf8NoBom)
    }

    $results += Invoke-SelfTestScenario -Name 'fork-requirement-marker-missing' -ExpectedReason 'fork-requirement marker missing' -Mutate {
        param($fixture)
        $text = [IO.File]::ReadAllText($fixture.GoTestPath) -replace '// fork-requirement: FIX-01', '// marker removed'
        [IO.File]::WriteAllText($fixture.GoTestPath, $text, $script:Utf8NoBom)
    }

    $results += Invoke-SelfTestScenario -Name 'protected-file-missing' -ExpectedReason 'file missing' -Mutate {
        param($fixture)
        Remove-Item -LiteralPath $fixture.ProtectedPath -Force
    }

    $results += Invoke-SelfTestScenario -Name 'forbid-match' -ExpectedReason 'forbid pattern matched' -Mutate {
        param($fixture)
        Add-Content -LiteralPath $fixture.GoPath -Value 'const UPSTREAM_LEGACY_BALANCE_TOKEN = "regressed"'
    }

    $results += Invoke-SelfTestScenario -Name 'render-stale' -ExpectedReason 'rendered view is stale' -Mutate {
        param($fixture)
        $json = [IO.File]::ReadAllText($fixture.RegistryPath) | ConvertFrom-Json
        $json.requirements[0].contract = 'Changed contract requiring a re-render.'
        [IO.File]::WriteAllText($fixture.RegistryPath, (($json | ConvertTo-Json -Depth 12) + "`n"), $script:Utf8NoBom)
    }

    $results += Invoke-SelfTestScenario -Name 'valid-registry' -ExpectGreen $true

    $passed = @($results | Where-Object { $_ }).Count
    $failed = $results.Count - $passed
    Write-Host ("selftest result: {0} passed, {1} failed" -f $passed, $failed)
    if ($failed -gt 0) { return 1 }
    return 0
}

if ($SelfTest) {
    $selfTestExit = Invoke-SelfTest
    exit $selfTestExit
}

if ($RepoPath.Count -eq 0) {
    Write-Output 'usage: check-fork-requirements.ps1 -RepoPath <path>[,<path>] | all [-Render] [-Json]'
    Write-Output '       check-fork-requirements.ps1 -SelfTest'
    exit 2
}

$candidates = New-Object System.Collections.ArrayList
foreach ($entry in $RepoPath) {
    if ($entry -eq 'all') {
        $directories = @(Get-ChildItem -LiteralPath $HubPath -Directory -Filter 'CPA-*' -ErrorAction SilentlyContinue | Sort-Object Name)
        if ($directories.Count -eq 0) {
            Write-Output "no CPA-* directories found under HubPath: $HubPath; supply -HubPath or an explicit -RepoPath"
            exit 2
        }
        foreach ($directory in $directories) { $candidates.Add($directory.FullName) | Out-Null }
        continue
    }
    $candidates.Add($entry) | Out-Null
}

$results = New-Object System.Collections.ArrayList
$seenRepositories = @{}
foreach ($candidate in $candidates) {
    if (-not (Test-Path -LiteralPath $candidate)) {
        $leaf = Split-Path -Leaf ($candidate.TrimEnd('\', '/'))
        if (-not $leaf) { $leaf = $candidate }
        $failure = [pscustomobject][ordered]@{ id = '-'; file = $candidate; reason = 'repository path not found' }
        $results.Add([pscustomobject][ordered]@{
                repository       = $leaf
                requirementsPath = $script:RegistryRelativePath
                ok               = $false
                requirementCount = 0
                retiredCount     = 0
                failures         = @($failure)
            }) | Out-Null
        continue
    }
    if (-not (Test-Path -LiteralPath $candidate -PathType Container)) {
        $leaf = Split-Path -Leaf ($candidate.TrimEnd('\', '/'))
        $failure = [pscustomobject][ordered]@{ id = '-'; file = $candidate; reason = 'repository path is not a directory' }
        $results.Add([pscustomobject][ordered]@{
                repository       = $leaf
                requirementsPath = $script:RegistryRelativePath
                ok               = $false
                requirementCount = 0
                retiredCount     = 0
                failures         = @($failure)
            }) | Out-Null
        continue
    }

    $fullPath = (Resolve-Path -LiteralPath $candidate).ProviderPath
    $key = $fullPath.ToLowerInvariant()
    if ($seenRepositories.ContainsKey($key)) { continue }
    $seenRepositories[$key] = $true
    $results.Add((Test-Repository -Repo $fullPath -RenderView $Render.IsPresent)) | Out-Null
}

$totalFailures = 0
foreach ($result in $results) { $totalFailures += $result.failures.Count }

if ($Json) {
    $summary = [ordered]@{
        ok           = ($totalFailures -eq 0)
        failureCount = $totalFailures
        repositories = @($results)
    }
    Write-Output ($summary | ConvertTo-Json -Depth 10)
}
else {
    Write-HumanReport -Results $results
}

if ($totalFailures -gt 0) { exit 1 }
exit 0
