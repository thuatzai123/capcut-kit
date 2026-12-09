<#
.SYNOPSIS
    CapCut Pro unlock capture -> full material catalogue, all effect packs,
    normal AND VIP, moved into this folder.

.DESCRIPTION
    Three sources, one output tree:

      Cache     mirror every effect pack CapCut has already unpacked locally
                (User Data\Cache\effect, Resources, AETemplate, ...) -- instant,
                no network, no dependencies.

      RpDb      parse the Resource-SDK HTTP cache (ressdk_db\*\rp.db + -wal)
                for every material response CapCut has ever fetched, and read the
                full catalogue: name, id, VIP flag, signed item_urls.

      Captures  the same catalogue, taken from unlock\capcut_unlock.py dumps
                (captures\*.json) when running through the MITM unlock.

    With -Download it pulls every catalogue record's signed pack URL (VIP
    records included once the unlock has been on) plus its cover, unpacks the
    pack, and writes a meta.json beside it.

    Output (under -Dest, default = this folder):
        cache-mirror\<bundle>\...                  unpacked packs, straight from disk
        effects\<panel>\<category>\<name>__<id>\   harvested packs + meta.json
            pack.zip / pack\...                    raw archive and its contents
            cover.jpg
        captures\                                  raw API dumps (from the unlock)
        _catalog.json                              merged record list
        _manifest.json / _manifest.csv             flat index of everything

.EXAMPLE
    .\CapCut-Harvest.ps1 -Source Cache
.EXAMPLE
    .\CapCut-Harvest.ps1 -Source All -Download
.EXAMPLE
    .\CapCut-Harvest.ps1 -SelfTest
#>

