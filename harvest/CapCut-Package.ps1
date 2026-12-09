<#
.SYNOPSIS
    Compact the harvested CapCut effects + tools into short-named archives and
    build an index an AI agent can search.

.DESCRIPTION
    After CapCut-Harvest.ps1 has pulled the packs, every effect sits on disk
    twice -- the signed pack.zip AND its unpacked copy -- wrapped in macOS
    noise (__MACOSX, .DS_Store, ._*). This script fixes both problems:

      PRUNE   strip the junk (__MACOSX, .DS_Store, Thumbs.db, ._*, *_tmp),
              then delete empty directories.

      PACK    re-zip every effect with .NET Optimal compression into

                  packed/<kind>/<slug>.zip

              where <slug> is a short, lowercase, hyphenated ASCII name taken
              from the effect name -- "Straight shoulders" -> straight-shoulders.
              Names that fold to nothing (CJK-only, symbols) fall back to
              e-<last8ofID>; the real name still lives in the index. Collisions
              get a numeric suffix.

      INDEX   write packed/_index.json, per-kind packed/index-<kind>.tsv, and a
              greppable packed/_INDEX.md. An agent finds effects by reading the
              index (names, kinds, VIP flags, ids) instead of guessing filenames.

      DROP    with -ReplaceOriginals, remove the bulky source tree once every
              archive verifies. That is where the space comes back: raw effects/
              holds both copies, packed/ holds one.

.EXAMPLE
    .\CapCut-Package.ps1 -DryRun
.EXAMPLE
    .\CapCut-Package.ps1 -Source Effects
.EXAMPLE
    .\CapCut-Package.ps1 -Source All -ReplaceOriginals
#>

[CmdletBinding()]
param(
    [ValidateSet('Effects', 'Cache', 'All')]
    [string]$Source = 'Effects',
    [string]$Root,
    [switch]$DryRun,
    [switch]$ReplaceOriginals,
    [switch]$NoIndex,
    [int]$MinZipBytes = 1
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $Root) { $Root = Split-Path -Parent $ScriptDir }
$Root = [System.IO.Path]::GetFullPath($Root)

$EffectsDir = Join-Path $Root 'effects'
$CacheDir   = Join-Path $Root 'cache-mirror'
$PackDir    = Join-Path $Root 'packed'

# --------------------------------------------------------------------------
# helpers
# --------------------------------------------------------------------------

function Get-Slug {
    <#
        Short, ASCII, filesystem-safe, agent-greppable name from a display name.
        Diacritics are folded, everything else collapses to hyphens.
    #>
    param([string]$Name, [string]$Id, [int]$Max = 40)
    $n = ''
    if (-not [string]::IsNullOrWhiteSpace($Name)) {
        $decomposed = $Name.Normalize([System.Text.NormalizationForm]::FormD)
        $sb = New-Object System.Text.StringBuilder
        foreach ($ch in $decomposed.ToCharArray()) {
            $cat = [System.Globalization.CharUnicodeInfo]::GetUnicodeCategory($ch)
            if ($cat -ne [System.Globalization.UnicodeCategory]::NonSpacingMark) {
                [void]$sb.Append($ch)
            }
        }
        $n = $sb.ToString().ToLowerInvariant()
        $n = [regex]::Replace($n, '[^a-z0-9]+', '-').Trim('-')
    }
    if ($n.Length -gt $Max) { $n = $n.Substring(0, $Max).Trim('-') }
    if ([string]::IsNullOrWhiteSpace($n)) {
        $tail = if ($Id -and $Id.Length -ge 4) { $Id.Substring($Id.Length - 8) } else { 'x' }
        $n = "e-$tail"
    }
    return $n
}

function Get-UniqueSlug {
    param([string]$Base, [hashtable]$Used)
    $slug = $Base
    if ($Used.ContainsKey($slug)) {
        $i = 2
        while ($Used.ContainsKey("$Base-$i")) { $i++ }
        $slug = "$Base-$i"
    }
    $Used[$slug] = $true
    return $slug
}

