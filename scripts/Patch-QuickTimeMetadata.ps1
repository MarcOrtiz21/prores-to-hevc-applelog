# Herramienta de parcheo de atomos QuickTime / VUI SIN re-codificar video (PowerShell 5.1+)
#
# Modos disponibles:
#   1) RestaurarDesdeProRes
#      Copia los atomos moov/meta (GPS location.ISO6709, creationdate, model, software),
#      logs (Apple Log) y colr desde un ProRes original hacia un HEVC ya existente,
#      colocando moov al inicio (faststart) sin tocar el bitstream de video.
#
#   2) FixBlackmagicRec709
#      Corrige el bug de Blackmagic Camera 1.x en clips grabados en Apple Log (Rec.2020)
#      que quedaron etiquetados como Rec.709 (1-1-1) y sin atomo logs:
#        - Actualiza el VUI del stream HEVC a 9-2-9 (bt2020nc / unspecified / bt2020)
#          mediante ffmpeg -c copy -bsf:v hevc_metadata=... (0 recodificacion).
#        - Reemplaza el atomo colr a nclc 9-2-9 e inyecta el atomo logs
#          (com.apple.rec2020.apple-log) en stsd, preservando moov/meta, rotacion,
#          audio, timecode, faststart y fechas originales.
#
# Ejemplos:
#   .\Patch-QuickTimeMetadata.ps1 -Modo RestaurarDesdeProRes -CarpetaHEVC "D:\Viaje\HEVC" -CarpetaProRes "D:\Viaje\ProRes"
#   .\Patch-QuickTimeMetadata.ps1 -Modo FixBlackmagicRec709  -CarpetaHEVC "D:\Viaje\Ejemplo" -SoloConCustomGammaAppleLog

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('RestaurarDesdeProRes', 'FixBlackmagicRec709')]
    [string]$Modo,

    [Parameter(Mandatory = $true)]
    [string]$CarpetaHEVC,

    [string]$CarpetaProRes,

    [switch]$SoloConCustomGammaAppleLog,

    [switch]$Simulacion
)

$ErrorActionPreference = 'Stop'
$script:MaxUInt32 = [int64]4294967295

# Cargar helpers binarios QuickTime desde Convertir-Lote.ps1 (misma carpeta)
$loteScript = Join-Path $PSScriptRoot 'Convertir-Lote.ps1'
if (-not (Test-Path -LiteralPath $loteScript -PathType Leaf)) {
    throw "No se encontro Convertir-Lote.ps1 junto a este script ($loteScript)."
}
$scriptText = Get-Content -LiteralPath $loteScript -Raw
$paramEnd = $scriptText.IndexOf('$ErrorActionPreference')
$tryIdx = $scriptText.IndexOf("`r`ntry {")
if ($tryIdx -lt 0) { $tryIdx = $scriptText.IndexOf("`ntry {") }
Invoke-Expression ($scriptText.Substring($paramEnd, $tryIdx - $paramEnd))

# Atomo colr nclc 9-2-9 (Rec.2020 primaries / Unspecified transfer / Rec.2020 NCL matrix)
$script:ColrRec2020AppleLog = [byte[]]@(
    0x00, 0x00, 0x00, 0x12, # size = 18
    0x63, 0x6F, 0x6C, 0x72, # 'colr'
    0x6E, 0x63, 0x6C, 0x63, # 'nclc'
    0x00, 0x09,             # primaries = 9 (BT.2020)
    0x00, 0x02,             # transfer  = 2 (Unspecified -> Apple Log via 'logs')
    0x00, 0x09              # matrix    = 9 (BT.2020 NCL)
)

# Atomo logs 'com.apple.rec2020.apple-log' (35 bytes: 8 cabecera + 27 ASCII)
$logsPayload = [System.Text.Encoding]::ASCII.GetBytes('com.apple.rec2020.apple-log')
$script:LogsAppleLog = New-QtBox 'logs' $logsPayload