[CmdletBinding()]
param(
    [string]$CapCutData,
    [string]$Dest,
    [ValidateSet('All', 'Cache', 'RpDb', 'Captures')]
    [string]$Source = 'All',
    [string]$CaptureDir,
    [switch]$Download,
    [switch]$FromCatalog,
    [int]$MaxDownload = 0,
    [switch]$SelfTest,
    [switch]$CatalogOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = `
    [Net.SecurityProtocolType]::Tls12 -bor [Net.SecurityProtocolType]::Tls11

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$Root      = Split-Path -Parent $ScriptDir

if (-not $Dest) { $Dest = $Root }
if (-not $CaptureDir) { $CaptureDir = Join-Path $Dest 'captures' }
$Dest = [System.IO.Path]::GetFullPath($Dest)

# --------------------------------------------------------------------------
# small helpers
# --------------------------------------------------------------------------

function Get-Prop {
    param($Obj, [string]$Name)
    if ($null -eq $Obj) { return $null }
    if ($Obj -is [System.Collections.IDictionary]) {
        if ($Obj.Contains($Name)) { return $Obj[$Name] }
        return $null
    }
    $p = $Obj.PSObject.Properties[$Name]
    if ($null -ne $p) { return $p.Value }
    return $null
}

function Get-FirstProp {
    param($Obj, [string[]]$Names)
    foreach ($n in $Names) {
        $v = Get-Prop $Obj $n
        if ($null -ne $v -and "$v" -ne '') { return $v }
    }
    return $null
}

function Get-FirstHttpUrl {
    param($Node, [int]$Depth = 0)
    if ($null -eq $Node -or $Depth -gt 32) { return $null }
    if ($Node -is [string]) {
        if ($Node.StartsWith('https://') -or $Node.StartsWith('http://')) { return $Node }
        return $null
    }
    if ($Node -is [System.Collections.IDictionary]) {
        foreach ($v in $Node.Values) { $u = Get-FirstHttpUrl $v ($Depth + 1); if ($u) { return $u } }
        return $null
    }
    if ($Node -is [System.Management.Automation.PSCustomObject]) {
        foreach ($p in $Node.PSObject.Properties) { $u = Get-FirstHttpUrl $p.Value ($Depth + 1); if ($u) { return $u } }
        return $null
    }
    if ($Node -is [System.Array]) {
        foreach ($v in $Node) { $u = Get-FirstHttpUrl $v ($Depth + 1); if ($u) { return $u } }
        return $null
    }
    return $null
}

function Get-AllHttpUrls {
    param($Node, [int]$Depth = 0)
    $out = New-Object System.Collections.Generic.List[string]
    if ($null -eq $Node -or $Depth -gt 32) { return $out }
    if ($Node -is [string]) {
        if ($Node.StartsWith('https://') -or $Node.StartsWith('http://')) { $out.Add($Node) }
        return $out
    }
    if ($Node -is [System.Management.Automation.PSCustomObject]) {
        foreach ($p in $Node.PSObject.Properties) { foreach ($u in (Get-AllHttpUrls $p.Value ($Depth + 1))) { $out.Add($u) } }
    } elseif ($Node -is [System.Collections.IDictionary]) {
        foreach ($v in $Node.Values) { foreach ($u in (Get-AllHttpUrls $v ($Depth + 1))) { $out.Add($u) } }
    } elseif ($Node -is [System.Array]) {
        foreach ($v in $Node) { foreach ($u in (Get-AllHttpUrls $v ($Depth + 1))) { $out.Add($u) } }
    }
    return $out
}

function Get-SafeName {
    param([string]$Name, [int]$Max = 60)
    if ([string]::IsNullOrWhiteSpace($Name)) { return 'unnamed' }
    $clean = [regex]::Replace($Name, '[\\/:*?"<>|\r\n\t]+', '_').Trim(' ', '.')
    $clean = [regex]::Replace($clean, '\s+', '_')
    if ($clean.Length -gt $Max) { $clean = $clean.Substring(0, $Max) }
    if ([string]::IsNullOrWhiteSpace($clean)) { return 'unnamed' }
    return $clean
}

# effect_type -> kind, from observed Desktop mget records
$script:EffectTypeKinds = @{
    1 = 'text-effect'; 2 = 'sticker'; 5 = 'stock-video'; 7 = 'effect';
    8 = 'body-effect'; 9 = 'image'; 10 = 'font'; 12 = 'filter'; 13 = 'animation';
    18 = 'text-animation'; 19 = 'transition'; 26 = 'audio-effect';
    35 = 'animation'; 48 = 'caption-template'; 97 = 'mask'
}
$script:PanelKinds = @{
    'effects2' = 'effect'; 'transitions' = 'transition'; 'filter' = 'filter';
    'face-prop' = 'body-effect'; 'subtitle-templates' = 'caption-template';
    'default' = 'material'
}

function Get-EffectKind {
    param($Node, $Attr, [string]$Panel)
    foreach ($branch in @('filter', 'subtitle_template', 'sticker', 'font', 'text_animation', 'word_art', 'audio_effect')) {
        if ($null -ne (Get-Prop $Node $branch)) { return $branch.Replace('_', '-') }
    }
    if ($null -ne (Get-Prop $Node 'animation')) { return 'animation' }
    $et = Get-FirstProp $Attr @('effect_type')
    if ($null -ne $et) {
        $n = 0
        if ([int]::TryParse("$et", [ref]$n) -and $script:EffectTypeKinds.ContainsKey($n)) {
            return $script:EffectTypeKinds[$n]
        }
    }
    if ($script:PanelKinds.ContainsKey($Panel)) { return $script:PanelKinds[$Panel] }
    return 'material'
}

# --------------------------------------------------------------------------
# the record extractor -- mirrors the SDK's _resource_records walk
# --------------------------------------------------------------------------

function New-EffectRow {
    param($Node, $Attr, [hashtable]$Ctx)
    $id    = Get-FirstProp $Attr @('id', 'resource_id', 'effect_id')
    $name  = [string](Get-FirstProp $Attr @('title', 'name', 'title_text'))
    $extra = Get-FirstProp $Attr @('extra')

    $isVip = $null
    if ($extra -is [string] -and $extra.TrimStart().StartsWith('{')) {
        try { $isVip = (Get-Prop ($extra | ConvertFrom-Json) 'is_vip') } catch { }
    } elseif ($extra -is [System.Management.Automation.PSCustomObject]) {
        $isVip = Get-Prop $extra 'is_vip'
    }
    if ($null -eq $isVip) {
        $isVip = Get-FirstProp $Node @('is_vip')
        if ($null -eq $isVip) { $isVip = Get-FirstProp $Attr @('is_vip') }
    }

    $cover = [string](Get-FirstProp $Attr @('cover_url', 'icon_url', 'cover_url_v2'))
    $itemUrls = @(Get-AllHttpUrls (Get-FirstProp $Attr @('item_urls')))
    if ($itemUrls.Count -eq 0) { $itemUrls = @(Get-AllHttpUrls $Attr) }

    $dl = $null
    $di = Get-FirstProp $Attr @('download_info')
    if ($di) { $dl = Get-FirstProp $di @('url') }
    if (-not $dl) { $dl = Get-FirstProp $Attr @('download_url', 'file_url', 'resource_url', 'zip_url') }
    if (-not $dl -and $itemUrls.Count -gt 0) { $dl = $itemUrls[0] }

    [pscustomobject]@{
        id            = [string]$id
        resource_id   = [string](Get-FirstProp $Attr @('resource_id'))
        effect_id     = [string](Get-FirstProp $Attr @('effect_id'))
        name          = $name
        panel         = $Ctx.panel
        category_key  = $Ctx.category_key
        category_name = $Ctx.category_name
        kind          = (Get-EffectKind $Node $Attr $Ctx.panel)
        is_vip        = $isVip
        cover_url     = $cover
        download_url  = [string]$dl
        item_urls     = $itemUrls
        source        = $Ctx.source
    }
}

function Add-EffectRows {
    param($Node, [hashtable]$Ctx, $Sink, [int]$Depth = 0)
    if ($null -eq $Node -or $Depth -gt 64) { return }

    if ($Node -is [System.Management.Automation.PSCustomObject]) {
        $attr = Get-Prop $Node 'common_attr'
        if ($null -ne $attr) {
            $id = Get-FirstProp $attr @('id', 'resource_id', 'effect_id')
            if ($null -ne $id -and "$id" -ne '') {
                $Sink.Add((New-EffectRow -Node $Node -Attr $attr -Ctx $Ctx))
                return
            }
        }
        foreach ($p in $Node.PSObject.Properties) {
            Add-EffectRows -Node $p.Value -Ctx $Ctx -Sink $Sink -Depth ($Depth + 1)
        }
        return
    }
    if ($Node -is [System.Collections.IDictionary]) {
        foreach ($v in $Node.Values) { Add-EffectRows -Node $v -Ctx $Ctx -Sink $Sink -Depth ($Depth + 1) }
        return
    }
    if ($Node -is [System.Array]) {
        foreach ($v in $Node) { Add-EffectRows -Node $v -Ctx $Ctx -Sink $Sink -Depth ($Depth + 1) }
        return
    }
}

function Get-EffectRowsFromJson {
    param([string]$Json, [hashtable]$Ctx)
    $rows = New-Object System.Collections.Generic.List[object]
    if ([string]::IsNullOrWhiteSpace($Json)) { return $rows }
    if ($Json.IndexOf('"common_attr"') -lt 0 -and $Json.IndexOf('common_attr') -lt 0) { return $rows }
    try { $node = ConvertFrom-Json -InputObject $Json } catch { return $rows }
    Add-EffectRows -Node $node -Ctx $Ctx -Sink $rows
    return $rows
}

# categories from a panel-info response: id -> display name
function Get-CategoryMap {
    param($Node, $Map, [int]$Depth = 0)
    if ($null -eq $Node -or $Depth -gt 32) { return }
    if ($Node -is [System.Management.Automation.PSCustomObject]) {
        $cid = Get-Prop $Node 'category_id'
        $cname = Get-Prop $Node 'category_name'
        if ($null -ne $cid -and $null -ne $cname) { $Map["$cid"] = "$cname" }
        foreach ($p in $Node.PSObject.Properties) { Get-CategoryMap $p.Value $Map ($Depth + 1) }
    } elseif ($Node -is [System.Array]) {
        foreach ($v in $Node) { Get-CategoryMap $v $Map ($Depth + 1) }
    }
}

# --------------------------------------------------------------------------
# source: local cache mirror
# --------------------------------------------------------------------------

function Export-CacheMirror {
    param([string]$Data, [string]$Dest)
    $bundles = [ordered]@{
        'effect'            = 'Cache\effect'
        'AETemplate'        = 'Cache\AETemplate'
        'aiFiltrer'         = 'Cache\aiFiltrer'
        'artistEffect'      = 'Cache\artistEffect'
        'music'             = 'Cache\music'
        'image'             = 'Cache\image'
        'Resources'         = 'Resources'
        'Presets'           = 'Presets'
    }
    $totalFiles = 0
    $totalPacks = 0
    foreach ($name in $bundles.Keys) {
        $src = Join-Path $Data $bundles[$name]
        if (-not (Test-Path -LiteralPath $src)) { continue }
        $dst = Join-Path $Dest (Join-Path 'cache-mirror' $name)
        New-Item -ItemType Directory -Force -Path $dst | Out-Null

        foreach ($child in (Get-ChildItem -LiteralPath $src -ErrorAction SilentlyContinue)) {
            if ($child.Name -like '*_tmp') { continue }        # half-downloaded
            $target = Join-Path $dst $child.Name
            if ($child.PSIsContainer) {
                # robocopy so the nested *_tmp working dirs never come across
                & robocopy.exe $child.FullName $target /E /XD '*_tmp' `
                    /NFL /NDL /NJH /NJS /NP /R:0 /W:0 | Out-Null
                $totalPacks++
            } else {
                Copy-Item -LiteralPath $child.FullName -Destination $target -Force -ErrorAction SilentlyContinue
            }
        }
        # purge any *_tmp left behind by an earlier copy
        Get-ChildItem -LiteralPath $dst -Recurse -Directory -Filter '*_tmp' -ErrorAction SilentlyContinue |
            Remove-Item -Recurse -Force -ErrorAction SilentlyContinue

        $n = (Get-ChildItem -LiteralPath $dst -Recurse -File -ErrorAction SilentlyContinue | Measure-Object).Count
        $totalFiles += $n
        Write-Host ("  cache-mirror\{0,-16} {1,6} files" -f $name, $n) -ForegroundColor DarkGray
    }
    Write-Host ("  cache-mirror: {0} bundles, {1} files" -f $totalPacks, $totalFiles) -ForegroundColor Green
}

