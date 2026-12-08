# Compatible con Windows PowerShell 5.1.
$ErrorActionPreference = 'Stop'

$script:MaxUInt32 = [int64]4294967295

function Find-FFmpegTool([string]$name) {
    foreach ($folder in @($PSScriptRoot, (Join-Path $PSScriptRoot 'bin'))) {
        $local = Join-Path $folder "$name.exe"
        if (Test-Path -LiteralPath $local -PathType Leaf) { return $local }
    }
    $command = Get-Command $name -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if (-not $command) {
        throw "Falta $name. Coloca ffmpeg.exe y ffprobe.exe en la carpeta bin o agrega FFmpeg al PATH."
    }
    return $command.Source
}

function Get-ClipInfo([string]$path) {
    $info = & $ffprobe -v error -show_streams -show_format -of json $path
    if ($LASTEXITCODE -ne 0) { throw "No se pudo inspeccionar $path" }
    return ($info -join "`n" | ConvertFrom-Json)
}

function Get-AudioFormat($info) {
    foreach ($stream in $info.streams | Where-Object codec_type -eq 'audio') {
        '{0}/{1}/{2}' -f $stream.codec_name, $stream.sample_rate, $stream.channels
    }
}

function Read-ExactBytes([System.IO.Stream]$stream, [byte[]]$buffer, [int]$offset, [int]$count) {
    $totalRead = 0
    while ($totalRead -lt $count) {
        $n = $stream.Read($buffer, $offset + $totalRead, $count - $totalRead)
        if ($n -le 0) {
            throw 'Fin de archivo inesperado al leer datos MOV.'
        }
        $totalRead += $n
    }
}

function Read-UInt32BE([byte[]]$buf, [int]$offset) {
    return (([int64]$buf[$offset] -shl 24) -bor
            ([int64]$buf[$offset + 1] -shl 16) -bor
            ([int64]$buf[$offset + 2] -shl 8) -bor
            [int64]$buf[$offset + 3])
}

function Read-UInt64BE([byte[]]$buf, [int]$offset) {
    if ($buf[$offset] -ge 128) {
        throw 'Tamano u offset de 64 bits fuera de rango.'
    }
    return (([int64]$buf[$offset] -shl 56) -bor
            ([int64]$buf[$offset + 1] -shl 48) -bor
            ([int64]$buf[$offset + 2] -shl 40) -bor
            ([int64]$buf[$offset + 3] -shl 32) -bor
            ([int64]$buf[$offset + 4] -shl 24) -bor
            ([int64]$buf[$offset + 5] -shl 16) -bor
            ([int64]$buf[$offset + 6] -shl 8) -bor
            [int64]$buf[$offset + 7])
}

function Write-UInt32BE([byte[]]$buf, [int]$offset, [int64]$val) {
    $buf[$offset]     = [byte](($val -shr 24) -band 0xFF)
    $buf[$offset + 1] = [byte](($val -shr 16) -band 0xFF)
    $buf[$offset + 2] = [byte](($val -shr 8) -band 0xFF)
    $buf[$offset + 3] = [byte]($val -band 0xFF)
}

function Write-UInt64BE([byte[]]$buf, [int]$offset, [int64]$val) {
    $buf[$offset]     = [byte](($val -shr 56) -band 0xFF)
    $buf[$offset + 1] = [byte](($val -shr 48) -band 0xFF)
    $buf[$offset + 2] = [byte](($val -shr 40) -band 0xFF)
    $buf[$offset + 3] = [byte](($val -shr 32) -band 0xFF)
    $buf[$offset + 4] = [byte](($val -shr 24) -band 0xFF)
    $buf[$offset + 5] = [byte](($val -shr 16) -band 0xFF)
    $buf[$offset + 6] = [byte](($val -shr 8) -band 0xFF)
    $buf[$offset + 7] = [byte]($val -band 0xFF)
}

