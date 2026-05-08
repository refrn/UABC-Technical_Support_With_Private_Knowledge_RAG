$PROJECT_DIR   = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
$DOCS_PATH     = Join-Path $PROJECT_DIR "docs"
$SNAPSHOT_DIR  = Join-Path $PROJECT_DIR "vector_service\snapshots"
$SNAPSHOT_PATH = Join-Path $SNAPSHOT_DIR "docs.snapshot"
$MANIFEST_PATH = Join-Path $SNAPSHOT_DIR "docs.snapshot.json"
$QDRANT_URL    = "http://127.0.0.1:6333"
$COLLECTION    = "docs"
$EMBED_MODEL   = "all-MiniLM-L6-v2"
$VECTOR_SIZE   = 384

New-Item -ItemType Directory -Force -Path $SNAPSHOT_DIR | Out-Null

Write-Host "Verificando coleccion Qdrant '$COLLECTION'..."
try {
    $collectionInfo = Invoke-RestMethod -Uri "$QDRANT_URL/collections/$COLLECTION" -TimeoutSec 10
} catch {
    Write-Host "  [!] No se pudo leer la coleccion '$COLLECTION'. Asegura que Qdrant este corriendo y que la coleccion exista." -ForegroundColor Red
    exit 1
}

$pointsCount = [int]$collectionInfo.result.points_count
if ($pointsCount -le 0) {
    Write-Host "  [!] La coleccion '$COLLECTION' no tiene vectores para exportar." -ForegroundColor Red
    exit 1
}

Write-Host "Creando snapshot en Qdrant..."
$snapshotResp = Invoke-RestMethod -Uri "$QDRANT_URL/collections/$COLLECTION/snapshots" -Method POST -TimeoutSec 120
$remoteSnapshotName = $snapshotResp.result.name
if ([string]::IsNullOrWhiteSpace($remoteSnapshotName)) {
    Write-Host "  [!] Qdrant no devolvio el nombre del snapshot." -ForegroundColor Red
    exit 1
}

Write-Host "Descargando snapshot $remoteSnapshotName..."
Invoke-WebRequest -Uri "$QDRANT_URL/collections/$COLLECTION/snapshots/$remoteSnapshotName" -OutFile $SNAPSHOT_PATH -TimeoutSec 300

$sourceFileCount = 0
if (Test-Path $DOCS_PATH) {
    $sourceFileCount = (Get-ChildItem -Path $DOCS_PATH -File -Recurse | Where-Object { ".txt", ".md", ".pdf" -contains $_.Extension.ToLower() } | Measure-Object).Count
}

$manifest = [ordered]@{
    collection       = $COLLECTION
    embedding_model  = $EMBED_MODEL
    vector_size      = $VECTOR_SIZE
    point_count      = $pointsCount
    source_file_count = $sourceFileCount
    qdrant_snapshot  = $remoteSnapshotName
    snapshot_file    = "docs.snapshot"
    snapshot_bytes   = (Get-Item $SNAPSHOT_PATH).Length
    created_at_utc   = (Get-Date).ToUniversalTime().ToString("o")
}

$manifest | ConvertTo-Json -Depth 5 | Set-Content -Path $MANIFEST_PATH -Encoding UTF8

Write-Host "Snapshot exportado:"
Write-Host "  $SNAPSHOT_PATH"
Write-Host "Manifest actualizado:"
Write-Host "  $MANIFEST_PATH"