# --------------------------------------------------------------------------
# source: rp.db (offline catalogue) and captures
# --------------------------------------------------------------------------

function Get-RpDbFiles {
    param([string]$Data)
    $root = Join-Path $Data 'Cache\ressdk_db'
    if (-not (Test-Path -LiteralPath $root)) { return @() }
    @(Get-ChildItem -LiteralPath $root -Recurse -Filter 'rp.db' -ErrorAction SilentlyContinue |
        Where-Object { $_.Length -gt 0 })
}

function Get-ColumnUrl {
    param($Columns)
    foreach ($c in $Columns) {
        if ($c -is [string] -and ($c.Contains('capcutapi.com') -or $c.Contains('/artist/') -or $c.Contains('/effect/'))) {
            return $c
        }
    }
    return $null
}

function Get-PanelFromUrl {
    param([string]$Url)
    if (-not $Url) { return '' }
    $m = [regex]::Match($Url, 'panel=([A-Za-z0-9_-]+)')
    if ($m.Success) { return $m.Groups[1].Value }
    if ($Url -match 'effects2') { return 'effects2' }
    if ($Url -match 'transitions') { return 'transitions' }
    if ($Url -match 'filter') { return 'filter' }
    if ($Url -match 'face-prop') { return 'face-prop' }
    if ($Url -match 'subtitle') { return 'subtitle-templates' }
    return ''
}

