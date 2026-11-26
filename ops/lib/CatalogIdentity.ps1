<#
.SYNOPSIS
    Shared helpers for the CPA resource catalog identity tools.

.DESCRIPTION
    Dot-source this file. PowerShell 5.1 only; no external modules.

    A source file's physical identity is
        volume:fileIndexHigh:fileIndexLow:creationTimeHigh:creationTimeLow
    with every field printed as an unsigned decimal integer, read through
    GetFileInformationByHandle (as CPA Core does).

    A record's file_seal is  hex(HMAC_SHA256(seal.key, ascii(identity))).
    The catalog's source_seal is
        hex(HMAC_SHA256(key, json({path: hex(HMAC_SHA256(key, json([fileSeal, contentSeal]))) })))
    with object keys sorted by ordinal order and strings JSON escaped.
#>

if (-not ([System.Management.Automation.PSTypeName]'CpaCatalogNative').Type) {
    Add-Type -TypeDefinition @'
using System;
using System.Globalization;
using System.Runtime.InteropServices;

public static class CpaCatalogNative
{
    [StructLayout(LayoutKind.Sequential)]
    private struct BY_HANDLE_FILE_INFORMATION
    {
        public uint FileAttributes;
        public System.Runtime.InteropServices.ComTypes.FILETIME CreationTime;
        public System.Runtime.InteropServices.ComTypes.FILETIME LastAccessTime;
        public System.Runtime.InteropServices.ComTypes.FILETIME LastWriteTime;
        public uint VolumeSerialNumber;
        public uint FileSizeHigh;
        public uint FileSizeLow;
        public uint NumberOfLinks;
        public uint FileIndexHigh;
        public uint FileIndexLow;
    }

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern IntPtr CreateFileW(string name, uint access, uint share, IntPtr sec, uint disp, uint flags, IntPtr tmpl);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetFileInformationByHandle(IntPtr handle, out BY_HANDLE_FILE_INFORMATION info);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr handle);

    // 0 access, share read/write/delete, OPEN_EXISTING, no create flags.
    private const uint GenericRead = 0;
    private const uint ShareAll = 7;
    private const uint OpenExisting = 3;
    private const uint FileFlagNone = 0;

    public static string GetIdentity(string path)
    {
        IntPtr handle = CreateFileW(path, GenericRead, ShareAll, IntPtr.Zero, OpenExisting, FileFlagNone, IntPtr.Zero);
        if (handle == IntPtr.Zero || handle == new IntPtr(-1))
        {
            throw new System.IO.IOException("CreateFileW failed for " + path
                + " (win32 " + Marshal.GetLastWin32Error().ToString(CultureInfo.InvariantCulture) + ")");
        }
        try
        {
            BY_HANDLE_FILE_INFORMATION info;
            if (!GetFileInformationByHandle(handle, out info))
            {
                throw new System.IO.IOException("GetFileInformationByHandle failed for " + path
                    + " (win32 " + Marshal.GetLastWin32Error().ToString(CultureInfo.InvariantCulture) + ")");
            }
            return string.Concat(
                info.VolumeSerialNumber.ToString(CultureInfo.InvariantCulture), ":",
                info.FileIndexHigh.ToString(CultureInfo.InvariantCulture), ":",
                info.FileIndexLow.ToString(CultureInfo.InvariantCulture), ":",
                ((uint)info.CreationTime.dwHighDateTime).ToString(CultureInfo.InvariantCulture), ":",
                ((uint)info.CreationTime.dwLowDateTime).ToString(CultureInfo.InvariantCulture));
        }
        finally
        {
            CloseHandle(handle);
        }
    }
}
'@
}

function Resolve-CatalogPath {
    <#
    .SYNOPSIS
        Turn a possibly relative path into an absolute path.
    .PARAMETER Base
        Directory used for relative paths. Defaults to the current location.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [string]$Base
    )

    if ($Path -match '^[A-Za-z]:' -or $Path.StartsWith('\\')) {
        return [System.IO.Path]::GetFullPath($Path)
    }
    if (-not $Base) {
        $Base = (Get-Location).ProviderPath
    }
    return [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($Base, $Path))
}

