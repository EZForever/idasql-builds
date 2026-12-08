<#
.SYNOPSIS
    Validates a staged IDASQL Windows package before it is uploaded or released.

.DESCRIPTION
    Fails (throws) unless all of the following hold:
      * the cli, plugin, prompts and skills directories exist and are not empty;
      * cli/idasql.exe and plugin/idasql.dll are x86_64 PE files;
      * both binaries embed the expected IDASQL version string;
      * every Release configuration in the generated Visual Studio projects uses
        the dynamically linked CRT (MultiThreadedDLL);
      * both binaries import VCRUNTIME140.dll, which a statically linked CRT build
        never does.

    The import table is parsed directly so the check does not depend on dumpbin
    being discoverable on the build machine.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$ArtifactDir,
    [Parameter(Mandatory = $true)][string]$BuildDir,
    [Parameter(Mandatory = $true)][string]$BinaryVersion
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

# Returns the PE machine id and the list of imported DLL names for one file.
function Read-PeImportTable {
    param([string]$Path)

    $bytes = [System.IO.File]::ReadAllBytes($Path)
    Assert-True ($bytes.Length -gt 0x100) "not a PE file (too small): $Path"
    if ($bytes[0] -ne 0x4D -or $bytes[1] -ne 0x5A) { throw "not an MZ file: $Path" }

    $peOffset = [BitConverter]::ToInt32($bytes, 0x3C)
    Assert-True ($peOffset -gt 0 -and ($peOffset + 24) -lt $bytes.Length) "invalid PE offset in $Path"
    Assert-True ($bytes[$peOffset] -eq 0x50 -and $bytes[$peOffset + 1] -eq 0x45) "missing PE signature: $Path"

    $machine = [BitConverter]::ToUInt16($bytes, $peOffset + 4)
    $sectionCount = [BitConverter]::ToUInt16($bytes, $peOffset + 6)
    $optionalSize = [BitConverter]::ToUInt16($bytes, $peOffset + 20)
    $optionalOffset = $peOffset + 24
    $magic = [BitConverter]::ToUInt16($bytes, $optionalOffset)
    Assert-True ($magic -eq 0x10B -or $magic -eq 0x20B) ("unknown PE optional header magic 0x{0:X} in {1}" -f $magic, $Path)

    # DataDirectory[1] is the import table; it follows the standard fields at
    # offset 96 (PE32) or 112 (PE32+) from the start of the optional header.
    if ($magic -eq 0x20B) {
        $dataDirectoryOffset = $optionalOffset + 112
    }
    else {
        $dataDirectoryOffset = $optionalOffset + 96
    }
    Assert-True (($dataDirectoryOffset + 16) -le $bytes.Length) "truncated optional header in $Path"
    $importRva = [BitConverter]::ToUInt32($bytes, $dataDirectoryOffset + 8)

    $sectionsOffset = $optionalOffset + $optionalSize
    $sections = @()
    for ($i = 0; $i -lt $sectionCount; $i++) {
        $offset = $sectionsOffset + ($i * 40)
        Assert-True (($offset + 40) -le $bytes.Length) "truncated section table in $Path"
        $virtualSize = [BitConverter]::ToUInt32($bytes, $offset + 8)
        $virtualAddress = [BitConverter]::ToUInt32($bytes, $offset + 12)
        $rawSize = [BitConverter]::ToUInt32($bytes, $offset + 16)
        $rawPointer = [BitConverter]::ToUInt32($bytes, $offset + 20)
        $span = $virtualSize
        if ($rawSize -gt $span) { $span = $rawSize }
        $sections += [pscustomobject]@{
            VirtualAddress = $virtualAddress
            Span           = $span
            RawPointer     = $rawPointer
        }
    }

    $script:bytes = $bytes
    $script:sections = $sections
    $script:path = $Path

    function Convert-RvaToFileOffset {
        param([uint32]$Rva)
        foreach ($section in $script:sections) {
            if (($Rva -ge $section.VirtualAddress) -and
                ($Rva -lt ($section.VirtualAddress + $section.Span))) {
                return [int]($section.RawPointer + ($Rva - $section.VirtualAddress))
            }
        }
        throw ("RVA 0x{0:X} is not mapped by any section in {1}" -f $Rva, $script:path)
    }

    function Read-AsciiZ {
        param([int]$Offset)
        $builder = New-Object System.Text.StringBuilder
        for ($i = $Offset; $i -lt $script:bytes.Length; $i++) {
            if ($script:bytes[$i] -eq 0) { break }
            if ($builder.Length -ge 260) { break }
            [void]$builder.Append([char]$script:bytes[$i])
        }
        return $builder.ToString()
    }

    $imports = New-Object System.Collections.Generic.List[string]
    if ($importRva -ne 0) {
        for ($i = 0; $i -lt 4096; $i++) {
            $descriptorOffset = Convert-RvaToFileOffset ([uint32]($importRva + ($i * 20)))
            $nameRva = [BitConverter]::ToUInt32($bytes, $descriptorOffset + 12)
            $firstThunk = [BitConverter]::ToUInt32($bytes, $descriptorOffset + 16)
            if (($nameRva -eq 0) -and ($firstThunk -eq 0)) { break }
            if ($nameRva -eq 0) { continue }
            $imports.Add((Read-AsciiZ (Convert-RvaToFileOffset $nameRva)))
        }
    }

    return [pscustomobject]@{
        Machine = $machine
        Imports = $imports.ToArray()
        Bytes   = $bytes
    }
}