function Export-CatalogFromRpDb {
    param([string]$Data, $CategoryMap, $Sink)
    $dbs = @(Get-RpDbFiles -Data $Data)
    if ($dbs.Count -eq 0) { Write-Host '  rp.db: none found' -ForegroundColor DarkYellow; return }
    foreach ($db in $dbs) {
        Write-Host ("  rp.db: {0} ({1:N1} MB)" -f $db.Directory.Name, ($db.Length / 1MB)) -ForegroundColor DarkGray
        $before = $Sink.Count
        foreach ($rec in (Get-RpDbRecords -Path $db.FullName)) {
            $json = $rec.Json
            if ([string]::IsNullOrEmpty($json)) { continue }
            if ($json.IndexOf('common_attr') -lt 0 -and $json.IndexOf('"categories"') -lt 0) { continue }
            $panel = Get-PanelFromUrl (Get-ColumnUrl $rec.Columns)
            if ($json.IndexOf('"categories"') -ge 0) {
                try { Get-CategoryMap (ConvertFrom-Json $json) $CategoryMap } catch { }
            }
            $ctx = @{ panel = $panel; category_key = ''; category_name = ''; source = 'rpdb' }
            foreach ($row in (Get-EffectRowsFromJson $json $ctx)) { $Sink.Add($row) }
        }
        Write-Host ("    +{0} records" -f ($Sink.Count - $before)) -ForegroundColor DarkGray
    }
}