function Get-BoxTypeString([byte[]]$buf, [int]$offset) {
    $chars = New-Object char[] 4
    for ($i = 0; $i -lt 4; $i++) {
        $chars[$i] = [char]$buf[$offset + $i]
    }
    return (New-Object string (,$chars))
}

function Copy-ByteRange([byte[]]$src, [int]$offset, [int]$length) {
    $dst = New-Object byte[] $length
    if ($length -gt 0) {
        [System.Buffer]::BlockCopy($src, $offset, $dst, 0, $length)
    }
    return ,$dst
}

function Join-ByteChunks([System.Collections.Generic.List[byte[]]]$chunks) {
    $total = 0
    foreach ($c in $chunks) {
        if ($null -ne $c) { $total += $c.Length }
    }
    $out = New-Object byte[] $total
    $pos = 0
    foreach ($c in $chunks) {
        if ($null -ne $c -and $c.Length -gt 0) {
            [System.Buffer]::BlockCopy($c, 0, $out, $pos, $c.Length)
            $pos += $c.Length
        }
    }
    return ,$out
}

function New-QtBox([string]$type, [byte[]]$payload) {
    $sz = [int64]8 + [int64]$payload.Length
    if ($sz -le $script:MaxUInt32) {
        $box = New-Object byte[] ([int]$sz)
        Write-UInt32BE $box 0 $sz
        for ($i = 0; $i -lt 4; $i++) { $box[4 + $i] = [byte][char]$type[$i] }
        if ($payload.Length -gt 0) {
            [System.Buffer]::BlockCopy($payload, 0, $box, 8, $payload.Length)
        }
        return ,$box
    }
    $largeSz = [int64]16 + [int64]$payload.Length
    $box = New-Object byte[] ([int]$largeSz)
    Write-UInt32BE $box 0 1
    for ($i = 0; $i -lt 4; $i++) { $box[4 + $i] = [byte][char]$type[$i] }
    Write-UInt64BE $box 8 $largeSz
    if ($payload.Length -gt 0) {
        [System.Buffer]::BlockCopy($payload, 0, $box, 16, $payload.Length)
    }
    return ,$box
}

function Get-QtTopBoxes([System.IO.Stream]$stream, [int64]$total) {
    $boxes = New-Object 'System.Collections.Generic.List[object]'
    $hdr = New-Object byte[] 8
    $ext = New-Object byte[] 8
    $pos = [int64]0
    while (($pos + 8) -le $total) {
        [void]$stream.Seek($pos, [System.IO.SeekOrigin]::Begin)
        Read-ExactBytes $stream $hdr 0 8
        $sz = Read-UInt32BE $hdr 0
        $typ = Get-BoxTypeString $hdr 4
        $hdrLen = 8
        if ($sz -eq 1) {
            if (($pos + 16) -gt $total) {
                throw "Caja top-level invalida '$typ' en $pos (cabecera extendida truncada)."
            }
            Read-ExactBytes $stream $ext 0 8
            $sz = Read-UInt64BE $ext 0
            $hdrLen = 16
        } elseif ($sz -eq 0) {
            $sz = $total - $pos
        }
        if ($sz -lt $hdrLen -or ($pos + $sz) -gt $total) {
            throw "Caja top-level invalida '$typ' en $pos (size=$sz)."
        }
        [void]$boxes.Add([PSCustomObject]@{
            Type   = $typ
            Pos    = $pos
            Size   = $sz
            HdrLen = $hdrLen
        })
        $pos += $sz
    }
    return ,$boxes
}

