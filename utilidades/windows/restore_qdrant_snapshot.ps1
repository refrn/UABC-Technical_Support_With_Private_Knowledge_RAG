$PROJECT_DIR   = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
$SNAPSHOT_PATH = Join-Path $PROJECT_DIR "vector_service\snapshots\docs.snapshot"
$QDRANT_URL    = "http://127.0.0.1:6333"
$COLLECTION    = "docs"

if (-not (Test-Path $SNAPSHOT_PATH)) {
    Write-Host "  [!] Snapshot no encontrado en $SNAPSHOT_PATH" -ForegroundColor Red
    exit 1
}

try {
    Invoke-RestMethod -Uri "$QDRANT_URL/collections" -TimeoutSec 10 | Out-Null
} catch {
    Write-Host "  [!] Qdrant no esta disponible en $QDRANT_URL" -ForegroundColor Red
    exit 1
}

Write-Host "Restaurando snapshot de Qdrant desde $SNAPSHOT_PATH..."
$curlArgs = @(
    "-sS",
    "-X", "POST",
    "$QDRANT_URL/collections/$COLLECTION/snapshots/upload?priority=snapshot",
    "-F", "snapshot=@$SNAPSHOT_PATH"
)

$restoreOutput = & curl.exe @curlArgs
if ($LASTEXITCODE -ne 0) {
    Write-Host "  [!] Fallo curl al restaurar el snapshot." -ForegroundColor Red
    Write-Host $restoreOutput
    exit 1
}

try {
    $restoreJson = $restoreOutput | ConvertFrom-Json
    if ($restoreJson.status -ne "ok") {
        Write-Host "  [!] Qdrant no reporto status ok al restaurar." -ForegroundColor Red
        Write-Host $restoreOutput
        exit 1
    }
} catch {
    Write-Host "  [!] Respuesta inesperada de Qdrant al restaurar." -ForegroundColor Red
    Write-Host $restoreOutput
    exit 1
}

$collectionInfo = Invoke-RestMethod -Uri "$QDRANT_URL/collections/$COLLECTION" -TimeoutSec 30
$pointsCount = [int]$collectionInfo.result.points_count
if ($pointsCount -le 0) {
    Write-Host "  [!] El snapshot se restauro, pero la coleccion no tiene puntos." -ForegroundColor Red
    exit 1
}

Write-Host "Snapshot restaurado. Vectores disponibles: $pointsCount" -ForegroundColor Green