function Export-CatalogFromCaptures {
    param([string]$CaptureDir, $CategoryMap, $Sink)
    if (-not (Test-Path -LiteralPath $CaptureDir)) {
        Write-Host '  captures: none found' -ForegroundColor DarkYellow; return
    }
    $files = @(Get-ChildItem -LiteralPath $CaptureDir -Filter '*.json' -File -ErrorAction SilentlyContinue)
    Write-Host ("  captures: {0} files" -f $files.Count) -ForegroundColor DarkGray
    foreach ($f in $files) {
        $raw = $null
        try { $raw = Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8 } catch { continue }
        $doc = $null
        try { $doc = ConvertFrom-Json $raw } catch { continue }

        $req = Get-Prop $doc 'request'
        $panel = ''
        $ckey = ''
        $cname = ''
        if ($req) {
            $body = Get-Prop $req 'body'
            $panel = [string](Get-FirstProp $body @('panel'))
            if (-not $panel) { $panel = Get-PanelFromUrl ([string](Get-Prop $req 'path')) }
            $ckey = [string](Get-FirstProp $body @('category_key'))
        }

        $resp = Get-Prop $doc 'response'
        if ($null -eq $resp) {
            $respRaw = Get-Prop $doc 'response_raw'
            if ($respRaw) { try { $resp = ConvertFrom-Json ([string]$respRaw) } catch { $resp = $null } }
        }
        if ($null -eq $resp) { continue }

        if ($null -ne (Get-Prop $resp 'data')) {
            $dataNode = Get-Prop $resp 'data'
            if ($null -ne (Get-Prop $dataNode 'categories')) { Get-CategoryMap $dataNode $CategoryMap }
        }
        Get-CategoryMap $resp $CategoryMap

        $ctx = @{ panel = $panel; category_key = $ckey; category_name = ''; source = 'captures' }
        Add-EffectRows -Node $resp -Ctx $ctx -Sink $Sink
    }
}

# --------------------------------------------------------------------------
# merge + manifest
# --------------------------------------------------------------------------

