$PROJECT_DIR = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
$VENV_PATH   = Join-Path $PROJECT_DIR "rag_venv\Scripts\Activate.ps1"
$LOG_DIR     = Join-Path $PROJECT_DIR "utilidades\logs"
$REQ_FILE    = Join-Path $PROJECT_DIR "utilidades\requirements.txt"
$DOCS_PATH   = Join-Path $PROJECT_DIR "docs" 
$SNAPSHOT_PATH = Join-Path $PROJECT_DIR "vector_service\snapshots\docs.snapshot"
$RESTORE_SNAPSHOT_SCRIPT = Join-Path $PROJECT_DIR "utilidades\windows\restore_qdrant_snapshot.ps1"
$PYTHON312   = Join-Path $env:LOCALAPPDATA "Programs\Python\Python312\python.exe"
$OLLAMA_DIR  = Join-Path $env:LOCALAPPDATA "Programs\Ollama"
$OLLAMA_EXE  = Join-Path $OLLAMA_DIR "ollama.exe"
$DOCKER_DIR  = Join-Path $env:ProgramFiles "Docker\Docker\resources\bin"

if ((Test-Path $OLLAMA_EXE) -and (($env:Path -split ";") -notcontains $OLLAMA_DIR)) {
    $env:Path = $env:Path.TrimEnd(";") + ";$OLLAMA_DIR"
}

if ((Test-Path (Join-Path $DOCKER_DIR "docker.exe")) -and (($env:Path -split ";") -notcontains $DOCKER_DIR)) {
    $env:Path = $env:Path.TrimEnd(";") + ";$DOCKER_DIR"
}

$LOCAL_TEMP = Join-Path $PROJECT_DIR ".tmp"
if (-not (Test-Path $LOCAL_TEMP)) { New-Item -ItemType Directory -Path $LOCAL_TEMP | Out-Null }
$env:TEMP = $LOCAL_TEMP
$env:TMP = $LOCAL_TEMP
$env:TMPDIR = $LOCAL_TEMP

if (-not (Test-Path $LOG_DIR)) { New-Item -ItemType Directory -Path $LOG_DIR | Out-Null }

Write-Host "`n--- Iniciando Sistema desde: $PROJECT_DIR ---" -ForegroundColor Cyan

if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
    Write-Host "  [!] Docker no encontrado. Por favor abre Docker Desktop." -ForegroundColor Red
    exit 1
}

if (-not (Test-Path $VENV_PATH)) {
    Write-Host "  Creando entorno virtual..." -ForegroundColor Yellow
    if (-not (Test-Path $PYTHON312)) {
        Write-Host "  [!] Python 3.12 no encontrado en $PYTHON312" -ForegroundColor Red
        Write-Host "      Instala Python 3.12 y vuelve a ejecutar este script." -ForegroundColor Red
        exit 1
    }
    Set-Location $PROJECT_DIR
    & "$PYTHON312" -m venv rag_venv
}
& "$VENV_PATH"
Write-Host "  Verificando dependencias..."
python -m pip install -r "$REQ_FILE" --quiet
if ($LASTEXITCODE -ne 0) {
    Write-Host "  [!] No se pudieron instalar las dependencias Python." -ForegroundColor Red
    exit 1
}

Write-Host "`nVerificando Ollama..."
if (-not (Test-Path $OLLAMA_EXE)) {
    Write-Host "  [!] Ollama no encontrado. Instala Ollama desde https://ollama.com/download" -ForegroundColor Red
    exit 1
}

Write-Host "Iniciando Ollama..."
try {
    Invoke-RestMethod -Uri "http://127.0.0.1:11434/api/tags" -TimeoutSec 2 | Out-Null
    Write-Host "  Ollama ya esta corriendo"
} catch {
    Start-Process "$OLLAMA_EXE" -ArgumentList "serve" -WindowStyle Hidden
    Start-Sleep -Seconds 3
}

$models = & "$OLLAMA_EXE" list
if ($models -notmatch "(?m)^gemma2:2b\s") {
    Write-Host "  Descargando gemma2:2b..."
    & "$OLLAMA_EXE" pull gemma2:2b
} else {
    Write-Host "  gemma2:2b ya esta disponible"
}

Write-Host "`nLevantando Qdrant..."
Set-Location $PROJECT_DIR
docker compose up -d
Start-Sleep -Seconds 5

Write-Host "`nVerificando vectores en Qdrant..."
$existingPoints = 0
try {
    $qdrantInfo = Invoke-RestMethod -Uri "http://127.0.0.1:6333/collections/docs" -TimeoutSec 5
    $existingPoints = [int]$qdrantInfo.result.points_count
} catch {
    $existingPoints = 0
}

$shouldIngestDocs = $false
if ($existingPoints -gt 0) {
    Write-Host "  Qdrant ya contiene $existingPoints vectores; se omite restauracion e ingesta." -ForegroundColor Cyan
} elseif (Test-Path $SNAPSHOT_PATH) {
    Write-Host "  Qdrant esta vacio. Restaurando snapshot preprocesado..."
    & "$RESTORE_SNAPSHOT_SCRIPT"
    if ($LASTEXITCODE -ne 0) {
        Write-Host "  [!] No se pudo restaurar el snapshot preprocesado." -ForegroundColor Red
        exit 1
    }
} else {
    Write-Host "  [!] No hay snapshot preprocesado. Se intentara ingestar docs/ despues de iniciar servicios." -ForegroundColor Yellow
    $shouldIngestDocs = $true
}