function Get-CatalogGateAnchorPath {
    <#
    .SYNOPSIS
        Gate anchor file that sits next to the config file.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$ConfigPath)

    $cfg = Resolve-CatalogPath -Path $ConfigPath
    return ($cfg + '.gate-floor-v1')
}

function Resolve-CatalogAuthDir {
    <#
    .SYNOPSIS
        Resolve the auth directory from the config file, falling back to
        <config dir>\auths.
    .DESCRIPTION
        Only the `oauth:` block is scanned; the first `auth-dir:` value inside
        it wins. Relative values are resolved against the config directory.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$ConfigPath)

    $cfg = Resolve-CatalogPath -Path $ConfigPath
    $cfgDir = Split-Path -Parent $cfg
    $default = Join-Path $cfgDir 'auths'
    if (-not [System.IO.File]::Exists($cfg)) {
        return $default
    }

    $lines = [System.IO.File]::ReadAllLines($cfg)
    $inOauth = $false
    $oauthIndent = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        if ($line -match '^\s*#') { continue }
        if ($line -match '^\s*$') { continue }

        if (-not $inOauth) {
            if ($line -match '^(?<indent>[ \t]*)oauth:[ \t]*$') {
                $inOauth = $true
                $oauthIndent = $Matches['indent'].Length
            }
            continue
        }

        $indent = ($line -replace '^([ \t]*).*$', '$1').Length
        if ($indent -le $oauthIndent) { break }

        if ($line -match '^[ \t]+auth-dir:[ \t]*(?<value>.+?)[ \t]*$') {
            $value = $Matches['value'].Trim()
            $value = $value.Trim('"').Trim("'")
            if ($value) {
                return (Resolve-CatalogPath -Path $value -Base $cfgDir)
            }
        }
    }
    return $default
}

function Get-CatalogSourceFiles {
    <#
    .SYNOPSIS
        Absolute paths of every file the catalog seals: the config file plus
        every *.json file below the auth directory (recursive).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$ConfigPath,
        [string]$AuthDir
    )

    $files = New-Object 'System.Collections.Generic.List[string]'
    $files.Add((Resolve-CatalogPath -Path $ConfigPath))

    if ($AuthDir) {
        $resolvedAuth = Resolve-CatalogPath -Path $AuthDir
        if (Test-Path -LiteralPath $resolvedAuth -PathType Container) {
            $authFiles = Get-ChildItem -LiteralPath $resolvedAuth -Recurse -File -Filter '*.json' |
                Sort-Object -Property FullName
            foreach ($authFile in $authFiles) {
                $files.Add($authFile.FullName)
            }
        }
    }

    return $files.ToArray()
}

function Get-CatalogHmacHex {
    <#
    .SYNOPSIS
        Lowercase hex of HMAC-SHA256(Key, Bytes).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][byte[]]$Key,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][byte[]]$Bytes
    )

    if ($Key.Length -eq 0) {
        throw 'catalog hmac: key must not be empty'
    }
    $hmac = New-Object System.Security.Cryptography.HMACSHA256
    $hmac.Key = $Key
    try {
        $digest = $hmac.ComputeHash($Bytes)
    }
    finally {
        $hmac.Dispose()
    }
    return ([System.BitConverter]::ToString($digest) -replace '-', '').ToLowerInvariant()
}

function ConvertTo-CatalogJsonString {
    <#
    .SYNOPSIS
        Quote and escape a string the way the catalog's seal input expects.
    #>
    [CmdletBinding()]
    param([AllowEmptyString()][AllowNull()][string]$Value)

    if ($null -eq $Value) { $Value = '' }

    $builder = New-Object System.Text.StringBuilder
    [void]$builder.Append('"')
    foreach ($char in $Value.ToCharArray()) {
        $code = [int][char]$char
        if ($char -eq '\') { [void]$builder.Append('\\') }
        elseif ($char -eq '"') { [void]$builder.Append('\"') }
        elseif ($char -eq "`n") { [void]$builder.Append('\n') }
        elseif ($char -eq "`r") { [void]$builder.Append('\r') }
        elseif ($char -eq "`t") { [void]$builder.Append('\t') }
        elseif ($code -lt 32) { [void]$builder.Append('\u' + $code.ToString('x4')) }
        else { [void]$builder.Append($char) }
    }
    [void]$builder.Append('"')
    return $builder.ToString()
}

function Get-CatalogFileIdentity {
    <#
    .SYNOPSIS
        Physical identity string of a file.
    .OUTPUTS
        System.String, "volume:fileIndexHigh:fileIndexLow:creationTimeHigh:creationTimeLow".
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Path)

    $full = Resolve-CatalogPath -Path $Path
    if (-not [System.IO.File]::Exists($full)) {
        throw "catalog identity: file not found: $full"
    }
    return [CpaCatalogNative]::GetIdentity($full)
}