function Merge-Catalog {
    param($Rows)
    $byId = [ordered]@{}
    foreach ($r in $Rows) {
        $key = if ($r.id) { $r.id } elseif ($r.resource_id) { $r.resource_id } else { continue }
        if (-not $byId.Contains($key)) {
            $byId[$key] = $r
            continue
        }
        $prev = $byId[$key]
        # keep the richer record: one with a download url, then one with a name
        $scorePrev = (0 + $(if ($prev.download_url) { 2 } else { 0 }) + $(if ($prev.name) { 1 } else { 0 }) + $(if ($prev.category_name) { 1 } else { 0 }))
        $scoreNew  = (0 + $(if ($r.download_url)    { 2 } else { 0 }) + $(if ($r.name)    { 1 } else { 0 }) + $(if ($r.category_name)    { 1 } else { 0 }))
        if ($scoreNew -gt $scorePrev) { $byId[$key] = $r }
    }
    return $byId.Values
}

function Export-Manifest {
    param($Rows, [string]$Dest)
    $catalogPath = Join-Path $Dest '_catalog.json'
    # -InputObject keeps the array shape even for a single record
    ConvertTo-Json -InputObject @($Rows) -Depth 6 | Set-Content -LiteralPath $catalogPath -Encoding UTF8
    Write-Host ("  _catalog.json: {0} records" -f @($Rows).Count) -ForegroundColor Green

    $csv = Join-Path $Dest '_manifest.csv'
    @($Rows) |
        Select-Object id, resource_id, effect_id, name, panel, category_key, category_name, kind, is_vip, download_url, cover_url, source |
        Export-Csv -LiteralPath $csv -NoTypeInformation -Encoding UTF8
    Write-Host ("  _manifest.csv: {0} rows" -f @($Rows).Count) -ForegroundColor Green
}

# --------------------------------------------------------------------------
# downloads
# --------------------------------------------------------------------------

function Export-Downloads {
    param($Rows, [string]$Dest, [int]$Max)
    $http = $null
    try {
        $http = New-Object System.Net.Http.HttpClient
        $http.Timeout = [TimeSpan]::FromSeconds(120)
        $http.DefaultRequestHeaders.Add('User-Agent', 'CapCut/9.9.0 (Windows NT 10.0; Win64; x64)')
    } catch { $http = $null }

    $done = 0; $ok = 0; $fail = 0
    foreach ($r in $Rows) {
        if (-not $r.download_url) { continue }
        if ($Max -gt 0 -and $done -ge $Max) { break }
        $done++

        $panel = if ($r.panel) { Get-SafeName $r.panel 24 } else { 'unknown' }
        $cat   = if ($r.category_name) { Get-SafeName $r.category_name 32 } elseif ($r.category_key) { Get-SafeName $r.category_key 32 } else { 'uncategorised' }
        $nm    = Get-SafeName $r.name 48
        $idKey = if ($r.id) { $r.id } else { $r.resource_id }
        $dir   = Join-Path $Dest (Join-Path 'effects' (Join-Path $panel (Join-Path $cat ("{0}__{1}" -f $nm, (Get-SafeName $idKey 32)))))
        New-Item -ItemType Directory -Force -Path $dir | Out-Null

        $metaPath = Join-Path $dir 'meta.json'
        if (Test-Path -LiteralPath $metaPath) { $ok++; continue }   # resumable

        $packPath = Join-Path $dir 'pack.zip'
        $got = $false
        try {
            if ($http) {
                $bytes = $http.GetByteArrayAsync($r.download_url).GetAwaiter().GetResult()
                if ($bytes -and $bytes.Length -gt 0) {
                    [System.IO.File]::WriteAllBytes($packPath, $bytes)
                    $got = $true
                }
            } else {
                Invoke-WebRequest -Uri $r.download_url -OutFile $packPath -UseBasicParsing -TimeoutSec 120
                $got = (Test-Path -LiteralPath $packPath) -and ((Get-Item $packPath).Length -gt 0)
            }
        } catch { $got = $false }

        if (-not $got) {
            $fail++
            Write-Host ("    x {0}" -f $nm) -ForegroundColor DarkRed
            Remove-Item -LiteralPath $packPath -ErrorAction SilentlyContinue
            continue
        }

        # unpack via the bsdtar that ships with Windows
        $packDir = Join-Path $dir 'pack'
        New-Item -ItemType Directory -Force -Path $packDir | Out-Null
        try { & tar.exe -xf $packPath -C $packDir 2>$null } catch { }

        if ($r.cover_url) {
            try {
                $coverPath = Join-Path $dir 'cover.jpg'
                if ($http) {
                    $cb = $http.GetByteArrayAsync($r.cover_url).GetAwaiter().GetResult()
                    [System.IO.File]::WriteAllBytes($coverPath, $cb)
                } else {
                    Invoke-WebRequest -Uri $r.cover_url -OutFile $coverPath -UseBasicParsing -TimeoutSec 60
                }
            } catch { }
        }

        $r | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $metaPath -Encoding UTF8
        $ok++
        if (($ok % 25) -eq 0) { Write-Host ("    ... {0} packs" -f $ok) -ForegroundColor DarkGray }
    }
    if ($http) { $http.Dispose() }
    Write-Host ("  downloads: {0} ok, {1} failed, {2} attempted" -f $ok, $fail, $done) -ForegroundColor Green
}