function Get-QtMemBoxes([byte[]]$buf, [int]$start, [int]$end) {
    $boxes = New-Object 'System.Collections.Generic.List[object]'
    $pos = $start
    while (($pos + 8) -le $end) {
        $sz = Read-UInt32BE $buf $pos
        $typ = Get-BoxTypeString $buf ($pos + 4)
        $hdrLen = 8
        if ($sz -eq 1) {
            if (($pos + 16) -gt $end) { break }
            $sz = Read-UInt64BE $buf ($pos + 8)
            $hdrLen = 16
        } elseif ($sz -eq 0) {
            $sz = [int64]($end - $pos)
        }
        if ($sz -lt $hdrLen -or ($pos + $sz) -gt $end) {
            throw "Caja invalida '$typ' en $pos (size=$sz, end=$end)."
        }
        [void]$boxes.Add([PSCustomObject]@{
            Type         = $typ
            Start        = $pos
            PayloadStart = $pos + $hdrLen
            End          = [int]($pos + $sz)
        })
        $pos = [int]($pos + $sz)
    }
    return ,$boxes
}

function Find-QtChild([byte[]]$buf, [int]$start, [int]$end, [string]$targetType) {
    $children = Get-QtMemBoxes $buf $start $end
    foreach ($box in $children) {
        if ($box.Type -ceq $targetType) { return $box }
    }
    return $null
}

function Test-QtVideoTrak([byte[]]$buf, [int]$pstart, [int]$bend) {
    $mdia = Find-QtChild $buf $pstart $bend 'mdia'
    if ($null -eq $mdia) { return $false }
    $hdlr = Find-QtChild $buf $mdia.PayloadStart $mdia.End 'hdlr'
    if ($null -eq $hdlr) { return $false }
    if (($hdlr.End - $hdlr.PayloadStart) -ge 12) {
        return ((Get-BoxTypeString $buf ($hdlr.PayloadStart + 8)) -ceq 'vide')
    }
    return $false
}