function Get-CatalogFileSeal {
    <#
    .SYNOPSIS
        Per-record file_seal of one source file.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][byte[]]$Key,
        [Parameter(Mandatory = $true)][string]$Path
    )

    $identity = Get-CatalogFileIdentity -Path $Path
    return (Get-CatalogHmacHex -Key $Key -Bytes ([System.Text.Encoding]::ASCII.GetBytes($identity)))
}

function Get-CatalogSourceSeal {
    <#
    .SYNOPSIS
        Catalog-wide source_seal over every source file.
    .DESCRIPTION
        hex(HMAC_SHA256(key, json({path: leaf}))) where
        leaf = hex(HMAC_SHA256(key, json([fileSeal, contentSeal]))) and
        contentSeal = hex(HMAC_SHA256(key, fileBytes)). Object keys are emitted
        in ordinal order so the result never depends on hashtable ordering.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][byte[]]$Key,
        [Parameter(Mandatory = $true)][string[]]$Files
    )

    $pairs = New-Object 'System.Collections.Generic.SortedDictionary[string,string]' ([System.StringComparer]::Ordinal)

    foreach ($file in $Files) {
        $full = Resolve-CatalogPath -Path $file
        if (-not [System.IO.File]::Exists($full)) {
            throw "catalog source seal: file not found: $full"
        }
        $fileSeal = Get-CatalogFileSeal -Key $Key -Path $full
        $contentSeal = Get-CatalogHmacHex -Key $Key -Bytes ([System.IO.File]::ReadAllBytes($full))
        $leafInput = '[' + (ConvertTo-CatalogJsonString -Value $fileSeal) + ',' + (ConvertTo-CatalogJsonString -Value $contentSeal) + ']'
        $pairs[$full] = Get-CatalogHmacHex -Key $Key -Bytes ([System.Text.Encoding]::UTF8.GetBytes($leafInput))
    }

    $builder = New-Object System.Text.StringBuilder
    [void]$builder.Append('{')
    $first = $true
    foreach ($entry in $pairs.GetEnumerator()) {
        if (-not $first) { [void]$builder.Append(',') }
        $first = $false
        [void]$builder.Append((ConvertTo-CatalogJsonString -Value $entry.Key))
        [void]$builder.Append(':')
        [void]$builder.Append((ConvertTo-CatalogJsonString -Value $entry.Value))
    }
    [void]$builder.Append('}')

    return (Get-CatalogHmacHex -Key $Key -Bytes ([System.Text.Encoding]::UTF8.GetBytes($builder.ToString())))
}

function Get-CatalogSealKey {
    <#
    .SYNOPSIS
        Read the 32 byte seal key next to the catalog state.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$StateDir)

    $keyPath = Join-Path (Resolve-CatalogPath -Path $StateDir) 'seal.key'
    if (-not [System.IO.File]::Exists($keyPath)) {
        throw "catalog seal key: file not found: $keyPath"
    }
    $key = [System.IO.File]::ReadAllBytes($keyPath)
    if ($key.Length -eq 0) {
        throw "catalog seal key: file is empty: $keyPath"
    }
    return , $key
}

function Read-CatalogState {
    <#
    .SYNOPSIS
        Parse catalog.json into a PSCustomObject.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Path)

    $full = Resolve-CatalogPath -Path $Path
    if (-not [System.IO.File]::Exists($full)) {
        throw "catalog state: file not found: $full"
    }
    $text = [System.IO.File]::ReadAllText($full)
    if ([string]::IsNullOrWhiteSpace($text)) {
        throw "catalog state: file is empty: $full"
    }
    try {
        $state = $text | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        throw "catalog state: not valid JSON: $full ($($_.Exception.Message))"
    }
    return $state
}