# --------------------------------------------------------------------------
# entry
# --------------------------------------------------------------------------

function Resolve-CapCutUserData {
    param([string]$Hint)
    $candidates = @()
    if ($Hint) { $candidates += $Hint }
    $candidates += @(
        (Join-Path $env:LOCALAPPDATA 'CapCut\User Data'),
        (Join-Path $env:APPDATA      'CapCut\User Data'),
        (Join-Path $env:USERPROFILE  'AppData\Local\CapCut\User Data'),
        (Join-Path $env:USERPROFILE  'Movies\CapCut\User Data')
    )
    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath $c)) { return (Resolve-Path -LiteralPath $c).Path }
    }
    return $null
}

Write-Host ''
Write-Host 'CapCut harvest' -ForegroundColor Cyan
Write-Host '==============' -ForegroundColor Cyan

if (-not (Test-Path -LiteralPath $Dest)) { New-Item -ItemType Directory -Force -Path $Dest | Out-Null }

$Data = Resolve-CapCutUserData -Hint $CapCutData
if (-not $Data) {
    Write-Host 'CapCut User Data not found. Pass -CapCutData <path>.' -ForegroundColor Red
    exit 1
}
Write-Host ("  source data : {0}" -f $Data) -ForegroundColor DarkGray
Write-Host ("  destination : {0}" -f $Dest) -ForegroundColor DarkGray

if ($SelfTest) {
    Write-Host ''
    Write-Host 'Self-test (SQLite reader)' -ForegroundColor Cyan
    . (Join-Path $ScriptDir 'Read-RpDb.ps1')
    $dbs = @(Get-RpDbFiles -Data $Data)
    if ($dbs.Count -eq 0) { Write-Host '  no rp.db found' -ForegroundColor DarkYellow }
    foreach ($db in $dbs) {
        try {
            $info = Test-RpDb -Path $db.FullName
            $info | Format-List | Out-String | Write-Host
        } catch {
            Write-Host ("  FAILED {0}: {1}" -f $db.FullName, $_.Exception.Message) -ForegroundColor Red
        }
    }
    Write-Host 'Self-test done.' -ForegroundColor Green
    exit 0
}