function Update-QtStsdVideoForce([byte[]]$stsdPayload, [byte[]]$newLogs, [byte[]]$newColr) {
    if ($stsdPayload.Length -lt 8) { return ,$stsdPayload }
    $outParts = New-Object 'System.Collections.Generic.List[byte[]]'
    [void]$outParts.Add((Copy-ByteRange $stsdPayload 0 8))
    $firstDone = $false
    foreach ($entry in (Get-QtMemBoxes $stsdPayload 8 $stsdPayload.Length)) {
        if (-not $firstDone -and ($entry.PayloadStart + 78) -le $entry.End) {
            $firstDone = $true
            $entryParts = New-Object 'System.Collections.Generic.List[byte[]]'
            [void]$entryParts.Add((Copy-ByteRange $stsdPayload $entry.PayloadStart 78))
            foreach ($extBox in (Get-QtMemBoxes $stsdPayload ($entry.PayloadStart + 78) $entry.End)) {
                if ($extBox.Type -ceq 'colr' -or $extBox.Type -ceq 'logs') { continue }
                [void]$entryParts.Add((Copy-ByteRange $stsdPayload $extBox.Start ($extBox.End - $extBox.Start)))
            }
            if ($null -ne $newColr) { [void]$entryParts.Add($newColr) }
            if ($null -ne $newLogs) { [void]$entryParts.Add($newLogs) }
            [void]$outParts.Add((New-QtBox $entry.Type (Join-ByteChunks $entryParts)))
        } else {
            [void]$outParts.Add((Copy-ByteRange $stsdPayload $entry.Start ($entry.End - $entry.Start)))
        }
    }
    return ,(Join-ByteChunks $outParts)
}