function Write-CatalogState {
    <#
    .SYNOPSIS
        Write catalog.json as UTF-8 without BOM, atomically.
    .DESCRIPTION
        The document is serialized compactly (matching Core's own writer), then
        written to a temp file in the same directory and swapped in.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)]$State
    )

    $full = Resolve-CatalogPath -Path $Path
    $directory = Split-Path -Parent $full
    if (-not (Test-Path -LiteralPath $directory -PathType Container)) {
        throw "catalog state: directory not found: $directory"
    }

    $json = $State | ConvertTo-Json -Depth 100 -Compress
    $encoding = New-Object System.Text.UTF8Encoding($false)
    $bytes = $encoding.GetBytes($json)

    $tempPath = Join-Path $directory ('.catalog.json.tmp-' + [Guid]::NewGuid().ToString('n'))
    [System.IO.File]::WriteAllBytes($tempPath, $bytes)
    try {
        if ([System.IO.File]::Exists($full)) {
            try {
                [System.IO.File]::Replace($tempPath, $full, $null, $true)
            }
            catch {
                Move-Item -LiteralPath $tempPath -Destination $full -Force -ErrorAction Stop
            }
        }
        else {
            Move-Item -LiteralPath $tempPath -Destination $full -Force -ErrorAction Stop
        }
    }
    finally {
        if ([System.IO.File]::Exists($tempPath)) {
            Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
        }
    }
}

function Get-CatalogValue {
    <#
    .SYNOPSIS
        Read a property without throwing when it is absent.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()]$Object,
        [Parameter(Mandatory = $true)][string]$Name,
        [AllowNull()]$Default = $null
    )

    if ($null -eq $Object) { return $Default }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) { return $Default }
    return $property.Value
}

function Set-CatalogValue {
    <#
    .SYNOPSIS
        Write a property on a catalog object, adding it when absent.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]$Object,
        [Parameter(Mandatory = $true)][string]$Name,
        [AllowNull()]$Value
    )

    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) {
        $Object | Add-Member -MemberType NoteProperty -Name $Name -Value $Value
    }
    else {
        $property.Value = $Value
    }
}

function Get-CatalogRecordList {
    <#
    .SYNOPSIS
        Enumerate catalog records as Id/Record pairs.
    .DESCRIPTION
        Records are stored as an object keyed by resource id. A JSON array is
        also accepted; its key then comes from target.resource_id.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)]$State)

    $list = New-Object 'System.Collections.Generic.List[object]'
    $records = Get-CatalogValue -Object $State -Name 'records'
    if ($null -eq $records) { return $list.ToArray() }

    if ($records -is [System.Array]) {
        foreach ($record in $records) {
            $target = Get-CatalogValue -Object $record -Name 'target'
            $id = [string](Get-CatalogValue -Object $target -Name 'resource_id' -Default '')
            if (-not $id) { $id = [string](Get-CatalogValue -Object $record -Name 'id' -Default '') }
            [void]$list.Add([pscustomobject]@{ Id = $id; Record = $record })
        }
        return $list.ToArray()
    }

    foreach ($property in $records.PSObject.Properties) {
        [void]$list.Add([pscustomobject]@{ Id = $property.Name; Record = $property.Value })
    }
    return $list.ToArray()
}

function Get-CatalogSourceIndex {
    <#
    .SYNOPSIS
        Index every source file's text and, for auth JSON files, the root
        resource_id it owns.
    .OUTPUTS
        Hashtable mapping absolute path to @{ Text = <file text>; ResourceId = <id or $null> }.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string[]]$SourceFiles)

    $index = @{}
    foreach ($file in $SourceFiles) {
        $full = Resolve-CatalogPath -Path $file
        $entry = @{ Text = ''; ResourceId = $null }
        if ([System.IO.File]::Exists($full)) {
            $entry.Text = [System.IO.File]::ReadAllText($full)
            if ([System.IO.Path]::GetExtension($full) -eq '.json') {
                $parsed = $null
                try {
                    $parsed = $entry.Text | ConvertFrom-Json -ErrorAction Stop
                }
                catch {
                    $parsed = $null
                }
                if ($null -ne $parsed) {
                    $rootId = [string](Get-CatalogValue -Object $parsed -Name 'resource_id' -Default '')
                    if ($rootId) { $entry.ResourceId = $rootId }
                }
            }
        }
        $index[$full] = $entry
    }
    return $index
}