if ($FromCatalog) {
    # Reuse a catalogue already built, so a download run does not re-parse the
    # 120 MB of Resource-SDK cache first. Every run is then resumable in seconds.
    $catalogPath = Join-Path $Dest '_catalog.json'
    if (-not (Test-Path -LiteralPath $catalogPath)) {
        Write-Host ("  catalogue not found: {0}" -f $catalogPath) -ForegroundColor Red
        Write-Host '  Run once without -FromCatalog to build it.' -ForegroundColor Red
        exit 1
    }
    Write-Host ''
    Write-Host 'Catalogue (loaded from _catalog.json)' -ForegroundColor Cyan
    # PS 5.1 quirk: `@(pipeline | ConvertFrom-Json)` wraps the whole array as
    # ONE element. Assign first, then normalise, or every row is the array.
    $loaded = Get-Content -LiteralPath $catalogPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($loaded -is [System.Array]) { $Rows = $loaded } else { $Rows = @($loaded) }
    Write-Host ("  loaded {0} records" -f @($Rows).Count) -ForegroundColor Green
} else {
    $doCache    = ($Source -eq 'All' -or $Source -eq 'Cache')
    $doRpDb     = ($Source -eq 'All' -or $Source -eq 'RpDb')
    $doCaptures = ($Source -eq 'All' -or $Source -eq 'Captures')

    if ($doCache -and -not $CatalogOnly) {
        Write-Host ''
        Write-Host 'Pass 1: mirror unpacked effect packs' -ForegroundColor Cyan
        Export-CacheMirror -Data $Data -Dest $Dest
    }

    $CategoryMap = @{}
    $Sink = New-Object System.Collections.Generic.List[object]

    if (-not $CatalogOnly -or $doRpDb -or $doCaptures) {
        if ($doRpDb -or $doCaptures) {
            Write-Host ''
            Write-Host 'Pass 2: build catalogue (normal + VIP)' -ForegroundColor Cyan
        }
        if ($doRpDb) {
            . (Join-Path $ScriptDir 'Read-RpDb.ps1')
            Export-CatalogFromRpDb -Data $Data -CategoryMap $CategoryMap -Sink $Sink
        }
        if ($doCaptures) {
            Export-CatalogFromCaptures -CaptureDir $CaptureDir -CategoryMap $CategoryMap -Sink $Sink
        }
    }

    # label categories we learned, then merge
    foreach ($r in $Sink) {
        if (-not $r.category_name -and $r.category_key -and $CategoryMap.ContainsKey("$($r.category_key)")) {
            $r.category_name = $CategoryMap["$($r.category_key)"]
        }
    }
    $Rows = @(Merge-Catalog -Rows $Sink)

    $vip  = @($Rows | Where-Object { $_.is_vip -eq $true }).Count
    $free = @($Rows | Where-Object { $_.is_vip -eq $false }).Count
    $urls = @($Rows | Where-Object { $_.download_url }).Count

    Write-Host ''
    Write-Host 'Catalogue' -ForegroundColor Cyan
    Write-Host ("  total {0}  |  VIP {1}  |  free {2}  |  signed pack URLs {3}" -f $Rows.Count, $vip, $free, $urls) -ForegroundColor Gray
    $Rows | Group-Object kind | Sort-Object Count -Descending |
        Select-Object -First 12 | ForEach-Object { Write-Host ("    {0,-18} {1,5}" -f $_.Name, $_.Count) -ForegroundColor DarkGray }

    if ($Rows.Count -gt 0) {
        Write-Host ''
        Write-Host 'Pass 3: manifest' -ForegroundColor Cyan
        Export-Manifest -Rows $Rows -Dest $Dest
    }
}

if ($Download -and $Rows.Count -gt 0) {
    Write-Host ''
    Write-Host 'Pass 4: download packs' -ForegroundColor Cyan
    Export-Downloads -Rows $Rows -Dest $Dest -Max $MaxDownload
}

Write-Host ''
$packCount = 0
$effectsDir = Join-Path $Dest 'effects'
if (Test-Path -LiteralPath $effectsDir) {
    $packCount = @(Get-ChildItem -LiteralPath $effectsDir -Recurse -Filter 'meta.json' -File -ErrorAction SilentlyContinue).Count
}
Write-Host ("Done. {0} harvested packs on disk under {1}\effects" -f $packCount, $Dest) -ForegroundColor Green
Write-Host ''
