<#
.SYNOPSIS
    Dependency-free read-only reader for CapCut's Resource-SDK HTTP cache.

.DESCRIPTION
    CapCut Desktop caches every material API response it has ever seen into a
    stock SQLite database:

        %LOCALAPPDATA%\CapCut\User Data\Cache\ressdk_db\<ns>\rp.db   (+ -wal)

    The app is the only thing that normally reads it. This module reads it too,
    without SQLite installed, without Python, without launching the app, and
    without writing a single byte back -- the file is opened read-only and the
    WAL is overlaid in memory.

    It parses the SQLite file format directly:
      * 100-byte header -> page size, reserved bytes, text encoding
      * page 1 sqlite_master B-tree -> locate the `http_cache` table root
      * that table's B-tree (leaf + interior + overflow chains) -> row payloads
      * record serial types -> column values

    Exposes:
        Get-RpDbRecords   -Path <rp.db>            -> rows (Table, Columns, Json)
        Get-RpDbJson      -Path <rp.db>            -> every JSON body string
        Test-RpDb          -Path <rp.db>            -> header/health summary

    Read-only. Bounded. A malformed page yields nothing rather than a hang.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# --- module state ---------------------------------------------------------
$script:DbBytes   = $null
$script:PageSize  = 4096
$script:Reserved  = 0
$script:Encoding  = 1
$script:PageCount = 0
$script:WalBytes  = $null
$script:WalIndex  = @{}

# --- big-endian primitives ------------------------------------------------
function Read-U16 {
    param([byte[]]$B, [int]$O)
    if ($O + 1 -ge $B.Length) { return 0 }
    return ([int]$B[$O] * 256 + [int]$B[$O + 1])
}

function Read-U32 {
    param([byte[]]$B, [int]$O)
    if ($O + 3 -ge $B.Length) { return [long]0 }
    return ([long]$B[$O] * 16777216 + [long]$B[$O + 1] * 65536 +
            [long]$B[$O + 2] * 256 + [long]$B[$O + 3])
}

function Read-Varint {
    <#
        SQLite varints are BIG-endian 7-bit groups (up to 9 bytes; the 9th
        contributes 8 bits). Getting this wrong only shows up on multi-byte
        values, which is exactly where serial types for long TEXT columns live.
    #>
    param([byte[]]$B, [ref]$Offset, [int]$Limit)
    $res = [long]0; $i = $Offset.Value
    for ($k = 0; $k -lt 9 -and $i -lt $Limit; $k++) {
        $bv = $B[$i]; $i++
        if ($k -eq 8) {
            $res = ($res -shl 8) -bor [long]$bv
            break
        }
        $res = ($res -shl 7) -bor [long]($bv -band 0x7F)
        if (($bv -band 0x80) -eq 0) { break }
    }
    $Offset.Value = $i
    return $res
}

# --- page access with WAL overlay ----------------------------------------
function Get-DbPage {
    param([long]$PageNumber)
    if ($PageNumber -lt 1) { return $null }
    if ($script:WalIndex.ContainsKey([int]$PageNumber)) {
        # View the WAL page in place: index holds the content offset, we slice.
        $page = New-Object byte[] $script:PageSize
        [Array]::Copy($script:WalBytes, $script:WalIndex[[int]$PageNumber], $page, 0, $script:PageSize)
        return $page
    }
    $offset = ($PageNumber - 1) * $script:PageSize
    if ($offset -ge $script:DbBytes.Length) { return $null }
    $len = [Math]::Min($script:PageSize, $script:DbBytes.Length - $offset)
    $page = New-Object byte[] $script:PageSize
    [Array]::Copy($script:DbBytes, $offset, $page, 0, $len)
    return $page
}