function Get-CatalogRecordOwnership {
    <#
    .SYNOPSIS
        Resolve a record's owner together with every source file that mentions
        the record id.
    .DESCRIPTION
        Owner priority, unchanged:
          (a) an auth JSON whose root resource_id equals the record id;
          (b) the config file, when its text contains the id exactly once;
          (c) exactly one source file whose text contains the id;
          (d) otherwise none.

        Candidates are all source files whose text contains the id. They let a
        caller tell the two shapes of "no owner" apart: no candidate at all
        means the id is not in use, while two or more candidates mean the id is
        in use but no source file owns it uniquely (ambiguous in use).
    .OUTPUTS
        Hashtable @{ Owner = <absolute path or $null>; Candidates = <string[]>;
        Ambiguous = <bool, true when candidates are two or more and no unique
        owner was found> }.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$RecordId,
        [Parameter(Mandatory = $true)][string]$ConfigPath,
        [Parameter(Mandatory = $true)][string[]]$SourceFiles,
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Keys
    )

    $result = @{ Owner = $null; Candidates = @(); Ambiguous = $false }
    if (-not $RecordId) { return $result }

    $configFull = Resolve-CatalogPath -Path $ConfigPath

    $candidates = New-Object 'System.Collections.Generic.List[string]'
    foreach ($file in $SourceFiles) {
        $entry = $Keys[$file]
        if ($null -eq $entry) { continue }
        if ($entry.Text.IndexOf($RecordId, [System.StringComparison]::Ordinal) -ge 0) {
            [void]$candidates.Add($file)
        }
    }
    $result.Candidates = $candidates.ToArray()

    # The auth JSON owns its own resource id, even when the config also mentions
    # it (for example inside a quota-resource-bindings list).
    foreach ($file in $SourceFiles) {
        $entry = $Keys[$file]
        if ($null -eq $entry) { continue }
        if ($entry.ResourceId -and ($entry.ResourceId -eq $RecordId)) {
            $result.Owner = $file
            return $result
        }
    }

    $configEntry = $Keys[$configFull]
    if ($null -ne $configEntry) {
        $occurrences = [regex]::Matches($configEntry.Text, [regex]::Escape($RecordId))
        if ($occurrences.Count -eq 1) {
            $result.Owner = $configFull
            return $result
        }
    }

    if ($candidates.Count -eq 1) {
        $result.Owner = $candidates[0]
        return $result
    }
    if ($candidates.Count -ge 2) { $result.Ambiguous = $true }

    return $result
}

function Get-CatalogRecordOwner {
    <#
    .SYNOPSIS
        Find the source file that owns a catalog record.
    .DESCRIPTION
        The owner, or $null when no source file owns the record uniquely. See
        Get-CatalogRecordOwnership for the priority rules and for the candidate
        list that distinguishes "not in use" from "ambiguous in use".
    .OUTPUTS
        Absolute path, or $null.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$RecordId,
        [Parameter(Mandatory = $true)][string]$ConfigPath,
        [Parameter(Mandatory = $true)][string[]]$SourceFiles,
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Keys
    )

    $ownership = Get-CatalogRecordOwnership -RecordId $RecordId -ConfigPath $ConfigPath -SourceFiles $SourceFiles -Keys $Keys
    return $ownership.Owner
}

function Test-CatalogServiceRunning {
    <#
    .SYNOPSIS
        True when the named Windows service is currently Running.
    .DESCRIPTION
        A service that is not installed counts as not running. Tests replace
        this function to simulate a running Core service.
    #>
    [CmdletBinding()]
    param([string]$Name = 'LocalCPA')

    $service = Get-Service -Name $Name -ErrorAction SilentlyContinue
    if ($null -eq $service) { return $false }
    return ($service.Status -eq [System.ServiceProcess.ServiceControllerStatus]::Running)
}

function Write-CatalogReport {
    <#
    .SYNOPSIS
        Emit one report line to the host.
    #>
    [CmdletBinding()]
    param([AllowEmptyString()][string]$Message = '')

    Write-Host $Message
}