function Get-SourceQtAtoms([string]$srcPath) {
    $srcMeta = $null
    $srcLogs = $null
    $srcColr = $null
    $fs = $null
    try {
        $fs = [System.IO.File]::Open($srcPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
        $total = $fs.Length
        $moovInfo = $null
        foreach ($box in (Get-QtTopBoxes $fs $total)) {
            if ($box.Type -ceq 'moov') {
                $moovInfo = $box
                break
            }
        }
        if ($null -eq $moovInfo) {
            return [PSCustomObject]@{ Meta = $null; Logs = $null; Colr = $null }
        }
        if ($moovInfo.Size -gt [int]::MaxValue) {
            throw 'El atomo moov de origen excede el limite soportado en memoria.'
        }
        $moovRaw = New-Object byte[] ([int]$moovInfo.Size)
        [void]$fs.Seek($moovInfo.Pos, [System.IO.SeekOrigin]::Begin)
        Read-ExactBytes $fs $moovRaw 0 $moovRaw.Length

        foreach ($box in (Get-QtMemBoxes $moovRaw $moovInfo.HdrLen $moovRaw.Length)) {
            if ($box.Type -ceq 'meta' -and $null -eq $srcMeta) {
                $srcMeta = Copy-ByteRange $moovRaw $box.Start ($box.End - $box.Start)
            } elseif ($box.Type -ceq 'trak' -and (Test-QtVideoTrak $moovRaw $box.PayloadStart $box.End)) {
                $mdia = Find-QtChild $moovRaw $box.PayloadStart $box.End 'mdia'
                $minf = $null
                if ($null -ne $mdia) { $minf = Find-QtChild $moovRaw $mdia.PayloadStart $mdia.End 'minf' }
                $stbl = $null
                if ($null -ne $minf) { $stbl = Find-QtChild $moovRaw $minf.PayloadStart $minf.End 'stbl' }
                $stsd = $null
                if ($null -ne $stbl) { $stsd = Find-QtChild $moovRaw $stbl.PayloadStart $stbl.End 'stsd' }
                if ($null -ne $stsd -and ($stsd.End - $stsd.PayloadStart) -ge 8) {
                    foreach ($entry in (Get-QtMemBoxes $moovRaw ($stsd.PayloadStart + 8) $stsd.End)) {
                        $extStart = $entry.PayloadStart + 78
                        if ($extStart -lt $entry.End) {
                            foreach ($extBox in (Get-QtMemBoxes $moovRaw $extStart $entry.End)) {
                                if ($extBox.Type -ceq 'logs' -and $null -eq $srcLogs) {
                                    $srcLogs = Copy-ByteRange $moovRaw $extBox.Start ($extBox.End - $extBox.Start)
                                } elseif ($extBox.Type -ceq 'colr' -and $null -eq $srcColr) {
                                    $srcColr = Copy-ByteRange $moovRaw $extBox.Start ($extBox.End - $extBox.Start)
                                }
                            }
                        }
                        break
                    }
                }
            }
        }
    } finally {
        if ($null -ne $fs) { $fs.Dispose() }
    }
    return [PSCustomObject]@{
        Meta = $srcMeta
        Logs = $srcLogs
        Colr = $srcColr
    }
}

function Update-QtStsdVideo([byte[]]$stsdPayload, [byte[]]$srcLogs, [byte[]]$srcColr) {
    if ($stsdPayload.Length -lt 8) {
        return ,$stsdPayload
    }
    $outParts = New-Object 'System.Collections.Generic.List[byte[]]'
    [void]$outParts.Add((Copy-ByteRange $stsdPayload 0 8))
    $firstDone = $false
    foreach ($entry in (Get-QtMemBoxes $stsdPayload 8 $stsdPayload.Length)) {
        if (-not $firstDone -and ($entry.PayloadStart + 78) -le $entry.End) {
            $firstDone = $true
            $existing = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
            foreach ($extBox in (Get-QtMemBoxes $stsdPayload ($entry.PayloadStart + 78) $entry.End)) {
                [void]$existing.Add($extBox.Type)
            }
            $entryParts = New-Object 'System.Collections.Generic.List[byte[]]'
            [void]$entryParts.Add((Copy-ByteRange $stsdPayload $entry.PayloadStart ($entry.End - $entry.PayloadStart)))
            if ($null -ne $srcColr -and -not $existing.Contains('colr')) {
                [void]$entryParts.Add($srcColr)
            }
            if ($null -ne $srcLogs -and -not $existing.Contains('logs')) {
                [void]$entryParts.Add($srcLogs)
            }
            [void]$outParts.Add((New-QtBox $entry.Type (Join-ByteChunks $entryParts)))
        } else {
            [void]$outParts.Add((Copy-ByteRange $stsdPayload $entry.Start ($entry.End - $entry.Start)))
        }
    }
    return ,(Join-ByteChunks $outParts)
}

function Update-QtVideoTrak([byte[]]$buf, [int]$pstart, [int]$bend, [byte[]]$srcLogs, [byte[]]$srcColr) {
    $trakParts = New-Object 'System.Collections.Generic.List[byte[]]'
    foreach ($tbox in (Get-QtMemBoxes $buf $pstart $bend)) {
        if ($tbox.Type -ceq 'mdia') {
            $mdiaParts = New-Object 'System.Collections.Generic.List[byte[]]'
            foreach ($mbox in (Get-QtMemBoxes $buf $tbox.PayloadStart $tbox.End)) {
                if ($mbox.Type -ceq 'minf') {
                    $minfParts = New-Object 'System.Collections.Generic.List[byte[]]'
                    foreach ($fbox in (Get-QtMemBoxes $buf $mbox.PayloadStart $mbox.End)) {
                        if ($fbox.Type -ceq 'stbl') {
                            $stblParts = New-Object 'System.Collections.Generic.List[byte[]]'
                            foreach ($sbox in (Get-QtMemBoxes $buf $fbox.PayloadStart $fbox.End)) {
                                if ($sbox.Type -ceq 'stsd') {
                                    $stsdPayload = Copy-ByteRange $buf $sbox.PayloadStart ($sbox.End - $sbox.PayloadStart)
                                    $newStsd = Update-QtStsdVideo $stsdPayload $srcLogs $srcColr
                                    [void]$stblParts.Add((New-QtBox 'stsd' $newStsd))
                                } else {
                                    [void]$stblParts.Add((Copy-ByteRange $buf $sbox.Start ($sbox.End - $sbox.Start)))
                                }
                            }
                            [void]$minfParts.Add((New-QtBox 'stbl' (Join-ByteChunks $stblParts)))
                        } else {
                            [void]$minfParts.Add((Copy-ByteRange $buf $fbox.Start ($fbox.End - $fbox.Start)))
                        }
                    }
                    [void]$mdiaParts.Add((New-QtBox 'minf' (Join-ByteChunks $minfParts)))
                } else {
                    [void]$mdiaParts.Add((Copy-ByteRange $buf $mbox.Start ($mbox.End - $mbox.Start)))
                }
            }
            [void]$trakParts.Add((New-QtBox 'mdia' (Join-ByteChunks $mdiaParts)))
        } else {
            [void]$trakParts.Add((Copy-ByteRange $buf $tbox.Start ($tbox.End - $tbox.Start)))
        }
    }
    return ,(New-QtBox 'trak' (Join-ByteChunks $trakParts))
}

function Update-QtMoovStructure([byte[]]$moovRaw, [int]$moovPayloadStart, [byte[]]$srcMeta, [byte[]]$srcLogs, [byte[]]$srcColr) {
    $parts = New-Object 'System.Collections.Generic.List[byte[]]'
    foreach ($box in (Get-QtMemBoxes $moovRaw $moovPayloadStart $moovRaw.Length)) {
        if ($box.Type -ceq 'trak' -and (Test-QtVideoTrak $moovRaw $box.PayloadStart $box.End)) {
            [void]$parts.Add((Update-QtVideoTrak $moovRaw $box.PayloadStart $box.End $srcLogs $srcColr))
        } elseif ($box.Type -ceq 'meta' -and $null -ne $srcMeta) {
            continue
        } elseif ($box.Type -ceq 'udta' -and $null -ne $srcMeta) {
            $kept = New-Object 'System.Collections.Generic.List[byte[]]'
            foreach ($ubox in (Get-QtMemBoxes $moovRaw $box.PayloadStart $box.End)) {
                if ($ubox.Type -cne 'meta') {
                    [void]$kept.Add((Copy-ByteRange $moovRaw $ubox.Start ($ubox.End - $ubox.Start)))
                }
            }
            if ($kept.Count -gt 0) {
                [void]$parts.Add((New-QtBox 'udta' (Join-ByteChunks $kept)))
            }
        } else {
            [void]$parts.Add((Copy-ByteRange $moovRaw $box.Start ($box.End - $box.Start)))
        }
    }
    if ($null -ne $srcMeta) {
        [void]$parts.Add($srcMeta)
    }
    return ,(New-QtBox 'moov' (Join-ByteChunks $parts))
}

function Update-QtChunkOffsetsWalk([byte[]]$buf, [int]$pstart, [int]$bend, [int64]$shift) {
    $parts = New-Object 'System.Collections.Generic.List[byte[]]'
    foreach ($box in (Get-QtMemBoxes $buf $pstart $bend)) {
        if ($box.Type -ceq 'trak' -or $box.Type -ceq 'mdia' -or $box.Type -ceq 'minf' -or $box.Type -ceq 'stbl') {
            $inner = Update-QtChunkOffsetsWalk $buf $box.PayloadStart $box.End $shift
            [void]$parts.Add((New-QtBox $box.Type $inner))
        } elseif ($box.Type -ceq 'stco') {
            $cpstart = $box.PayloadStart
            $count = [int](Read-UInt32BE $buf ($cpstart + 4))
            if (($cpstart + 8 + ($count * 4)) -gt $box.End) {
                throw 'Caja stco truncada al ajustar offsets.'
            }
            $newOffsets = New-Object long[] $count
            $needs64 = $false
            for ($i = 0; $i -lt $count; $i++) {
                $val = (Read-UInt32BE $buf ($cpstart + 8 + ($i * 4))) + $shift
                if ($val -lt 0) {
                    throw "Offset negativo al ajustar stco ($val)."
                }
                if ($val -gt $script:MaxUInt32) { $needs64 = $true }
                $newOffsets[$i] = $val
            }
            if ($needs64) {
                $payload = New-Object byte[] (8 + ($count * 8))
                [System.Buffer]::BlockCopy($buf, $cpstart, $payload, 0, 8)
                for ($i = 0; $i -lt $count; $i++) {
                    Write-UInt64BE $payload (8 + ($i * 8)) $newOffsets[$i]
                }
                [void]$parts.Add((New-QtBox 'co64' $payload))
            } else {
                $payload = New-Object byte[] (8 + ($count * 4))
                [System.Buffer]::BlockCopy($buf, $cpstart, $payload, 0, 8)
                for ($i = 0; $i -lt $count; $i++) {
                    Write-UInt32BE $payload (8 + ($i * 4)) $newOffsets[$i]
                }
                [void]$parts.Add((New-QtBox 'stco' $payload))
            }
        } elseif ($box.Type -ceq 'co64') {
            $cpstart = $box.PayloadStart
            $count = [int](Read-UInt32BE $buf ($cpstart + 4))
            if (($cpstart + 8 + ($count * 8)) -gt $box.End) {
                throw 'Caja co64 truncada al ajustar offsets.'
            }
            $payload = New-Object byte[] (8 + ($count * 8))
            [System.Buffer]::BlockCopy($buf, $cpstart, $payload, 0, 8)
            for ($i = 0; $i -lt $count; $i++) {
                $val = (Read-UInt64BE $buf ($cpstart + 8 + ($i * 8))) + $shift
                if ($val -lt 0) {
                    throw "Offset negativo al ajustar co64 ($val)."
                }
                Write-UInt64BE $payload (8 + ($i * 8)) $val
            }
            [void]$parts.Add((New-QtBox 'co64' $payload))
        } else {
            [void]$parts.Add((Copy-ByteRange $buf $box.Start ($box.End - $box.Start)))
        }
    }
    return ,(Join-ByteChunks $parts)
}

function Update-QtChunkOffsets([byte[]]$moovBox, [int64]$shift) {
    $sz = Read-UInt32BE $moovBox 0
    $pstart = 8
    if ($sz -eq 1) { $pstart = 16 }
    $walked = Update-QtChunkOffsetsWalk $moovBox $pstart $moovBox.Length $shift
    return ,(New-QtBox 'moov' $walked)
}

function Patch-QuickTimeAtoms([string]$srcProRes, [string]$inHevc, [string]$outHevc) {
    $srcAtoms = Get-SourceQtAtoms $srcProRes
    $fin = $null
    $fout = $null
    try {
        $fin = [System.IO.File]::Open($inHevc, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
        $total = $fin.Length
        $topBoxes = Get-QtTopBoxes $fin $total
        $ftypBox = $null
        $moovBox = $null
        $otherBoxes = New-Object 'System.Collections.Generic.List[object]'
        $oldMdatPos = $null
        foreach ($box in $topBoxes) {
            if ($box.Type -ceq 'ftyp' -and $null -eq $ftypBox) {
                $ftypBox = $box
            } elseif ($box.Type -ceq 'moov' -and $null -eq $moovBox) {
                $moovBox = $box
            } else {
                if ($box.Type -ceq 'mdat' -and $null -eq $oldMdatPos) {
                    $oldMdatPos = $box.Pos
                }
                [void]$otherBoxes.Add($box)
            }
        }
        if ($null -eq $ftypBox -or $null -eq $moovBox -or $null -eq $oldMdatPos) {
            throw 'Estructura MOV inesperada en el archivo de salida.'
        }

        $ftypBytes = New-Object byte[] ([int]$ftypBox.Size)
        [void]$fin.Seek($ftypBox.Pos, [System.IO.SeekOrigin]::Begin)
        Read-ExactBytes $fin $ftypBytes 0 $ftypBytes.Length

        $moovRaw = New-Object byte[] ([int]$moovBox.Size)
        [void]$fin.Seek($moovBox.Pos, [System.IO.SeekOrigin]::Begin)
        Read-ExactBytes $fin $moovRaw 0 $moovRaw.Length

        $patched = Update-QtMoovStructure $moovRaw $moovBox.HdrLen $srcAtoms.Meta $srcAtoms.Logs $srcAtoms.Colr

        $preMdat = [int64]0
        foreach ($box in $otherBoxes) {
            if ($box.Type -ceq 'mdat') { break }
            $preMdat += $box.Size
        }

        $curMoov = $patched
        $converged = $false
        for ($iter = 0; $iter -lt 3; $iter++) {
            $newMdatPos = [int64]$ftypBytes.Length + [int64]$curMoov.Length + $preMdat
            $shift = $newMdatPos - $oldMdatPos
            $shiftedMoov = Update-QtChunkOffsets $patched $shift
            if ($shiftedMoov.Length -eq $curMoov.Length) {
                $curMoov = $shiftedMoov
                $converged = $true
                break
            }
            $curMoov = $shiftedMoov
        }
        if (-not $converged) {
            $newMdatPos = [int64]$ftypBytes.Length + [int64]$curMoov.Length + $preMdat
            $shift = $newMdatPos - $oldMdatPos
            $curMoov = Update-QtChunkOffsets $patched $shift
        }

        $fout = [System.IO.File]::Open($outHevc, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
        $fout.Write($ftypBytes, 0, $ftypBytes.Length)
        $fout.Write($curMoov, 0, $curMoov.Length)

        $chunkSize = 8 * 1024 * 1024
        $copyBuf = New-Object byte[] $chunkSize
        foreach ($box in $otherBoxes) {
            [void]$fin.Seek($box.Pos, [System.IO.SeekOrigin]::Begin)
            $rem = $box.Size
            while ($rem -gt 0) {
                $toRead = $chunkSize
                if ($rem -lt $toRead) { $toRead = [int]$rem }
                $read = $fin.Read($copyBuf, 0, $toRead)
                if ($read -le 0) {
                    throw 'Fin de archivo inesperado al copiar mdat.'
                }
                $fout.Write($copyBuf, 0, $read)
                $rem -= $read
            }
        }
    } finally {
        if ($null -ne $fout) { $fout.Dispose() }
        if ($null -ne $fin) { $fin.Dispose() }
    }
}

try {
    $masters = Join-Path $PSScriptRoot 'Masters'
    $outDir = Join-Path $PSScriptRoot 'HEVC'
    New-Item -ItemType Directory -Path $masters, $outDir -Force | Out-Null
    $clips = @(Get-ChildItem -LiteralPath $masters -File |
        Where-Object { $_.Extension -ieq '.mov' -and $_.Name -notlike '._*' })
    if ($clips.Count -eq 0) {
        Write-Host "Pon los originales ProRes .mov en: $masters"
        exit 0
    }

    $ffmpeg = Find-FFmpegTool 'ffmpeg'
    $ffprobe = Find-FFmpegTool 'ffprobe'
    $capabilities = & $ffmpeg -hide_banner -h encoder=libx265 | Out-String
    if ($LASTEXITCODE -ne 0 -or $capabilities -notmatch '\byuv422p10le\b') {
        throw 'Esta compilacion de FFmpeg no tiene libx265 con soporte 4:2:2 de 10 bits.'
    }

    $colorFields = @('color_range', 'color_space', 'color_transfer', 'color_primaries')
    $converted = 0
    $skipped = 0
    $failed = 0
    foreach ($clip in $clips) {
        $output = Join-Path $outDir ($clip.BaseName + '_HEVC.mov')
        if (Test-Path -LiteralPath $output) {
            Write-Host "Ya existe: $output"
            $skipped++
            continue
        }

        $token = [Guid]::NewGuid().ToString('N')
        $rawTemp = Join-Path $outDir ('.' + $clip.BaseName + '.' + $token + '.raw.partial.mov')
        $finalTemp = Join-Path $outDir ('.' + $clip.BaseName + '.' + $token + '.partial.mov')
        try {
            $original = Get-ClipInfo $clip.FullName
            $sourceVideo = $original.streams | Where-Object codec_type -eq 'video' | Select-Object -First 1
            if (-not $sourceVideo -or $sourceVideo.codec_name -ne 'prores' -or $sourceVideo.pix_fmt -ne 'yuv422p10le') {
                throw 'Se esperaba un original ProRes 4:2:2 de 10 bits.'
            }

            Write-Host "Convirtiendo: $($clip.Name)"
            $encodeArgs = @(
                '-hide_banner', '-loglevel', 'warning', '-stats', '-nostdin', '-n', '-noautorotate', '-i', $clip.FullName,
                '-map', '0:v:0', '-map', '0:a?', '-map', '0:d?',
                '-map_metadata', '0', '-map_chapters', '0',
                '-fps_mode', 'passthrough',
                '-c:v', 'libx265', '-profile:v', 'main422-10', '-pix_fmt', '+yuv422p10le',
                '-preset', 'fast', '-b:v', '150M', '-g', '60', '-x265-params', 'log-level=error',
                '-tag:v', 'hvc1',
                '-c:a', 'copy', '-c:d', 'copy',
                '-movflags', '+write_colr',
                $rawTemp
            )
            & $ffmpeg @encodeArgs
            if ($LASTEXITCODE -ne 0) { throw "FFmpeg termino con error ($LASTEXITCODE)." }

            Patch-QuickTimeAtoms $clip.FullName $rawTemp $finalTemp
            Remove-Item -LiteralPath $rawTemp

            $result = Get-ClipInfo $finalTemp
            $video = $result.streams | Where-Object codec_type -eq 'video' | Select-Object -First 1
            if (-not $video -or $video.codec_name -ne 'hevc' -or $video.pix_fmt -ne 'yuv422p10le') {
                throw 'La salida no es HEVC 4:2:2 de 10 bits.'
            }
            foreach ($field in $colorFields) {
                if ($sourceVideo.$field -and $sourceVideo.$field -ne 'unknown' -and
                    $sourceVideo.$field -ne $video.$field) {
                    throw "La etiqueta de color $field ha cambiado."
                }
            }
            if ((@(Get-AudioFormat $original) -join ',') -ne (@(Get-AudioFormat $result) -join ',')) {
                throw 'El formato de audio ha cambiado.'
            }
            if ($sourceVideo.tags.timecode -and $sourceVideo.tags.timecode -ne $video.tags.timecode) {
                throw 'El codigo de tiempo ha cambiado.'
            }
            if ([Math]::Abs([double]$original.format.duration - [double]$result.format.duration) -gt 0.15) {
                throw 'La duracion de la salida no coincide.'
            }

            try {
                [System.IO.File]::SetCreationTimeUtc($finalTemp, $clip.CreationTimeUtc)
            } catch {
                # Algunos sistemas de archivos no permiten ajustar la fecha de creacion.
            }
            [System.IO.File]::SetLastWriteTimeUtc($finalTemp, $clip.LastWriteTimeUtc)

            [System.IO.File]::Move($finalTemp, $output)
            Write-Host "Listo: $output"
            $converted++
        } catch {
            Write-Warning ("{0}: {1}" -f $clip.Name, $_.Exception.Message)
            $failed++
        } finally {
            if (Test-Path -LiteralPath $rawTemp) { Remove-Item -LiteralPath $rawTemp }
            if (Test-Path -LiteralPath $finalTemp) { Remove-Item -LiteralPath $finalTemp }
        }
    }
    Write-Host "Convertidos: $converted | Existentes: $skipped | Errores: $failed"
    if ($failed -gt 0) { exit 1 }
    exit 0
} catch {
    Write-Warning $_.Exception.Message
    exit 1
}