# Every Release configuration of every CMake-generated project must request the
# dynamically linked CRT. A statically linked target records plain MultiThreaded.
#
# FetchContent materializes fetched sources inside the build tree under
# _deps/<name>-src, and some of those sources ship their own checked-in Visual
# Studio projects (zlib's contrib/vstudio keeps zlibstat.vcxproj, zlibvc.vcxproj,
# miniunz, minizip, testzlib and testzlibdll). Those files are not part of this
# build, so they are counted and ignored instead of failing the run.
function Get-ReleaseRuntimeLibraries {
    param([string]$BuildDirectory)

    $allProjects = @(Get-ChildItem -LiteralPath $BuildDirectory -Recurse -Filter '*.vcxproj' -File)
    $projects = New-Object System.Collections.Generic.List[object]
    $vendored = 0
    foreach ($candidate in $allProjects) {
        $relative = ($candidate.FullName.Substring($BuildDirectory.Length)) -replace '^[\\/]+', ''
        $segments = @($relative -split '[\\/]')
        $isVendoredSource = $false
        for ($i = 0; $i -lt ($segments.Count - 1); $i++) {
            if (($segments[$i] -eq '_deps') -and ($segments[$i + 1] -like '*-src')) {
                $isVendoredSource = $true
                break
            }
        }
        if ($isVendoredSource) {
            $vendored++
            continue
        }
        $projects.Add([pscustomobject]@{
            Path     = $relative
            FullName = $candidate.FullName
        })
    }

    Assert-True ($projects.Count -gt 0) "no CMake-generated .vcxproj files found under $BuildDirectory"

    $settings = New-Object System.Collections.Generic.List[object]
    foreach ($project in $projects) {
        $text = Get-Content -Raw -LiteralPath $project.FullName
        $groups = [regex]::Matches(
            $text,
            '<ItemDefinitionGroup\s+Condition="[^"]*Release[^"]*"[^>]*>(?<body>.*?)</ItemDefinitionGroup>',
            [System.Text.RegularExpressions.RegexOptions]::Singleline)
        foreach ($group in $groups) {
            $values = [regex]::Matches($group.Groups['body'].Value, '<RuntimeLibrary>(?<value>[^<]+)</RuntimeLibrary>')
            foreach ($value in $values) {
                $settings.Add([pscustomobject]@{
                    Project = $project.Path
                    Value   = $value.Groups['value'].Value
                })
            }
        }
    }

    $settingsArray = $settings.ToArray()
    return [pscustomobject]@{
        Settings  = $settingsArray
        Generated = $projects.Count
        Vendored  = $vendored
    }
}

$artifact = (Resolve-Path -LiteralPath $ArtifactDir).Path
$build = (Resolve-Path -LiteralPath $BuildDir).Path