$services = @(
    @{ name = "vector_service"; port = 5001 },
    @{ name = "llm_service";    port = 5002 },
    @{ name = "gateway";        port = 5000 }
)
$processIds = @()

foreach ($svc in $services) {
    Write-Host "Iniciando $($svc.name)..."
    $proc = Start-Process "python" -ArgumentList "app.py" `
        -WorkingDirectory (Join-Path $PROJECT_DIR $svc.name) `
        -RedirectStandardOutput (Join-Path $LOG_DIR "$($svc.name).log") `
        -RedirectStandardError (Join-Path $LOG_DIR "$($svc.name)_error.log") `
        -WindowStyle Hidden -PassThru
    
    $processIds += $proc.Id
    Start-Sleep -Seconds 3 # Pequeña pausa entre inicios
}

Write-Host "`nVerificando estabilidad del sistema..." -ForegroundColor Cyan
$maxRetries = 6
$ready = $false

for ($i = 1; $i -le $maxRetries; $i++) {
    try {
        Write-Host "  Intento $i de $maxRetries... " -NoNewline
        $resp = Invoke-RestMethod -Uri "http://127.0.0.1:5000/health" -TimeoutSec 10
        if ($resp.status -eq "ok") {
            Write-Host "¡ONLINE!" -ForegroundColor Green
            $ready = $true
            break
        }
    } catch {
        Write-Host "esperando..." -ForegroundColor Gray
        Start-Sleep -Seconds 10
    }
}

if ($shouldIngestDocs -and (Test-Path $DOCS_PATH)) {
    Write-Host "`nIngestando documentos de $DOCS_PATH..."
    $docFiles = Get-ChildItem -Path $DOCS_PATH -File -Recurse | Where-Object { ".txt", ".md", ".pdf" -contains $_.Extension.ToLower() }
    if (-not $docFiles) {
        Write-Host "  [!] No hay documentos .txt, .md o .pdf para ingestar." -ForegroundColor Yellow
    }
    $docFiles | ForEach-Object {
        # Usamos curl.exe nativo para evitar bloqueos de Invoke-RestMethod en archivos
        $result = curl.exe -s -o NUL -w "%{http_code}" -X POST http://127.0.0.1:5000/ingest -F "file=@$($_.FullName)"
        Write-Host "  [$result] $($_.Name)"
    }
} elseif ($shouldIngestDocs) {
    New-Item -ItemType Directory -Path $DOCS_PATH | Out-Null
    Write-Host "  [!] Carpeta docs no existia; fue creada en $DOCS_PATH" -ForegroundColor Yellow
    Write-Host "      Agrega archivos .txt, .md o .pdf ahi y vuelve a ejecutar el script." -ForegroundColor Yellow
}

Write-Host "`n===================================================="
Write-Host "SISTEMA LISTO. Escribe 'salir' para terminar."
Write-Host "====================================================`n"

$MODEL = "fast"
while ($true) {
    $pregunta = Read-Host "Pregunta"
    
    if ($pregunta -eq "salir") { break }
    if ($pregunta -eq "fast" -or $pregunta -eq "quality") {
        $MODEL = $pregunta
        Write-Host "  Modelo cambiado a: $MODEL" -ForegroundColor Cyan
        continue
    }
    if ([string]::IsNullOrWhiteSpace($pregunta)) { continue }

    try {
        $body = @{ question = $pregunta; model = $MODEL } | ConvertTo-Json
        
        # TIMEOUT EXTENDIDO PARA OLLAMA (120 SEGUNDOS)
        $res = Invoke-RestMethod -Uri "http://127.0.0.1:5000/query" `
                                 -Method POST `
                                 -ContentType "application/json" `
                                 -Body $body `
                                 -TimeoutSec 120
        
        Write-Host "`nRespuesta: " -ForegroundColor Green -NoNewline; Write-Host $res.answer
        Write-Host "Fuentes: " -ForegroundColor Gray -NoNewline; Write-Host ($res.fuentes -join ", ") "`n"
    } catch {
        $msg = $_.Exception.Message
        if ($msg -like "*time out*") {
            Write-Host "`n[!] Error: El modelo está tardando mucho en cargar. Intenta de nuevo en 10 segundos." -ForegroundColor Yellow
        } else {
            Write-Host "`n[!] Error de Conexion: $msg" -ForegroundColor Red
            Write-Host "Tip: Revisa utilidades\logs\gateway_error.log" -ForegroundColor Gray
        }
        Write-Host ""
    }
}

# 8. CIERRE DE SERVICIOS
Write-Host "`nCerrando servicios..." -ForegroundColor Yellow
foreach ($id in $processIds) { 
    Stop-Process -Id $id -ErrorAction SilentlyContinue 
}
docker compose down
Write-Host "Adios!" -ForegroundColor Cyan