function Invoke-QtContainerPatch([string]$metaSourcePath, [string]$inMovPath, [string]$outMovPath, [byte[]]$forcedColr, [byte[]]$forcedLogs, [switch]$ReplaceExistingColor) {
    $srcAtoms = Get-SourceQtAtoms $metaSourcePath
    $useColr = if ($null -ne $forcedColr) { $forcedColr } else { $srcAtoms.Colr }
    $useLogs = if ($null -ne $forcedLogs) { $forcedLogs } else { $srcAtoms.Logs }

    $fin = $null; $fout = $null
    try {
        $fin = [System.IO.File]::Open($inMovPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
        $total = $fin.Length
        $topBoxes = Get-QtTopBoxes $fin $total
        $ftypBox = $null; $moovBox = $null
        $otherBoxes = New-Object 'System.Collections.Generic.List[object]'
        $oldMdatPos = $null
        foreach ($box in $topBoxes) {
            if ($box.Type -ceq 'ftyp' -and $null -eq $ftypBox) { $ftypBox = $box }
            elseif ($box.Type -ceq 'moov' -and $null -eq $moovBox) { $moovBox = $box }
            else {
                if ($box.Type -ceq 'mdat' -and $null -eq $oldMdatPos) { $oldMdatPos = $box.Pos }
                [void]$otherBoxes.Add($box)
            }
        }
        if ($null -eq $ftypBox -or $null -eq $moovBox -or $null -eq $oldMdatPos) {
            throw 'Estructura MOV inesperada.'
        }

        $ftypBytes = New-Object byte[] ([int]$ftypBox.Size)
        [void]$fin.Seek($ftypBox.Pos, 0); Read-ExactBytes $fin $ftypBytes 0 $ftypBytes.Length
        $moovRaw = New-Object byte[] ([int]$moovBox.Size)
        [void]$fin.Seek($moovBox.Pos, 0); Read-ExactBytes $fin $moovRaw 0 $moovRaw.Length

        if ($ReplaceExistingColor) {
            $origFn = ${function:Update-QtStsdVideo}
            ${function:Update-QtStsdVideo} = ${function:Update-QtStsdVideoForce}
            try {
                $patched = Update-QtMoovStructure $moovRaw $moovBox.HdrLen $srcAtoms.Meta $useLogs $useColr
            } finally {
                ${function:Update-QtStsdVideo} = $origFn
            }
        } else {
            $patched = Update-QtMoovStructure $moovRaw $moovBox.HdrLen $srcAtoms.Meta $useLogs $useColr
        }

        $preMdat = [int64]0
        foreach ($box in $otherBoxes) { if ($box.Type -ceq 'mdat') { break }; $preMdat += $box.Size }
        $curMoov = $patched
        for ($iter = 0; $iter -lt 3; $iter++) {
            $newMdatPos = [int64]$ftypBytes.Length + [int64]$curMoov.Length + $preMdat
            $shift = $newMdatPos - $oldMdatPos
            $shiftedMoov = Update-QtChunkOffsets $patched $shift
            if ($shiftedMoov.Length -eq $curMoov.Length) { $curMoov = $shiftedMoov; break }
            $curMoov = $shiftedMoov
        }

        $fout = [System.IO.File]::Open($outMovPath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
        $fout.Write($ftypBytes, 0, $ftypBytes.Length)
        $fout.Write($curMoov, 0, $curMoov.Length)
        $chunkSize = 8 * 1024 * 1024
        $copyBuf = New-Object byte[] $chunkSize
        foreach ($box in $otherBoxes) {
            [void]$fin.Seek($box.Pos, 0)
            $rem = $box.Size
            while ($rem -gt 0) {
                $toRead = if ($rem -lt $chunkSize) { [int]$rem } else { $chunkSize }
                $read = $fin.Read($copyBuf, 0, $toRead)
                if ($read -le 0) { throw 'Fin de archivo inesperado al copiar mdat.' }
                $fout.Write($copyBuf, 0, $read)
                $rem -= $read
            }
        }
    } finally {
        if ($null -ne $fout) { $fout.Dispose() }
        if ($null -ne $fin) { $fin.Dispose() }
    }
}

$script:ffmpeg = Find-FFmpegTool 'ffmpeg'
$script:ffprobe = Find-FFmpegTool 'ffprobe'

$hevcFiles = @(Get-ChildItem -LiteralPath $CarpetaHEVC -Recurse -File -Filter '*_HEVC.mov' |
    Where-Object { $_.Name -notlike '._*' } | Sort-Object FullName)

Write-Host ("Modo: $Modo | Clips encontrados: {0} | Simulacion: $Simulacion" -f $hevcFiles.Count)
$ok = 0; $skipped = 0; $failed = 0

foreach ($h in $hevcFiles) {
    $token = [Guid]::NewGuid().ToString('N')
    $rawTemp = Join-Path $h.DirectoryName ('.' + $h.BaseName + '.' + $token + '.remux.mov')
    $outTemp = Join-Path $h.DirectoryName ('.' + $h.BaseName + '.' + $token + '.patched.mov')
    try {
        $origInfo = Get-ClipInfo $h.FullName
        $ov = $origInfo.streams | Where-Object codec_type -eq 'video' | Select-Object -First 1
        $origRot = ($ov.side_data_list | ForEach-Object { $_.rotation }) -join ''

        if ($Modo -eq 'RestaurarDesdeProRes') {
            $base = $h.BaseName -replace '_HEVC$', ''
            $proresPath = if ($CarpetaProRes) {
                Join-Path $CarpetaProRes ($base + '.mov')
            } else {
                Join-Path (Join-Path $h.Directory.Parent.FullName 'ProRes') ($base + '.mov')
            }
            if (-not (Test-Path -LiteralPath $proresPath -PathType Leaf)) {
                Write-Warning "Sin ProRes correspondiente para $($h.Name) ($proresPath)"
                $skipped++; continue
            }
            if ($Simulacion) {
                Write-Host "[SIMULACION] Restaurar metadatos: $proresPath -> $($h.FullName)"
                continue
            }

            $srcInfo = Get-ClipInfo $proresPath
            Invoke-QtContainerPatch -metaSourcePath $proresPath -inMovPath $h.FullName -outMovPath $outTemp

            $newInfo = Get-ClipInfo $outTemp
            $nv = $newInfo.streams | Where-Object codec_type -eq 'video' | Select-Object -First 1
            if (-not $nv -or $nv.codec_name -ne 'hevc' -or $nv.pix_fmt -ne 'yuv422p10le') { throw 'Video invalido tras parchear.' }
            if ([Math]::Abs([double]$origInfo.format.duration - [double]$newInfo.format.duration) -gt 0.05) { throw 'Duracion modificada.' }
            $srcLoc = $srcInfo.format.tags.'com.apple.quicktime.location.ISO6709'
            if ($srcLoc -and $newInfo.format.tags.'com.apple.quicktime.location.ISO6709' -ne $srcLoc) { throw 'GPS no preservado.' }

            $prItem = Get-Item -LiteralPath $proresPath
            try { [System.IO.File]::SetCreationTimeUtc($outTemp, $prItem.CreationTimeUtc) } catch {}
            [System.IO.File]::SetLastWriteTimeUtc($outTemp, $prItem.LastWriteTimeUtc)
            Remove-Item -LiteralPath $h.FullName -Force
            [System.IO.File]::Move($outTemp, $h.FullName)
            Write-Host "OK (Metadatos restaurados): $($h.FullName)"
            $ok++
        } else {
            # Modo FixBlackmagicRec709
            $origAtoms = Get-SourceQtAtoms $h.FullName
            if ($ov.color_space -eq 'bt2020nc' -and $ov.color_primaries -eq 'bt2020' -and $null -ne $origAtoms.Logs) {
                $skipped++; continue
            }
            if ($SoloConCustomGammaAppleLog -and $origInfo.format.tags.'com.apple.proapps.customgamma' -ne 'com.apple.rec2020.apple-log') {
                Write-Host "OMITIDO (sin customgamma Apple Log): $($h.Name)"
                $skipped++; continue
            }
            if ($Simulacion) {
                Write-Host "[SIMULACION] Rec.709 -> Rec.2020 Apple Log: $($h.FullName)"
                continue
            }

            & $script:ffmpeg -hide_banner -loglevel error -nostdin -y -i $h.FullName `
                -map '0:v:0' -map '0:a?' -map '0:d?' -map_metadata 0 -map_chapters 0 `
                -c copy -bsf:v 'hevc_metadata=colour_primaries=9:transfer_characteristics=2:matrix_coefficients=9' `
                -tag:v hvc1 -movflags +write_colr $rawTemp
            if ($LASTEXITCODE -ne 0) { throw "FFmpeg remux fallo ($LASTEXITCODE)." }

            Invoke-QtContainerPatch -metaSourcePath $h.FullName -inMovPath $rawTemp -outMovPath $outTemp `
                -forcedColr $script:ColrRec2020AppleLog -forcedLogs $script:LogsAppleLog -ReplaceExistingColor
            Remove-Item -LiteralPath $rawTemp -Force

            $newInfo = Get-ClipInfo $outTemp
            $nv = $newInfo.streams | Where-Object codec_type -eq 'video' | Select-Object -First 1
            $newAtoms = Get-SourceQtAtoms $outTemp
            $newRot = ($nv.side_data_list | ForEach-Object { $_.rotation }) -join ''
            if ($nv.color_space -ne 'bt2020nc' -or $nv.color_primaries -ne 'bt2020' -or $null -eq $newAtoms.Logs) {
                throw 'Etiquetas Rec.2020 / logs no aplicadas.'
            }
            if ($origRot -ne $newRot) { throw "Rotacion modificada ($origRot -> $newRot)." }
            if ([Math]::Abs([double]$origInfo.format.duration - [double]$newInfo.format.duration) -gt 0.05) { throw 'Duracion modificada.' }
            if ((@(Get-AudioFormat $origInfo) -join ',') -ne (@(Get-AudioFormat $newInfo) -join ',')) { throw 'Audio modificado.' }

            try { [System.IO.File]::SetCreationTimeUtc($outTemp, $h.CreationTimeUtc) } catch {}
            [System.IO.File]::SetLastWriteTimeUtc($outTemp, $h.LastWriteTimeUtc)
            Remove-Item -LiteralPath $h.FullName -Force
            [System.IO.File]::Move($outTemp, $h.FullName)
            Write-Host "OK (Rec.2020 + Apple Log): $($h.FullName)"
            $ok++
        }
    } catch {
        Write-Warning ("ERROR en {0}: {1}" -f $h.FullName, $_.Exception.Message)
        $failed++
    } finally {
        if (Test-Path -LiteralPath $rawTemp) { Remove-Item -LiteralPath $rawTemp -Force -ErrorAction SilentlyContinue }
        if (Test-Path -LiteralPath $outTemp) { Remove-Item -LiteralPath $outTemp -Force -ErrorAction SilentlyContinue }
    }
}

Write-Host "Resumen -> Actualizados: $ok | Omitidos: $skipped | Errores: $failed"
if ($failed -gt 0) { exit 1 }
exit 0