function Initialize-RpDb {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { throw "rp.db not found: $Path" }

    # Read-only: share the handle so a running CapCut does not lock us out.
    $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open,
                                 [System.IO.FileAccess]::Read,
                                 [System.IO.FileShare]::ReadWrite)
    try {
        $script:DbBytes = New-Object byte[] $fs.Length
        $read = 0
        while ($read -lt $script:DbBytes.Length) {
            $n = $fs.Read($script:DbBytes, $read, $script:DbBytes.Length - $read)
            if ($n -le 0) { break }
            $read += $n
        }
    } finally { $fs.Dispose() }

    if ($script:DbBytes.Length -lt 100) { throw "not a SQLite file: $Path" }
    $magic = [System.Text.Encoding]::ASCII.GetString($script:DbBytes, 0, 16)
    if ($magic -ne "SQLite format 3`0") { throw "bad SQLite magic in $Path" }

    $ps = Read-U16 $script:DbBytes 16
    if ($ps -eq 1) { $ps = 65536 }
    if ($ps -lt 512 -or ($ps -band ($ps - 1)) -ne 0) {
        throw "unsupported page size $ps in $Path"
    }
    $script:PageSize  = $ps
    $script:Reserved  = [int]$script:DbBytes[20]
    $script:Encoding  = [int](Read-U32 $script:DbBytes 56)
    $script:PageCount = [int][Math]::Floor($script:DbBytes.Length / $script:PageSize)

    # WAL overlay: index frame payload offsets; the last frame for a page wins.
    $script:WalBytes = $null
    $script:WalIndex = @{}
    $walPath = "$Path-wal"
    if (Test-Path -LiteralPath $walPath) {
        try {
            $script:WalBytes = [System.IO.File]::ReadAllBytes($walPath)
        } catch { $script:WalBytes = $null }
        if ($script:WalBytes -and $script:WalBytes.Length -ge 32) {
            $walPageSize = [int](Read-U32 $script:WalBytes 8)
            if ($walPageSize -lt 512) { $walPageSize = $script:PageSize }
            $frameSize = 24 + $walPageSize
            $pos = 32
            while ($pos + $frameSize -le $script:WalBytes.Length) {
                $pgno = [int](Read-U32 $script:WalBytes $pos)
                if ($pgno -le 0) { break }
                $script:WalIndex[$pgno] = $pos + 24
                $pos += $frameSize
            }
        }
    }
}

# --- record decoding ------------------------------------------------------
function ConvertFrom-SqliteText {
    param([byte[]]$Bytes)
    if ($null -eq $Bytes -or $Bytes.Length -eq 0) { return '' }
    switch ($script:Encoding) {
        2 { return [System.Text.Encoding]::Unicode.GetString($Bytes) }
        3 { return [System.Text.Encoding]::BigEndianUnicode.GetString($Bytes) }
        default { return [System.Text.Encoding]::UTF8.GetString($Bytes) }
    }
}

function ConvertFrom-SqliteRecord {
    param([byte[]]$Payload)
    $len = $Payload.Length
    $cols = New-Object 'System.Collections.Generic.List[object]'
    if ($len -lt 2) { return $cols }

    $o = 0
    $headerEnd = [int](Read-Varint -B $Payload -Offset ([ref]$o) -Limit $len)

    $types = New-Object 'System.Collections.Generic.List[long]'
    while ($o -lt $headerEnd -and $o -lt $len) {
        $types.Add((Read-Varint -B $Payload -Offset ([ref]$o) -Limit $len))
    }

    $body = $headerEnd
    foreach ($st in $types) {
        if ($body -gt $len) { $cols.Add($null); continue }

        if ($st -eq 0)  { $cols.Add($null);    continue }   # NULL
        if ($st -eq 8)  { $cols.Add([long]0);  continue }   # 0
        if ($st -eq 9)  { $cols.Add([long]1);  continue }   # 1
        if ($st -eq 10 -or $st -eq 11) { $cols.Add($null); continue }  # reserved

        if ($st -eq 7) {                                     # float64 (big-endian)
            if ($body + 8 -gt $len) { $cols.Add($null); $body += 8; continue }
            $rev = New-Object byte[] 8
            for ($k = 0; $k -lt 8; $k++) { $rev[$k] = $Payload[$body + 7 - $k] }
            $cols.Add([System.BitConverter]::ToDouble($rev, 0))
            $body += 8; continue
        }

        if ($st -ge 1 -and $st -le 6) {                      # signed big-endian int
            $n = @(0, 1, 2, 3, 4, 6, 8)[[int]$st]
            if ($body + $n -gt $len) { $cols.Add($null); $body += $n; continue }
            $v = [long]0
            for ($k = 0; $k -lt $n; $k++) { $v = ($v -shl 8) -bor [long]$Payload[$body + $k] }
            $bits = $n * 8
            if ($v -ge ([long]1 -shl ($bits - 1))) { $v -= ([long]1 -shl $bits) }
            $cols.Add($v); $body += $n; continue
        }

        if ($st -ge 12 -and ($st % 2) -eq 0) {               # BLOB
            $blen = [int](($st - 12) / 2)
            if ($blen -le 0) { $cols.Add([byte[]]@()); continue }
            if ($body + $blen -gt $len) { $cols.Add($null); $body += $blen; continue }
            $b = New-Object byte[] $blen
            [Array]::Copy($Payload, $body, $b, 0, $blen)
            $cols.Add($b); $body += $blen; continue
        }

        if ($st -ge 13 -and ($st % 2) -eq 1) {               # TEXT
            $tlen = [int](($st - 13) / 2)
            if ($tlen -eq 0) { $cols.Add(''); continue }
            if ($body + $tlen -gt $len) { $cols.Add($null); $body += $tlen; continue }
            $b = New-Object byte[] $tlen
            [Array]::Copy($Payload, $body, $b, 0, $tlen)
            $cols.Add((ConvertFrom-SqliteText $b)); $body += $tlen; continue
        }

        $cols.Add($null)
    }
    return $cols
}