function Remove-Junk {
    <# Strip archive detritus from a tree. Returns count removed. #>
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return 0 }
    $junk = Get-ChildItem -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue |
        Where-Object {
            $_.Name -eq '__MACOSX' -or $_.Name -eq '.DS_Store' -or
            $_.Name -eq 'Thumbs.db' -or $_.Name -eq 'desktop.ini' -or
            $_.Name -like '._*' -or $_.Name -like '*_tmp'
        }
    $n = 0
    foreach ($j in $junk) {
        if ($DryRun) { $n++; continue }
        Remove-Item -LiteralPath $j.FullName -Recurse -Force -ErrorAction SilentlyContinue
        $n++
    }
    # collapse directories the junk left empty
    if (-not $DryRun) {
        for ($pass = 0; $pass -lt 8; $pass++) {
            $empties = @(Get-ChildItem -LiteralPath $Path -Recurse -Directory -Force -ErrorAction SilentlyContinue |
                Where-Object { -not (Get-ChildItem -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue) })
            if ($empties.Count -eq 0) { break }
            foreach ($e in $empties) { Remove-Item -LiteralPath $e.FullName -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }
    return $n
}

function Test-HasFiles {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return $false }
    return [bool](Get-ChildItem -LiteralPath $Path -Recurse -File -Force -ErrorAction SilentlyContinue | Select-Object -First 1)
}

function New-Zip {
    <# Create one archive from a directory. Returns bytes written, or 0. #>
    param([string]$SourceDir, [string]$ZipPath)
    if (Test-Path -LiteralPath $ZipPath) {
        if ($DryRun) { return (Get-Item -LiteralPath $ZipPath).Length }
        Remove-Item -LiteralPath $ZipPath -Force -ErrorAction SilentlyContinue
    }
    if ($DryRun) { return 1 }
    $parent = Split-Path -Parent $ZipPath
    New-Item -ItemType Directory -Force -Path $parent | Out-Null
    try {
        [System.IO.Compression.ZipFile]::CreateFromDirectory(
            $SourceDir, $ZipPath,
            [System.IO.Compression.CompressionLevel]::Optimal, $false)
    } catch {
        return 0
    }
    if (-not (Test-Path -LiteralPath $ZipPath)) { return 0 }
    return (Get-Item -LiteralPath $ZipPath).Length
}

# --------------------------------------------------------------------------
# collectors
# --------------------------------------------------------------------------

$script:Index = New-Object System.Collections.Generic.List[object]

