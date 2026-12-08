# Plantilla de definicion de lotes para Convertir-Lote.ps1
# Copia este archivo como Ejecutar-Lote.ps1 y adapta tus rutas.
#
# Modos disponibles:
#   - ConservarProRes : crea subcarpeta HEVC\ junto a ProRes\ y mantiene los originales intactos.
#   - SoloHEVC        : convierte, pasa 6 validaciones ffprobe y elimina el ProRes original.

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$Lote,

    [switch]$Simulacion
)

$ErrorActionPreference = 'Stop'

$lotes = @{
    # Ejemplo 1: carpetas mensuales (SoloHEVC libera ~90% de espacio tras verificar cada clip)
    'Lote_01_Mensuales_2025' = @{
        Modo     = 'SoloHEVC'
        Carpetas = @(
            'D:\Videos\2025\Enero',
            'D:\Videos\2025\Febrero',
            'D:\Videos\2025\Marzo'
        )
    }

    # Ejemplo 2: viaje completo conservando ProRes + HEVC
    'Lote_02_Viaje_Ejemplo' = @{
        Modo     = 'ConservarProRes'
        Carpetas = @(
            'D:\Videos\2025\Viajes\Islandia'
        )
    }

    # Ejemplo 3: lote mixto con varios pasos y distintos modos
    'Lote_03_Mixto' = @{
        Pasos = @(
            @{
                Nombre   = 'Lote_03_Viaje_Conservar'
                Modo     = 'ConservarProRes'
                Carpetas = @('D:\Videos\2025\Viajes\Alpes')
            },
            @{
                Nombre   = 'Lote_03_Evento_SoloHEVC'
                Modo     = 'SoloHEVC'
                Carpetas = @('D:\Videos\2025\Evento_Ejemplo')
            }
        )
    }
}

if (-not $lotes.ContainsKey($Lote)) {
    Write-Warning "Lote desconocido: '$Lote'. Lotes disponibles:"
    $lotes.Keys | Sort-Object | ForEach-Object { Write-Host "  - $_" }
    exit 1
}

$cfg = $lotes[$Lote]
$script = Join-Path $PSScriptRoot 'Convertir-Lote.ps1'

$pasos = if ($cfg.ContainsKey('Pasos')) {
    $cfg.Pasos
} else {
    @(
        @{
            Nombre   = $Lote
            Modo     = $cfg.Modo
            Carpetas = $cfg.Carpetas
        }
    )
}

$overallExit = 0
foreach ($paso in $pasos) {
    Write-Host "============================================================"
    Write-Host " Lote: $($paso.Nombre)"
    Write-Host " Modo: $($paso.Modo)"
    Write-Host " Carpetas:"
    foreach ($c in $paso.Carpetas) { Write-Host "   - $c" }
    Write-Host "============================================================"

    $params = @{
        Carpetas   = $paso.Carpetas
        Modo       = $paso.Modo
        NombreLote = $paso.Nombre
    }
    if ($Simulacion) { $params['Simulacion'] = $true }

    & $script @params
    if ($LASTEXITCODE -ne 0) { $overallExit = $LASTEXITCODE }
}

exit $overallExit