# --- table cell + overflow ------------------------------------------------
function Get-TableLeafPayload {
    param([byte[]]$Page, [int]$CellOffset, [int]$Usable)
    $o = $CellOffset
    $limit = $Page.Length
    $payloadLen = [int](Read-Varint -B $Page -Offset ([ref]$o) -Limit $limit)
    [void](Read-Varint -B $Page -Offset ([ref]$o) -Limit $limit)   # rowid, unused

    if ($payloadLen -lt 0) { return $null }
    $X = $Usable - 35
    if ($payloadLen -le $X) {
        $local = $payloadLen
    } else {
        $M = [int][Math]::Floor((($Usable - 12) * 32) / 255) - 23
        if ($M -lt 0) { $M = 0 }
        $K = $M + (($payloadLen - $M) % ($Usable - 4))
        if ($K -le $X) { $local = $K } else { $local = $M }
    }
    if ($o + $local -gt $limit) { return $null }

    $payload = New-Object 'System.Collections.Generic.List[byte]'
    if ($local -gt 0) {
        $chunk = New-Object byte[] $local
        [Array]::Copy($Page, $o, $chunk, 0, $local)
        $payload.AddRange($chunk)
    }
    $remaining = $payloadLen - $local

    if ($remaining -gt 0) {
        $next = [int](Read-U32 $Page ($o + $local))
        $guard = 0
        while ($remaining -gt 0 -and $next -gt 0 -and $guard -lt 1000000) {
            $guard++
            $op = Get-DbPage $next
            if ($null -eq $op) { break }
            $next = [int](Read-U32 $op 0)
            $take = [Math]::Min($remaining, $Usable - 4)
            if ($take -lt 0) { break }
            if ($take -gt 0) {
                $chunk = New-Object byte[] $take
                [Array]::Copy($op, 4, $chunk, 0, $take)
                $payload.AddRange($chunk)
            }
            $remaining -= $take
        }
    }
    return $payload.ToArray()
}