$requiredDirectories = @('cli', 'plugin', 'prompts', 'skills')
foreach ($name in $requiredDirectories) {
    $directory = Join-Path $artifact $name
    Assert-True (Test-Path -LiteralPath $directory -PathType Container) "missing package directory: $directory"
    $entries = @(Get-ChildItem -LiteralPath $directory -Force)
    Assert-True ($entries.Count -gt 0) "empty package directory: $directory"
}

$expectedMachine = 0x8664  # IMAGE_FILE_MACHINE_AMD64
$binaries = @('cli/idasql.exe', 'plugin/idasql.dll')
$importsByBinary = @{}
foreach ($relative in $binaries) {
    $path = Join-Path $artifact $relative
    Assert-True (Test-Path -LiteralPath $path -PathType Leaf) "missing binary: $path"
    $pe = Read-PeImportTable -Path $path
    Assert-True ($pe.Machine -eq $expectedMachine) (
        "unexpected PE machine 0x{0:X4} in {1} (expected 0x{2:X4})" -f $pe.Machine, $relative, $expectedMachine)
    $text = [System.Text.Encoding]::ASCII.GetString($pe.Bytes)
    Assert-True ($text.Contains($BinaryVersion)) "version string $BinaryVersion not found in $relative"
    $importsByBinary[$relative] = $pe.Imports
}

if (Test-Path -LiteralPath (Join-Path $artifact 'plugin/ida-plugin.json')) {
    Write-Warning 'plugin/ida-plugin.json is present; this package intentionally ships only idasql.dll'
}

$runtime = Get-ReleaseRuntimeLibraries -BuildDirectory $build
$runtimeSettings = @($runtime.Settings)
Assert-True ($runtimeSettings.Count -gt 0) "no RuntimeLibrary setting found for Release under $build"
$staticSettings = @(
    $runtimeSettings |
        Where-Object { $_.Value -ne 'MultiThreadedDLL' } |
        Sort-Object Project, Value -Unique
)
Assert-True ($staticSettings.Count -eq 0) (
    "the Release configuration still links the CRT statically:`n  " +
    (($staticSettings | ForEach-Object { "$($_.Project): $($_.Value)" }) -join "`n  "))

foreach ($relative in $binaries) {
    $imports = $importsByBinary[$relative]
    $vcRuntime = @($imports | Where-Object { $_ -ieq 'VCRUNTIME140.dll' })
    Assert-True ($vcRuntime.Count -gt 0) (
        "$relative does not import VCRUNTIME140.dll, so it does not use the dynamic CRT. " +
        "Imports: " + ($imports -join ', '))
    $ucrt = @($imports | Where-Object { ($_ -ieq 'ucrtbase.dll') -or ($_ -match '^api-ms-win-crt-') })
    if ($ucrt.Count -eq 0) {
        Write-Warning "$relative imports no UCRT component; check the runtime configuration"
    }
}

$lines = @(
    'IDASQL package validation passed.'
    ''
    "artifact:      $artifact"
    "binaries:      $($binaries -join ', ') (x86_64)"
    "version:       $BinaryVersion"
    "Release CRT:   MultiThreadedDLL ($($runtimeSettings.Count) settings in $($runtime.Generated) generated projects)"
    "ignored:       $($runtime.Vendored) checked-in .vcxproj files inside _deps/*-src"
)
foreach ($relative in $binaries) {
    $runtimeImports = @($importsByBinary[$relative] | Where-Object { $_ -match '^(VCRUNTIME|MSVCP|ucrtbase|api-ms-win-crt-)' })
    $lines += "imports:       ${relative} -> $($runtimeImports -join ', ')"
}
$lines | ForEach-Object { Write-Host $_ }

if ($env:GITHUB_STEP_SUMMARY) {
    $summary = @(
        '### Package validation'
        ''
        '| Check | Result |'
        '|---|---|'
        '| Four directories | pass |'
        '| PE machine x86_64 | pass |'
        "| Version $BinaryVersion in both binaries | pass |"
        "| Release CRT MultiThreadedDLL ($($runtimeSettings.Count) settings in $($runtime.Generated) projects) | pass |"
        '| VCRUNTIME140.dll imported by both binaries | pass |'
    )
    Add-Content -Path $env:GITHUB_STEP_SUMMARY -Value $summary
}