function Resolve-CatalogContext {
    <#
    .SYNOPSIS
        Resolve the paths and sealed state that both catalog identity tools need.
    .DESCRIPTION
        Runs the config resolution, the ordered precondition checks and the load
        phase shared by ops\catalog-identity-guard.ps1 and
        ops\catalog-seal-repair.ps1. The order is fixed: config file, state and
        auth directory, catalog.json, seal.key, the gate floor ledger, the gate
        anchor beside the config, then the seal key, the source file list and
        index, the catalog state and one seal per source file.

        Nothing is written. A failed precondition is returned as
        { Ok = $false; Message = 'precondition failed: ...' }, and so is any
        error thrown while loading (an empty or corrupt seal.key, an unparsable
        catalog.json, an unreadable source file). Both callers report that
        message and exit 2, so a broken load is never reported as drift or as a
        failed post-write self-check.
    .OUTPUTS
        { Ok = $true; ConfigPath; ConfigDir; StateDir; AuthDir; CatalogPath;
          KeyPath; FloorPath; AnchorPath; Key; SourceFiles; Index; State; Seals }
        or { Ok = $false; Message }.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$ConfigPath,
        [string]$StateDir,
        [string]$AuthDir
    )

    $cfg = Resolve-CatalogPath -Path $ConfigPath
    if (-not [System.IO.File]::Exists($cfg)) {
        return @{ Ok = $false; Message = "precondition failed: config file not found: $cfg" }
    }
    $cfgDir = Split-Path -Parent $cfg

    if ($StateDir) {
        $stateDirPath = Resolve-CatalogPath -Path $StateDir -Base $cfgDir
    }
    else {
        $stateDirPath = Join-Path $cfgDir '.resource-catalog'
    }

    if ($AuthDir) {
        $authDirPath = Resolve-CatalogPath -Path $AuthDir -Base $cfgDir
    }
    else {
        $authDirPath = Resolve-CatalogAuthDir -ConfigPath $cfg
    }

    $catalogPath = Join-Path $stateDirPath 'catalog.json'
    $keyPath = Join-Path $stateDirPath 'seal.key'
    $floorPath = Join-Path $stateDirPath 'gate-floor-v1'
    $anchorPath = Get-CatalogGateAnchorPath -ConfigPath $cfg

    $required = @(
        @{ Label = 'catalog state'; Path = $catalogPath },
        @{ Label = 'seal key'; Path = $keyPath },
        @{ Label = 'gate floor ledger'; Path = $floorPath },
        @{ Label = 'gate anchor'; Path = $anchorPath }
    )
    foreach ($item in $required) {
        if (-not [System.IO.File]::Exists($item.Path)) {
            return @{ Ok = $false; Message = "precondition failed: $($item.Label) missing: $($item.Path)" }
        }
    }

    try {
        $key = Get-CatalogSealKey -StateDir $stateDirPath

        $sourceFiles = @(Get-CatalogSourceFiles -ConfigPath $cfg -AuthDir $authDirPath)
        $sourceFiles = @($sourceFiles | Where-Object { [System.IO.File]::Exists($_) })
        if (-not (Test-Path -LiteralPath $authDirPath -PathType Container)) {
            Write-CatalogReport "note: auth directory not found, only the config file is sealed: $authDirPath"
        }

        $index = Get-CatalogSourceIndex -SourceFiles $sourceFiles
        $state = Read-CatalogState -Path $catalogPath

        $seals = @{}
        foreach ($file in $sourceFiles) {
            $seals[$file] = Get-CatalogFileSeal -Key $key -Path $file
        }
    }
    catch {
        return @{ Ok = $false; Message = ('precondition failed: ' + $_.Exception.Message) }
    }

    return @{
        Ok          = $true
        ConfigPath  = $cfg
        ConfigDir   = $cfgDir
        StateDir    = $stateDirPath
        AuthDir     = $authDirPath
        CatalogPath = $catalogPath
        KeyPath     = $keyPath
        FloorPath   = $floorPath
        AnchorPath  = $anchorPath
        Key         = $key
        SourceFiles = $sourceFiles
        Index       = $index
        State       = $state
        Seals       = $seals
    }
}