function Get-BTreePayloads {
    param([long]$RootPage, [System.Collections.Generic.List[byte[]]]$Sink, [int]$Usable, [int]$Depth = 0)
    if ($Depth -gt 32) { return }          # bound: b-trees are shallow
    $page = Get-DbPage $RootPage
    if ($null -eq $page) { return }
    $base = 0
    if ($RootPage -eq 1) { $base = 100 }   # page 1 carries the 100-byte file header
    $type = [int]$page[$base]

    if ($type -eq 0x0D) {                  # table leaf
        $cellCount = [int](Read-U16 $page ($base + 3))
        $ptrBase = $base + 8
        for ($i = 0; $i -lt $cellCount; $i++) {
            $cellOff = [int](Read-U16 $page ($ptrBase + 2 * $i))
            if ($cellOff -le 0 -or $cellOff -ge $page.Length) { continue }
            $p = Get-TableLeafPayload -Page $page -CellOffset $cellOff -Usable $Usable
            if ($null -ne $p) { $Sink.Add($p) }
        }
    }
    elseif ($type -eq 0x05) {              # table interior
        $cellCount = [int](Read-U16 $page ($base + 3))
        $ptrBase = $base + 12
        for ($i = 0; $i -lt $cellCount; $i++) {
            $cellOff = [int](Read-U16 $page ($ptrBase + 2 * $i))
            if ($cellOff -le 0 -or $cellOff + 4 -gt $page.Length) { continue }
            $child = [long](Read-U32 $page $cellOff)
            Get-BTreePayloads -RootPage $child -Sink $Sink -Usable $Usable -Depth ($Depth + 1)
        }
        $right = [long](Read-U32 $page ($base + 8))
        Get-BTreePayloads -RootPage $right -Sink $Sink -Usable $Usable -Depth ($Depth + 1)
    }
    # index pages (0x02 / 0x0A) are skipped: we only ever read table content.
}

# --- public API -----------------------------------------------------------
function Test-RpDb {
    <# Quick header/health readout, no full walk. #>
    param([Parameter(Mandatory)][string]$Path)
    Initialize-RpDb -Path $Path
    $usable = $script:PageSize - $script:Reserved
    [pscustomobject]@{
        Path        = $Path
        PageSize    = $script:PageSize
        UsableSize  = $usable
        Reserved    = $script:Reserved
        Encoding    = @{ 1 = 'UTF-8'; 2 = 'UTF-16LE'; 3 = 'UTF-16BE' }[$script:Encoding]
        PageCount   = $script:PageCount
        WalPages    = $script:WalIndex.Count
        WalPresent  = (Test-Path -LiteralPath "$Path-wal")
        BytesTotal  = $script:DbBytes.Length
    }
}

function Get-RpDbRecords {
    <#
        Return every row of the named table (default: http_cache).
        Each record: Table, RowId (unknown/0), Columns (object[]), Json (string or $null).
        Json is set when a text column parses as JSON -- which is the whole
        point here, because CapCut stores raw API responses in that column.
    #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$Table = 'http_cache',
        [switch]$NoJsonParse
    )
    Initialize-RpDb -Path $Path
    $usable = $script:PageSize - $script:Reserved

    # 1. locate the table root page via sqlite_master
    $master = New-Object 'System.Collections.Generic.List[byte[]]'
    Get-BTreePayloads -RootPage 1 -Sink $master -Usable $usable
    $rootPage = $null
    foreach ($p in $master) {
        $cols = ConvertFrom-SqliteRecord $p
        if ($cols.Count -ge 4 -and [string]$cols[1] -eq $Table) {
            $rootPage = [long]$cols[3]; break
        }
    }
    if ($null -eq $rootPage) {
        throw "table '$Table' not found in $Path"
    }

    # 2. walk the table
    $sink = New-Object 'System.Collections.Generic.List[byte[]]'
    Get-BTreePayloads -RootPage $rootPage -Sink $sink -Usable $usable

    foreach ($p in $sink) {
        $cols = ConvertFrom-SqliteRecord $p
        $json = $null
        if (-not $NoJsonParse) {
            foreach ($c in $cols) {
                if ($c -is [string] -and $c.Length -gt 1) {
                    $firstChar = $c[0]
                    if (($firstChar -eq '{' -or $firstChar -eq '[')) {
                        $json = $c; break
                    }
                }
            }
        }
        [pscustomobject]@{ Table = $Table; Columns = $cols; Json = $json }
    }
}

function Get-RpDbJson {
    <# Convenience: just the JSON body strings from http_cache. #>
    param([Parameter(Mandatory)][string]$Path, [string]$Table = 'http_cache')
    foreach ($rec in Get-RpDbRecords -Path $Path -Table $Table) {
        if ($null -ne $rec.Json) { $rec.Json }
    }
}