function Add-PackFromEffect {
    <# effects/<panel>/<category>/<name>__<id>/ -> packed/<kind>/<slug>.zip #>
    param([string]$EffectDir, [hashtable]$Used)
    $metaPath = Join-Path $EffectDir 'meta.json'
    $meta = $null
    if (Test-Path -LiteralPath $metaPath) {
        try { $meta = Get-Content -LiteralPath $metaPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }
    }
    $id   = if ($meta) { "$($meta.id)" } else { '' }
    $name = if ($meta) { "$($meta.name)" } else { '' }
    $kind = if ($meta -and $meta.kind) { "$($meta.kind)" } else { 'material' }
    $panel   = if ($meta) { "$($meta.panel)" } else { '' }
    $catName = if ($meta) { "$($meta.category_name)" } else { '' }
    $isVip   = if ($meta) { "$($meta.is_vip)" } else { '' }

    $skillKind = [regex]::Replace($kind.ToLowerInvariant(), '[^a-z0-9]+', '-').Trim('-')
    if (-not $skillKind) { $skillKind = 'material' }

    $slug = Get-UniqueSlug -Base (Get-Slug -Name $name -Id $id) -Used $Used
    $zipPath = Join-Path (Join-Path $PackDir $skillKind) "$slug.zip"

    $extractDir = Join-Path $EffectDir 'pack'
    $rawZip = Join-Path $EffectDir 'pack.zip'

    $bytes = 0
    $from = ''
    if (Test-HasFiles $extractDir) {
        $bytes = New-Zip -SourceDir $extractDir -ZipPath $zipPath
        $from = 'unpacked'
    } elseif (Test-Path -LiteralPath $rawZip) {
        if ($DryRun) { $bytes = (Get-Item -LiteralPath $rawZip).Length }
        else {
            New-Item -ItemType Directory -Force -Path (Split-Path -Parent $zipPath) | Out-Null
            Copy-Item -LiteralPath $rawZip -Destination $zipPath -Force
            $bytes = (Get-Item -LiteralPath $zipPath).Length
        }
        $from = 'zip'
    } else {
        return $null
    }
    if ($bytes -lt $MinZipBytes) { return $null }

    $cover = Join-Path $EffectDir 'cover.jpg'
    $coverName = ''
    if (Test-Path -LiteralPath $cover) {
        $coverName = "$slug.jpg"
        if (-not $DryRun) {
            Copy-Item -LiteralPath $cover -Destination (Join-Path (Join-Path $PackDir $skillKind) $coverName) -Force -ErrorAction SilentlyContinue
        }
    }

    $rel = "packed/$skillKind/$slug.zip"
    [pscustomobject]@{
        slug    = $slug
        name    = $name
        kind    = $skillKind
        panel   = $panel
        category = $catName
        is_vip  = $isVip
        id      = $id
        file    = $rel
        cover   = $coverName
        bytes   = $bytes
        source  = $from
        origin  = $EffectDir.Substring($Root.Length).TrimStart('\')
    }
}

function Add-PackFromFolder {
    <# an unnamed bundle (cache-mirror id dir, Resources bundle) -> packed/<group>/<slug>.zip #>
    param([string]$Folder, [string]$Group, [string]$Label, [hashtable]$Used)
    if (-not (Test-HasFiles $Folder)) { return $null }
    $baseName = if ($Label) { $Label } else { Split-Path -Leaf $Folder }
    $slug = Get-UniqueSlug -Base (Get-Slug -Name $baseName -Id $baseName) -Used $Used
    $zipPath = Join-Path (Join-Path $PackDir $Group) "$slug.zip"
    $bytes = New-Zip -SourceDir $Folder -ZipPath $zipPath
    if ($bytes -lt $MinZipBytes) { return $null }
    [pscustomobject]@{
        slug    = $slug
        name    = $baseName
        kind    = $Group
        panel   = ''
        category = ''
        is_vip  = ''
        id      = ''
        file    = "packed/$Group/$slug.zip"
        cover   = ''
        bytes   = $bytes
        source  = 'unpacked'
        origin  = $Folder.Substring($Root.Length).TrimStart('\')
    }
}

# --------------------------------------------------------------------------
# index output
# --------------------------------------------------------------------------

function Export-Index {
    param([string]$Dest)
    $rows = $script:Index
    # NOTE: `@($genericList).Count` throws "Argument types do not match" on
    # PowerShell 5.1. A List<T> exposes .Count directly -- use that.
    if ($rows.Count -eq 0) { return }
    ConvertTo-Json -InputObject $rows -Depth 5 | Set-Content -LiteralPath (Join-Path $Dest '_index.json') -Encoding UTF8

    foreach ($g in ($rows | Group-Object kind)) {
        $tsv = Join-Path $Dest ("index-{0}.tsv" -f $g.Name)
        $lines = New-Object System.Collections.Generic.List[string]
        $lines.Add("slug`tname`tpanel`tcategory`tvip`tid`tfile`tbytes")
        foreach ($r in ($g.Group | Sort-Object slug)) {
            $lines.Add(("{0}`t{1}`t{2}`t{3}`t{4}`t{5}`t{6}`t{7}" -f `
                $r.slug, $r.name, $r.panel, $r.category, $r.is_vip, $r.id, $r.file, $r.bytes))
        }
        $lines | Set-Content -LiteralPath $tsv -Encoding UTF8
    }

    $md = New-Object System.Collections.Generic.List[string]
    $md.Add('# CapCut effect index')
    $md.Add('')
    $md.Add(('packed archives: {0}   total: {1:N2} GB   index built: {2}' -f `
        $rows.Count, (($rows | Measure-Object -Property bytes -Sum).Sum / 1GB), (Get-Date -Format 'yyyy-MM-dd HH:mm')))
    $md.Add('')
    $md.Add('Find by kind: packed/index-<kind>.tsv (tab-separated), or grep this file.')
    $md.Add('')
    foreach ($g in ($rows | Group-Object kind | Sort-Object Count -Descending)) {
        $vip = @($g.Group | Where-Object { $_.is_vip -eq 'True' }).Count
        $md.Add(("## {0}  ({1} packs, {2} VIP)" -f $g.Name, $g.Count, $vip))
        $md.Add('')
        foreach ($r in ($g.Group | Sort-Object slug)) {
            $flag = if ($r.is_vip -eq 'True') { ' [VIP]' } else { '' }
            $md.Add(('- **{0}** - {1}{2}' -f $r.slug, $r.name, $flag))
        }
        $md.Add('')
    }
    $md | Set-Content -LiteralPath (Join-Path $Dest '_INDEX.md') -Encoding UTF8
}

# --------------------------------------------------------------------------
# entry
# --------------------------------------------------------------------------

Write-Host ''
Write-Host 'CapCut package' -ForegroundColor Cyan
Write-Host '==============' -ForegroundColor Cyan
Write-Host ("  root : {0}" -f $Root) -ForegroundColor DarkGray
if ($DryRun) { Write-Host '  DRY RUN - nothing is written or deleted' -ForegroundColor Yellow }

if (-not (Test-Path -LiteralPath $PackDir) -and -not $DryRun) {
    New-Item -ItemType Directory -Force -Path $PackDir | Out-Null
}

$beforeBytes = 0
foreach ($d in @($EffectsDir, $CacheDir)) {
    if (Test-Path -LiteralPath $d) {
        $beforeBytes += (Get-ChildItem -LiteralPath $d -Recurse -File -Force -EA SilentlyContinue | Measure-Object Length -Sum).Sum
    }
}

# ---- pass 1: prune -------------------------------------------------------
Write-Host ''
Write-Host 'Pass 1: prune archive junk' -ForegroundColor Cyan
$junkTotal = 0
if ($Source -eq 'Effects' -or $Source -eq 'All') { $junkTotal += (Remove-Junk -Path $EffectsDir) }
if ($Source -eq 'Cache'   -or $Source -eq 'All') { $junkTotal += (Remove-Junk -Path $CacheDir) }
Write-Host ("  removed {0} junk entries" -f $junkTotal) -ForegroundColor Green

# ---- pass 2: pack --------------------------------------------------------
Write-Host ''
Write-Host 'Pass 2: repack with short names' -ForegroundColor Cyan
$used = @{}
$packed = 0
$failed = 0

if ($Source -eq 'Effects' -or $Source -eq 'All') {
    if (Test-Path -LiteralPath $EffectsDir) {
        $effectDirs = @(Get-ChildItem -LiteralPath $EffectsDir -Recurse -Directory -EA SilentlyContinue |
            Where-Object { $_.Name -match '__' -and (Test-Path -LiteralPath (Join-Path $_.FullName 'meta.json')) })
        Write-Host ("  {0} effects to pack" -f $effectDirs.Count) -ForegroundColor DarkGray
        foreach ($d in $effectDirs) {
            $p = Add-PackFromEffect -EffectDir $d.FullName -Used $used
            if ($p) { $script:Index.Add($p); $packed++ }
            else { $failed++ }
            if (($packed % 500) -eq 0 -and $packed -gt 0) {
                Write-Host ("    ... {0} packed" -f $packed) -ForegroundColor DarkGray
            }
        }
    }
}

if ($Source -eq 'Cache' -or $Source -eq 'All') {
    $cacheEffect = Join-Path $CacheDir 'effect'
    if (Test-Path -LiteralPath $cacheEffect) {
        foreach ($d in (Get-ChildItem -LiteralPath $cacheEffect -Directory -EA SilentlyContinue)) {
            $inner = Get-ChildItem -LiteralPath $d.FullName -Directory -EA SilentlyContinue | Select-Object -First 1
            $src = if ($inner) { $inner.FullName } else { $d.FullName }
            $p = Add-PackFromFolder -Folder $src -Group 'cache' -Label ("cache-{0}" -f $d.Name) -Used $used
            if ($p) { $script:Index.Add($p); $packed++ }
        }
    }
    $tools = Join-Path $CacheDir 'Resources'
    if (Test-Path -LiteralPath $tools) {
        foreach ($d in (Get-ChildItem -LiteralPath $tools -Directory -EA SilentlyContinue)) {
            $p = Add-PackFromFolder -Folder $d.FullName -Group 'tools' -Label $d.Name -Used $used
            if ($p) { $script:Index.Add($p); $packed++ }
        }
    }
}
Write-Host ("  packed {0} archives, {1} skipped" -f $packed, $failed) -ForegroundColor Green

# ---- pass 3: index -------------------------------------------------------
if (-not $NoIndex -and -not $DryRun -and $script:Index.Count -gt 0) {
    Write-Host ''
    Write-Host 'Pass 3: index for agents' -ForegroundColor Cyan
    Export-Index -Dest $PackDir
    Write-Host ("  _index.json / _INDEX.md / index-<kind>.tsv  ({0} entries)" -f $script:Index.Count) -ForegroundColor Green
}

# ---- pass 4: reclaim -----------------------------------------------------
if ($ReplaceOriginals -and -not $DryRun) {
    Write-Host ''
    Write-Host 'Pass 4: drop the bulky sources' -ForegroundColor Cyan

    # Fail closed: never delete a source tree unless every pack made it out.
    $zipCount = @(Get-ChildItem -LiteralPath $PackDir -Recurse -File -Filter '*.zip' -ErrorAction SilentlyContinue).Count
    $expect = $script:Index.Count
    if ($failed -gt 0 -or $zipCount -ne $expect) {
        Write-Host ("  HOLDING - {0} indexed, {1} zips on disk, {2} sources skipped" -f $expect, $zipCount, $failed) -ForegroundColor Yellow
        Write-Host '  nothing deleted. Re-run to retry the skipped packs.' -ForegroundColor Yellow
    } else {
        if ($Source -eq 'Effects' -or $Source -eq 'All') {
            if (Test-Path -LiteralPath $EffectsDir) {
                Remove-Item -LiteralPath $EffectsDir -Recurse -Force -ErrorAction SilentlyContinue
                Write-Host '  removed effects/' -ForegroundColor Green
            }
        }
        if ($Source -eq 'Cache' -or $Source -eq 'All') {
            $cacheEffect = Join-Path $CacheDir 'effect'
            if (Test-Path -LiteralPath $cacheEffect) {
                Remove-Item -LiteralPath $cacheEffect -Recurse -Force -ErrorAction SilentlyContinue
                Write-Host '  removed cache-mirror/effect/' -ForegroundColor Green
            }
        }
    }
}

# ---- summary -------------------------------------------------------------
$afterBytes = 0
if (Test-Path -LiteralPath $PackDir) {
    $afterBytes = (Get-ChildItem -LiteralPath $PackDir -Recurse -File -Force -EA SilentlyContinue | Measure-Object Length -Sum).Sum
}
Write-Host ''
Write-Host 'Result' -ForegroundColor Cyan
Write-Host ("  sources before : {0:N2} GB" -f ($beforeBytes / 1GB))
Write-Host ("  packed/        : {0:N2} GB  ({1} archives)" -f ($afterBytes / 1GB), $script:Index.Count)
if ($ReplaceOriginals -and -not $DryRun) {
    Write-Host ("  reclaimed      : {0:N2} GB" -f (($beforeBytes - $afterBytes) / 1GB)) -ForegroundColor Green
}
Write-Host ''
