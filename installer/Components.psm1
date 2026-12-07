<#
    Pinned third-party components (installer\components.json): download into a cache folder and
    verify every file against its SHA-256 before it is used. Shared by tools\release-app.ps1,
    installer\build-installer.ps1 and tools\release.ps1.
#>

Set-StrictMode -Version 3

$script:ManifestPath = Join-Path $PSScriptRoot 'components.json'

function Get-ComponentManifest {
    Get-Content -Raw -Encoding UTF8 $script:ManifestPath | ConvertFrom-Json
}

function Get-Component([Parameter(Mandatory)][string]$Id) {
    $c = @((Get-ComponentManifest).components | Where-Object { $_.id -eq $Id })
    if ($c.Count -ne 1) { throw "Component '$Id' is not in $script:ManifestPath" }
    $c[0]
}

function Get-FileSha256([Parameter(Mandatory)][string]$Path) {
    (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash.ToLowerInvariant()
}

function Test-ComponentFile([string]$Path, $File) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    if ((Get-Item -LiteralPath $Path).Length -ne [long]$File.size) { return $false }
    return (Get-FileSha256 $Path) -eq $File.sha256.ToLowerInvariant()
}

function Invoke-Download([string]$Url, [string]$OutFile) {
    $curl = Join-Path $env:SystemRoot 'System32\curl.exe'
    if (Test-Path $curl) {
        & $curl --fail --silent --show-error --location --retry 3 --retry-delay 5 --output $OutFile $Url
        if ($LASTEXITCODE -ne 0) { throw "curl exited with $LASTEXITCODE" }
    } else {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $saved = $ProgressPreference
        $ProgressPreference = 'SilentlyContinue'
        try { Invoke-WebRequest -UseBasicParsing -Uri $Url -OutFile $OutFile } finally { $ProgressPreference = $saved }
    }
}

<#
.SYNOPSIS
    Makes sure every file of a component is in <CacheDir>\<id>\ with the pinned size and SHA-256.
    Downloads missing or wrong files (from url, then from the optional mirrors). Returns the
    component's cache folder.
#>
function Get-ComponentFiles {
    param(
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][string]$CacheDir
    )
    $component = Get-Component $Id
    $dir = Join-Path $CacheDir $Id
    foreach ($file in $component.files) {
        $target = Join-Path $dir ($file.path -replace '/', '\')
        if (Test-ComponentFile $target $file) { continue }
        New-Item -ItemType Directory -Force (Split-Path -Parent $target) | Out-Null
        $urls = @($file.url)
        if ($file.PSObject.Properties['mirrors']) { $urls += @($file.mirrors) }
        $ok = $false
        foreach ($url in $urls) {
            $partial = "$target.download"
            Write-Host "    downloading $($file.path) from $url"
            try {
                if (Test-Path -LiteralPath $partial) { Remove-Item -Force -LiteralPath $partial }
                Invoke-Download $url $partial
                if (Test-ComponentFile $partial $file) {
                    Move-Item -Force -LiteralPath $partial $target
                    $ok = $true
                    break
                }
                $size = (Get-Item -LiteralPath $partial).Length
                Write-Warning "$($file.path) from $url does not match the pinned file (size $size, sha256 $(Get-FileSha256 $partial))"
            } catch {
                Write-Warning "Download of $($file.path) from $url failed: $_"
            } finally {
                if (Test-Path -LiteralPath $partial) { Remove-Item -Force -LiteralPath $partial }
            }
        }
        if (-not $ok) { throw "Could not get $($file.path) of component '$Id' with SHA-256 $($file.sha256)" }
    }
    return $dir
}

<#
.SYNOPSIS
    Extracts a zip into a folder, which is recreated empty first.
#>
function Expand-Zip {
    param(
        [Parameter(Mandatory)][string]$Zip,
        [Parameter(Mandatory)][string]$Destination
    )
    if (Test-Path -LiteralPath $Destination) { Remove-Item -Recurse -Force -LiteralPath $Destination }
    New-Item -ItemType Directory -Force $Destination | Out-Null
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [System.IO.Compression.ZipFile]::ExtractToDirectory($Zip, $Destination)
}

<#
.SYNOPSIS
    Zips the contents of a folder with forward-slash entry names (portable to every unzip tool).
    With -RootName the entries are put under that top-level folder.
#>
function New-Zip {
    param(
        [Parameter(Mandatory)][string]$SourceDir,
        [Parameter(Mandatory)][string]$Zip,
        [string]$RootName
    )
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    if (Test-Path -LiteralPath $Zip) { Remove-Item -Force -LiteralPath $Zip }
    $source = (Resolve-Path -LiteralPath $SourceDir).ProviderPath.TrimEnd('\')
    $stream = [System.IO.File]::Open($Zip, [System.IO.FileMode]::CreateNew)
    try {
        $archive = New-Object System.IO.Compression.ZipArchive($stream, [System.IO.Compression.ZipArchiveMode]::Create)
        try {
            foreach ($f in (Get-ChildItem -LiteralPath $source -Recurse -File -Force | Sort-Object FullName)) {
                $name = $f.FullName.Substring($source.Length + 1).Replace('\', '/')
                if ($RootName) { $name = "$RootName/$name" }
                $entry = $archive.CreateEntry($name, [System.IO.Compression.CompressionLevel]::Optimal)
                $entry.LastWriteTime = $f.LastWriteTime
                $in = [System.IO.File]::OpenRead($f.FullName)
                try {
                    $out = $entry.Open()
                    try { $in.CopyTo($out) } finally { $out.Dispose() }
                } finally { $in.Dispose() }
            }
        } finally { $archive.Dispose() }
    } finally { $stream.Dispose() }
}

<#
.SYNOPSIS
    List of every file under a folder with size and SHA-256, paths relative with '/'.
#>
function Get-FileInventory([Parameter(Mandatory)][string]$Dir) {
    $root = (Resolve-Path -LiteralPath $Dir).ProviderPath.TrimEnd('\')
    @(Get-ChildItem -LiteralPath $root -Recurse -File -Force | Sort-Object FullName | ForEach-Object {
        [ordered]@{
            path   = $_.FullName.Substring($root.Length + 1).Replace('\', '/')
            size   = $_.Length
            sha256 = Get-FileSha256 $_.FullName
        }
    })
}

Export-ModuleMember -Function Get-ComponentManifest, Get-Component, Get-ComponentFiles, Get-FileSha256, Expand-Zip, New-Zip, Get-FileInventory
