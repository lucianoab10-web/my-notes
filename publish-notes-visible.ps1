# ============================================================================
# Publicación de notas para Quartz 5 (Versión Inmune a errores de copiado)
# ============================================================================
# Uso manual:  .\publish-notes-visible.ps1            (queda abierta hasta que presiones Enter)
# Automatico:  .\publish-notes-visible.ps1 -NoPause   (lo usa Sincronizar-y-Publicar.ps1)
# Codigos de salida: 0 = ok (puede haber avisos de PDF sin enlazar), 1 = error, 2 = ya habia otra publicacion en curso
# ============================================================================

param(
    [switch]$NoPause,
    [string]$QuartzRepoDir = 'C:\Users\Luciano\Documents\my-notes-quartz',
    [string]$VaultPath = 'C:\Users\Luciano\Obsidian\my-notes',
    [string]$RclonePath = 'C:\Users\Luciano\Tools\rclone\rclone.exe',
    [string]$RemotePath = 'gdrive:compartidos-varios',
    [string[]]$AdditionalFolders = @('pretrash zone', 'Synthesis', 'Reviews', 'Flashcards'),
    [string]$AdditionalRemoteFolder = '_vault',
    [switch]$PrepareOnly,
    [string]$DriveInventoryPath = '',
    [string]$MineralSourcePath = '',
    [string]$MineralConfigPath = 'C:\Users\Luciano\mineralogy-wiki\mkdocs.yml'
)

$ErrorActionPreference = 'Stop';

# Evita dos publicaciones a la vez (tarea programada + ejecucion manual): una pisaria a la otra.
$mutexPublicar = New-Object System.Threading.Mutex($false, 'Global\PublicarNotasQuartz');
$tengoLock = $false;
try { $tengoLock = $mutexPublicar.WaitOne(0); } catch [System.Threading.AbandonedMutexException] { $tengoLock = $true; }
if (-not $tengoLock) {
    Write-Host 'Ya hay otra publicacion en curso; no hago nada para no pisarla.' -ForegroundColor Yellow;
    $mutexPublicar.Dispose();
    if (-not $NoPause -and [Environment]::UserInteractive -and -not [Console]::IsInputRedirected) { Read-Host -Prompt 'Presiona Enter para salir...' | Out-Null; }
    exit 2;
}

try {

$quartzRepoDir = [System.IO.Path]::GetFullPath($QuartzRepoDir);
$VaultPath = [System.IO.Path]::GetFullPath($VaultPath);
$quartzContentDir = Join-Path -Path $quartzRepoDir -ChildPath 'content';
$quartzConfigPath = Join-Path -Path $quartzRepoDir -ChildPath 'quartz.config.yaml';
$obsidianVault = Join-Path $VaultPath 'compartidos';
if (-not $MineralSourcePath) { $MineralSourcePath = Join-Path $obsidianVault 'second-brain\markdowns'; }
$expectedBaseUrl = 'lucianoab10-web.github.io/my-notes';
if ($DriveInventoryPath -and -not $PrepareOnly) { throw 'Un inventario de prueba solo se admite con -PrepareOnly.'; }
foreach ($folderName in @($AdditionalFolders) + @($AdditionalRemoteFolder)) {
    if ([string]::IsNullOrWhiteSpace($folderName) -or $folderName -match '[/\\:]' -or $folderName.StartsWith('.') -or $folderName -ne $folderName.Trim()) { throw "Nombre de carpeta no valido: $folderName"; }
}
$allowedAdditionalFolders = @('pretrash zone', 'Synthesis', 'Reviews', 'Flashcards');
$canonicalAdditionalFolders = @();
foreach ($folderName in $AdditionalFolders) {
    $canonical = @($allowedAdditionalFolders | Where-Object { $_ -ieq $folderName });
    if ($canonical.Count -ne 1) { throw "La carpeta '$folderName' no pertenece a las cuatro carpetas autorizadas."; }
    $canonicalAdditionalFolders += $canonical[0];
}
$AdditionalFolders = $canonicalAdditionalFolders;
if (@($AdditionalFolders | Select-Object -Unique).Count -ne $AdditionalFolders.Count) { throw 'No se permiten carpetas adicionales repetidas.'; }
if ($AdditionalFolders | Where-Object { $_ -in @('compartidos','personal','clases','clases-pasadas','notas-y-apuntes','sincronizador') }) { throw 'Una carpeta adicional coincide con una seccion reservada.'; }

# Decision de privacidad del usuario: estos PDF de personal/trabajos nunca se enlazan
# en la web, aunque exista un archivo con el mismo nombre en el inventario de Drive.
# Se compara el nombre completo exacto (sin distinguir mayusculas), no un nombre aproximado.
$privatePdfNames = @('int-controles 1-3.pdf', 'Repaso pye certamen 1.pdf');

$clasesOrigen = Join-Path -Path $obsidianVault -ChildPath 'clases';
$clasesPasadasOrigen = Join-Path -Path $clasesOrigen -ChildPath 'clases-pasadas';
$notasOrigen = Join-Path -Path $obsidianVault -ChildPath 'notas-y-apuntes';

$carpetasASincronizar = @(
    [pscustomobject]@{ Nombre = 'clases'; Ruta = $clasesOrigen };
    [pscustomobject]@{ Nombre = 'clases-pasadas'; Ruta = $clasesPasadasOrigen };
    [pscustomobject]@{ Nombre = 'notas-y-apuntes'; Ruta = $notasOrigen }
);
foreach ($folderName in $AdditionalFolders) {
    $carpetasASincronizar += [pscustomobject]@{ Nombre = $folderName; Ruta = (Join-Path $VaultPath $folderName) };
}

if (-not (Test-Path -LiteralPath $quartzRepoDir -PathType Container)) { throw "No se encuentra el repositorio Quartz: $quartzRepoDir"; }
if (-not (Test-Path -LiteralPath $quartzConfigPath -PathType Leaf)) { throw "No se encuentra quartz.config.yaml: $quartzConfigPath"; }
if (-not (Test-Path -LiteralPath $obsidianVault -PathType Container)) { throw "No se encuentra el vault de Obsidian: $obsidianVault"; }
if (-not $DriveInventoryPath -and -not (Test-Path -LiteralPath $RclonePath -PathType Leaf)) { throw "No se encuentra rclone.exe: $RclonePath"; }

foreach ($carpeta in($carpetasASincronizar)) {
    if (-not (Test-Path -LiteralPath $carpeta.Ruta -PathType Container)) {
        throw "No se encuentra la carpeta de Obsidian '$($carpeta.Nombre)': $($carpeta.Ruta)";
    }
}

# Read the current vault directly: Quartz runs before the MkDocs mirror in the
# main chain. This also refreshes names, redirects and heading anchors when the
# Quartz publisher is run on its own. Failure stops before replacing content.
$mineralMapGenerator = Join-Path $quartzRepoDir 'scripts\generate-mineralogy-map.mjs';
if (-not (Test-Path -LiteralPath $mineralMapGenerator -PathType Leaf)) { throw "Falta el generador de conexiones: $mineralMapGenerator"; }
Write-Host 'Actualizando conexiones y redirecciones a Mineralogy Wiki...' -ForegroundColor Cyan;
Push-Location -LiteralPath $quartzRepoDir;
try {
    & node $mineralMapGenerator --source $MineralSourcePath --config $MineralConfigPath --output (Join-Path $quartzRepoDir 'site-data\mineralogy-links.json');
    if ($LASTEXITCODE -ne 0) { throw 'No se pudo actualizar el mapa de Mineralogy Wiki; no se publica.'; }
} finally { Pop-Location; }

Write-Host '1. Obteniendo PDFs y sus IDs de Google Drive...' -ForegroundColor Cyan;

# Quita tildes y simbolos para comparar nombres de forma flexible: "Guía_ Solemne1.pdf" ~ "guia solemne1.pdf"
function Get-NombreLimpio([string]$Nombre) {
    $limpio = $Nombre.ToLowerInvariant();
    $limpio = $limpio -replace '[\u00e1\u00e0\u00e2\u00e4\u00e3\u00e5]', 'a';
    $limpio = $limpio -replace '[\u00e9\u00e8\u00ea\u00eb]', 'e';
    $limpio = $limpio -replace '[\u00ed\u00ec\u00ee\u00ef]', 'i';
    $limpio = $limpio -replace '[\u00f3\u00f2\u00f4\u00f6\u00f5]', 'o';
    $limpio = $limpio -replace '[\u00fa\u00f9\u00fb\u00fc]', 'u';
    $limpio = $limpio -replace '\u00f1', 'n';
    $limpio = $limpio -replace '\u00e7', 'c';
    return ($limpio -replace '[^a-z0-9]', '');
}

$previousOutputEncoding = $null;
$archivosDrive = $null;
$rcloneExitCode = 0;
try {
    # rclone escribe su JSON en UTF-8. Sin esto, Windows PowerShell lo lee con otra pagina de codigos
    # y los nombres con tildes o ñ no coinciden con los de tus notas.
    try { $previousOutputEncoding = [Console]::OutputEncoding; [Console]::OutputEncoding = [System.Text.Encoding]::UTF8; } catch { $previousOutputEncoding = $null; }

    # IMPORTANTE: la salida de rclone va DIRECTO a ConvertFrom-Json, sin envolverla en @(...).
    # En Windows PowerShell 5.1, ConvertFrom-Json entrega la lista completa como UN solo objeto y @(...)
    # la dejaba anidada: todos los archivos de Drive quedaban fundidos en uno y ninguna referencia se resolvia.
    if ($DriveInventoryPath) {
        $archivosDrive = Get-Content -LiteralPath $DriveInventoryPath -Raw -Encoding UTF8 | ConvertFrom-Json;
    } else {
        $archivosDrive = & $RclonePath --log-level ERROR lsjson $RemotePath --files-only --recursive | ConvertFrom-Json;
        $rcloneExitCode = $LASTEXITCODE;
    }
}
catch {
    throw "No pude leer la lista de Drive: $($_.Exception.Message)";
}
finally {
    if ($null -ne $previousOutputEncoding) { try { [Console]::OutputEncoding = $previousOutputEncoding; } catch { } }
}

if ($rcloneExitCode -ne 0) { throw "rclone no pudo listar '$RemotePath' (código $rcloneExitCode)."; }

# Aplanar por si acaso: segun la version de PowerShell la lista puede llegar como un arreglo dentro de otro arreglo
$listaDrive = New-Object System.Collections.Generic.List[object];
foreach ($elemento in @($archivosDrive)) {
    if ($null -eq $elemento) { continue; }
    if ($elemento -is [System.Array]) { foreach ($sub in $elemento) { [void]$listaDrive.Add($sub); } }
    else { [void]$listaDrive.Add($elemento); }
}
if ($listaDrive.Count -eq 0) { throw "rclone no devolvió archivos para '$RemotePath'."; }

$pdfUrlByPath = @{};
$pdfUrlByVaultPath = @{};
$pdfUrlByName = @{};
$duplicatePdfNames = @{};
$pdfUrlByCleanName = @{};
$duplicateCleanNames = @{};
$pdfCount = 0;

foreach ($archivoDrive in($listaDrive)) {
    if ($archivoDrive.Name -and $archivoDrive.ID -and $archivoDrive.Name -match '(?i)\.pdf$') {
        $pdfCount++;
        $urlDrive = "https://drive.google.com/file/d/$($archivoDrive.ID)/view";
        $relativePath = [string]$archivoDrive.Path;
        if ([string]::IsNullOrWhiteSpace($relativePath)) { $relativePath = [string]$archivoDrive.Name; }
        $relativePath = $relativePath.Replace('\', '/').TrimStart('/');
        $pdfUrlByPath[$relativePath] = $urlDrive;
        # Keep both the legacy shared path and an unambiguous vault path.
        if ($relativePath.StartsWith($AdditionalRemoteFolder + '/', [System.StringComparison]::OrdinalIgnoreCase)) {
            $pdfUrlByVaultPath[$relativePath.Substring($AdditionalRemoteFolder.Length + 1)] = $urlDrive;
        } else {
            $pdfUrlByVaultPath['compartidos/' + $relativePath] = $urlDrive;
        }

        $name = [string]$archivoDrive.Name;
        if ($pdfUrlByName.ContainsKey($name)) {
            if ($pdfUrlByName[$name] -ne $urlDrive) {
                $duplicatePdfNames[$name] = $true;
                $pdfUrlByName.Remove($name);
            }
        }
        elseif (-not $duplicatePdfNames.ContainsKey($name)) {
            $pdfUrlByName[$name] = $urlDrive;
        }

        $nombreLimpio = Get-NombreLimpio $name;
        if ($nombreLimpio) {
            if ($pdfUrlByCleanName.ContainsKey($nombreLimpio)) {
                if ($pdfUrlByCleanName[$nombreLimpio] -ne $urlDrive) {
                    $duplicateCleanNames[$nombreLimpio] = $true;
                    $pdfUrlByCleanName.Remove($nombreLimpio);
                }
            }
            elseif (-not $duplicateCleanNames.ContainsKey($nombreLimpio)) {
                $pdfUrlByCleanName[$nombreLimpio] = $urlDrive;
            }
        }
    }
}

if ($pdfCount -eq 0) { throw "No se encontró ningún PDF en '$RemotePath'. Revisa rclone."; }
Write-Host "   Encontrados $pdfCount PDF(s), incluyendo subcarpetas." -ForegroundColor Gray;

# Mapa exacto de todas las copias de Drive. Las rutas ambiguas se excluyen.
$driveUrlByPath = @{};
$ambiguousDrivePaths = @{};
foreach ($archivoDrive in $listaDrive) {
    if (-not $archivoDrive.ID) { continue; }
    $drivePath = [string]$archivoDrive.Path;
    if ([string]::IsNullOrWhiteSpace($drivePath)) { $drivePath = [string]$archivoDrive.Name; }
    $drivePath = $drivePath.Replace('\', '/').TrimStart('/');
    if ([string]::IsNullOrWhiteSpace($drivePath)) { continue; }
    $driveUrl = "https://drive.google.com/file/d/$($archivoDrive.ID)/view";
    if ($driveUrlByPath.ContainsKey($drivePath) -and $driveUrlByPath[$drivePath] -ne $driveUrl) {
        $ambiguousDrivePaths[$drivePath] = $true;
        $driveUrlByPath.Remove($drivePath);
    } elseif (-not $ambiguousDrivePaths.ContainsKey($drivePath)) {
        $driveUrlByPath[$drivePath] = $driveUrl;
    }
}
Write-Host '2. Limpiando directorio content antiguo...' -ForegroundColor Cyan;
$resolvedContent = [System.IO.Path]::GetFullPath($quartzContentDir);
if ($resolvedContent -ne [System.IO.Path]::GetFullPath((Join-Path $quartzRepoDir 'content')) -or -not $resolvedContent.StartsWith($quartzRepoDir.TrimEnd('\','/') + [System.IO.Path]::DirectorySeparatorChar, [System.StringComparison]::OrdinalIgnoreCase)) { throw 'La limpieza debe permanecer dentro de content del repositorio Quartz.'; }
if (Test-Path -LiteralPath $quartzContentDir -PathType Container) {
    Get-ChildItem -LiteralPath $quartzContentDir -Force | Remove-Item -Recurse -Force;
} else {
    New-Item -ItemType Directory -Path $quartzContentDir -Force | Out-Null;
}

Write-Host '3. Copiando carpetas de Obsidian a Quartz...' -ForegroundColor Cyan;
$clasesDestino = Join-Path -Path $quartzContentDir -ChildPath 'clases';
New-Item -ItemType Directory -Path $clasesDestino -Force | Out-Null;
Get-ChildItem -LiteralPath $clasesOrigen -Force |
    Where-Object { $_.Name -ne 'clases-pasadas' } |
    ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination $clasesDestino -Recurse -Force; };

Copy-Item -LiteralPath $clasesPasadasOrigen -Destination $quartzContentDir -Recurse -Force;
Copy-Item -LiteralPath $notasOrigen -Destination $quartzContentDir -Recurse -Force;
foreach ($folderName in $AdditionalFolders) {
    Copy-Item -LiteralPath (Join-Path $VaultPath $folderName) -Destination $quartzContentDir -Recurse -Force;
}

# Relate every published note to its original location, before rewriting links.
$sourceNoteByContent = @{};
foreach ($section in $carpetasASincronizar) {
    $sectionContent = Join-Path $quartzContentDir $section.Nombre;
    foreach ($note in @(Get-ChildItem -LiteralPath $sectionContent -Filter '*.md' -File -Recurse)) {
        $relative = $note.FullName.Substring($sectionContent.Length).TrimStart('\','/');
        $sourceNoteByContent[$note.FullName] = Join-Path $section.Ruta $relative;
    }
}

# Las paginas informativas de OAuth viven fuera de content para conservarlas
# cuando la publicacion regenera las notas. No se modifica el vault de Obsidian.
$syncInfoSource = Join-Path $quartzRepoDir 'site-pages\sincronizador';
if (Test-Path -LiteralPath $syncInfoSource -PathType Container) {
    $syncInfoDestination = Join-Path $quartzContentDir 'sincronizador';
    New-Item -ItemType Directory -Path $syncInfoDestination -Force | Out-Null;
    foreach ($syncInfoPage in @('index.md', 'privacidad.md')) {
        $syncInfoPageSource = Join-Path $syncInfoSource $syncInfoPage;
        if (-not (Test-Path -LiteralPath $syncInfoPageSource -PathType Leaf)) { throw "Falta la pagina informativa de OAuth: $syncInfoPage"; }
        Copy-Item -LiteralPath $syncInfoPageSource -Destination (Join-Path $syncInfoDestination $syncInfoPage) -Force;
    }
}

Write-Host '4. Autogenerando el Índice Histórico (index.md)...' -ForegroundColor Cyan;
$indexContent = "# Índice de Apuntes`n`n";

$indexContent += "## Ramos Activos`n";
$clasesPath = Join-Path -Path $quartzContentDir -ChildPath 'clases';
if (Test-Path -LiteralPath $clasesPath) {
    foreach ($archivo in(Get-ChildItem -LiteralPath $clasesPath -Filter '*.md' -File)) {
        if ($archivo.BaseName -ne 'index') {$indexContent += "- [[$($archivo.BaseName)]]`n"; }
    }
}

$indexContent += "`n## Ramos Pasados`n";
$pasadasPath = Join-Path -Path $quartzContentDir -ChildPath 'clases-pasadas';
if (Test-Path -LiteralPath $pasadasPath) {
    foreach ($archivo in(Get-ChildItem -LiteralPath $pasadasPath -Filter '*.md' -File)) {
        if ($archivo.BaseName -ne 'index') { $indexContent += "- [[clases-pasadas/$($archivo.BaseName)]]`n"; }
    }
}

$indexContent += "`n## Compartidos y Otros Apuntes`n";
$notasPath = Join-Path -Path $quartzContentDir -ChildPath 'notas-y-apuntes';
if (Test-Path -LiteralPath $notasPath) {
    foreach ($archivo in(Get-ChildItem -LiteralPath $notasPath -Filter '*.md' -File)) {
        if ($archivo.BaseName -ne 'index') {$indexContent += "- [[notas-y-apuntes/$($archivo.BaseName)]]`n"; }
    }
}
foreach ($folderName in $AdditionalFolders) {
    $indexContent += "`n## $folderName`n- [[$folderName/index|Ver $folderName]]`n";
}
$indexContent += "`n## Copias en Google Drive`n- [[Archivos en Drive|Abrir lista de archivos publicados con copia en Drive]]`n";
[System.IO.File]::WriteAllText((Join-Path -Path $quartzContentDir -ChildPath 'index.md'), $indexContent, [System.Text.UTF8Encoding]::new($false));

Write-Host '5. Convirtiendo enlaces PDF a Google Drive...' -ForegroundColor Cyan;

# Busca un PDF de la nota en la lista de Drive. Orden: ruta exacta, nombre exacto, nombre aproximado.
# Si el nombre se repite en Drive (o hay varios parecidos) NO adivina: lo deja sin enlazar y lo avisa.
function Resolve-PdfUrl([string]$Target, [string]$SourceNote = '', [switch]$RequireExactVaultPath) {
    $normalizado = [Uri]::UnescapeDataString($Target).Replace('\', '/');
    $normalizado = ($normalizado -split '#', 2)[0].Trim('<','>');
    $normalizado = ($normalizado -replace '^\./', '').TrimStart('/');
    $nombre = [System.IO.Path]::GetFileName($normalizado);
    $resultado = @{ Url = $null; Aproximado = $false; Motivo = 'no esta en Drive'; Privado = $false };

    if ($privatePdfNames -contains $nombre) {
        $resultado.Privado = $true;
        $resultado.Motivo = 'archivo privado';
        return $resultado;
    }

    if ($RequireExactVaultPath) {
        if ($pdfUrlByVaultPath.ContainsKey($normalizado)) { $resultado.Url = $pdfUrlByVaultPath[$normalizado]; }
        else { $resultado.Motivo = 'falta la copia exacta de esta carpeta en Drive'; }
        return $resultado;
    }

    # Resolve against the source note first, so ../ and same-name PDFs in
    # different sections keep their own Drive IDs.
    if ($SourceNote) {
        foreach ($baseFolder in @((Split-Path -Parent $SourceNote), $VaultPath, $obsidianVault)) {
            try {
                $candidate = [System.IO.Path]::GetFullPath((Join-Path $baseFolder $normalizado));
                if ($candidate.StartsWith($VaultPath.TrimEnd('\','/') + [System.IO.Path]::DirectorySeparatorChar, [System.StringComparison]::OrdinalIgnoreCase)) {
                    $vaultRelative = $candidate.Substring($VaultPath.Length).TrimStart('\','/').Replace('\','/');
                    if ($pdfUrlByVaultPath.ContainsKey($vaultRelative)) { $resultado.Url = $pdfUrlByVaultPath[$vaultRelative]; return $resultado; }
                }
            } catch { }
        }
    }
    if ($pdfUrlByVaultPath.ContainsKey($normalizado)) { $resultado.Url = $pdfUrlByVaultPath[$normalizado]; return $resultado; }
    if ($pdfUrlByPath.ContainsKey($normalizado)) { $resultado.Url = $pdfUrlByPath[$normalizado]; return $resultado; }
    if ($duplicatePdfNames.ContainsKey($nombre)) { $resultado.Motivo = 'nombre repetido en Drive: pon la ruta en el enlace'; return $resultado; }
    if ($pdfUrlByName.ContainsKey($nombre)) { $resultado.Url = $pdfUrlByName[$nombre]; return $resultado; }

    $limpio = Get-NombreLimpio $nombre;
    if ($limpio) {
        if ($duplicateCleanNames.ContainsKey($limpio)) { $resultado.Motivo = 'varios archivos de Drive con nombre parecido'; return $resultado; }
        if ($pdfUrlByCleanName.ContainsKey($limpio)) { $resultado.Url = $pdfUrlByCleanName[$limpio]; $resultado.Aproximado = $true; return $resultado; }
    }
    return $resultado;
}

function Get-MarkdownLink([string]$Label, [string]$Path) {
    $encoded = (($Path.Replace('\','/') -split '/') | ForEach-Object { [Uri]::EscapeDataString($_) }) -join '/';
    # Quartz decodes with decodeURI, which deliberately keeps reserved escapes.
    # Leave safe path characters literal so a comma becomes ',' in both slugs,
    # rather than a filename slug containing the text '-percent2c-'.
    foreach ($character in @(',', ';', '=', '$', '@', '+', '&', ':')) {
        $encoded = $encoded.Replace([Uri]::EscapeDataString($character), $character);
    }
    return '[' + $Label.Replace('[','\[').Replace(']','\]') + '](' + $encoded + ')';
}

# Give loose PDFs a visible entry as well as rewriting links from notes.
$additionalPdfLinks = 0;
foreach ($folderName in $AdditionalFolders) {
    $sourceFolder = Join-Path $VaultPath $folderName;
    $destinationFolder = Join-Path $quartzContentDir $folderName;
    $folderLines = @('---', ('title: "' + $folderName.Replace('"','\"') + '"'), '---', '', "# $folderName", '', '## Notas', '');
    $attachments = @();
    foreach ($entry in @(Get-ChildItem -LiteralPath $sourceFolder -File -Recurse | Sort-Object FullName)) {
        $relative = $entry.FullName.Substring($sourceFolder.Length).TrimStart('\','/').Replace('\','/');
        if ($entry.Extension -ieq '.md') {
            if ($relative -ine 'index.md') { $folderLines += '- ' + (Get-MarkdownLink $entry.BaseName ($folderName + '/' + $relative)); }
        } elseif ($entry.Extension -ieq '.pdf') {
            $resolution = Resolve-PdfUrl ($folderName + '/' + $relative) -RequireExactVaultPath;
            if ($resolution.Privado) { continue; }
            if (-not $resolution.Url) { throw "No se publica: el PDF '$folderName/$relative' aun no tiene una copia identificada en Drive. Ejecuta primero Sincronizar-y-Publicar.ps1."; }
            $attachments += '- [' + $entry.BaseName.Replace('[','\[').Replace(']','\]') + ' — Abrir PDF en Drive](' + $resolution.Url + ')';
            $additionalPdfLinks++;
        } else {
            $attachments += '- ' + (Get-MarkdownLink $entry.Name ($folderName + '/' + $relative));
        }
    }
    if ($attachments.Count) { $folderLines += @('', '## Archivos', '') + $attachments; }
    $sourceIndex = Join-Path $sourceFolder 'index.md';
    $folderIndex = Join-Path $destinationFolder 'index.md';
    if (Test-Path -LiteralPath $sourceIndex -PathType Leaf) {
        # Preserve a user's index and append only the generated file listing.
        $folderText = [System.IO.File]::ReadAllText($sourceIndex) + "`n`n## Archivos de esta carpeta`n`n" + (($folderLines | Select-Object -Skip 8) -join "`n");
    } else { $folderText = $folderLines -join "`n"; }
    [System.IO.File]::WriteAllText($folderIndex, $folderText, [System.Text.UTF8Encoding]::new($false));
}

$assetRoots = @($obsidianVault) + @($AdditionalFolders | ForEach-Object { Join-Path $VaultPath $_ });
$assetFiles = @();
$imageExtensions = @('.png','.jpg','.jpeg','.gif','.svg','.webp','.avif','.heic','.heif');
foreach ($assetRoot in $assetRoots) {
    $assetFiles += @(Get-ChildItem -LiteralPath $assetRoot -File -Recurse | Where-Object { $imageExtensions -contains $_.Extension.ToLowerInvariant() });
}
function Resolve-ImageAsset([string]$Target, [string]$SourceNote) {
    if ($Target -match '^(?i:https?://|data:|//)') { return $null; }
    $targetPath = ([Uri]::UnescapeDataString($Target.Trim('<','>')) -split '#', 2)[0].Replace('\','/');
    $candidates = @();
    foreach ($baseFolder in @((Split-Path -Parent $SourceNote), $VaultPath, $obsidianVault)) {
        if (-not $baseFolder) { continue; }
        try {
            $fullPath = [System.IO.Path]::GetFullPath((Join-Path $baseFolder $targetPath));
            $allowed = @($assetRoots | Where-Object { $fullPath.StartsWith($_.TrimEnd('\','/') + [System.IO.Path]::DirectorySeparatorChar, [System.StringComparison]::OrdinalIgnoreCase) }).Count -gt 0;
            if ($allowed -and (Test-Path -LiteralPath $fullPath -PathType Leaf)) { $candidates = @($fullPath); break; }
        } catch { }
    }
    if (-not $candidates.Count) {
        $fileName = [System.IO.Path]::GetFileName($targetPath);
        $candidates = @($assetFiles | Where-Object Name -IEQ $fileName | Select-Object -ExpandProperty FullName -Unique);
    }
    if ($candidates.Count -ne 1) { return $null; }
    $vaultRelative = $candidates[0].Substring($VaultPath.Length).TrimStart('\','/').Replace('\','/');
    $publishedPath = $vaultRelative;
    if (-not (Test-Path -LiteralPath (Join-Path $quartzContentDir $publishedPath) -PathType Leaf)) {
        $publishedPath = 'assets/vault/' + $vaultRelative;
        $assetDestination = Join-Path $quartzContentDir $publishedPath;
        New-Item -ItemType Directory -Path (Split-Path -Parent $assetDestination) -Force | Out-Null;
        Copy-Item -LiteralPath $candidates[0] -Destination $assetDestination -Force;
    }
    return $publishedPath;
}

$unresolvedPdfLinks = [System.Collections.Generic.List[string]]::new();
$enlacesResueltos = 0;
$enlacesAproximados = 0;
$enlacesPrivados = 0;
$wikilinkPattern = '(?i)!?\[\[(?<target>[^\]|#]+\.pdf(?:#[^\]|]+)?)(?:\|(?<alias>[^\]]+))?\]\]';
$markdownPdfPattern = '(?i)!?\[(?<label>[^\]]+)\]\((?<target>(?!https?://|mailto:)(?:<[^<>\r\n]+\.pdf(?:#[^<>\r\n]*)?>|(?:[^()\r\n]|\([^()\r\n]*\))+?\.pdf(?:#[^\s)]*)?))(?:\s+"[^"]*")?\)';
$wikiImagePattern = '(?i)!\[\[(?<target>[^\]|#]+\.(?:png|jpe?g|gif|svg|webp|avif|heic|heif))(?:\|(?<alias>[^\]]+))?\]\]';
$markdownImagePattern = '(?i)!\[(?<label>[^\]]*)\]\((?<target>(?!https?://|data:)(?:<[^<>\r\n]+\.(?:png|jpe?g|gif|svg|webp|avif|heic|heif)>|(?:[^()\r\n]|\([^()\r\n]*\))+?\.(?:png|jpe?g|gif|svg|webp|avif|heic|heif)))(?:\s+"[^"]*")?\)';

foreach ($archivo in(Get-ChildItem -LiteralPath $quartzContentDir -Filter '*.md' -File -Recurse)) {
    $contenido = [System.IO.File]::ReadAllText($archivo.FullName, [System.Text.Encoding]::UTF8);
    $original = $contenido;
    $sourceNote = $sourceNoteByContent[$archivo.FullName];

    if ($sourceNote) {
        # Some generated notes contain placeholders such as (imagen:3), with
        # no actual image file. Keep the description visible without a broken
        # image or a made-up asset. Only the publication copy is changed.
        $contenido = [regex]::Replace($contenido, '(?i)!\[(?<description>[^\]]*)\]\(imagen:(?<number>\d+)\)', {
            param($placeholder)
            '**Imagen pendiente:** ' + $placeholder.Groups['description'].Value + ' (referencia imagen:' + $placeholder.Groups['number'].Value + ')';
        });
        foreach ($imageMatch in [regex]::Matches($contenido, $wikiImagePattern)) {
            $assetPath = Resolve-ImageAsset $imageMatch.Groups['target'].Value $sourceNote;
            if ($assetPath) {
                $aliasPart = if ($imageMatch.Groups['alias'].Success) { '|' + $imageMatch.Groups['alias'].Value } else { '' };
                $contenido = $contenido.Replace($imageMatch.Value, '![[' + $assetPath + $aliasPart + ']]');
            }
        }
        foreach ($imageMatch in [regex]::Matches($contenido, $markdownImagePattern)) {
            $assetPath = Resolve-ImageAsset $imageMatch.Groups['target'].Value $sourceNote;
            if ($assetPath) { $contenido = $contenido.Replace($imageMatch.Value, '!' + (Get-MarkdownLink $imageMatch.Groups['label'].Value $assetPath)); }
        }
    }

    foreach ($m in [regex]::Matches($contenido, $wikilinkPattern)) {
        $target = $m.Groups['target'].Value.Trim();
        $resultado = Resolve-PdfUrl $target $sourceNote;
        if ($resultado.Privado) {
            $alias = $m.Groups['alias'].Value.Trim();
            if ([string]::IsNullOrWhiteSpace($alias)) { $alias = [System.IO.Path]::GetFileName([Uri]::UnescapeDataString($target).Replace('\', '/')); }
            $contenido = $contenido.Replace($m.Value, "$alias (archivo privado)");
            $enlacesPrivados++;
            continue;
        }
        if ($resultado.Url) {
            $alias = $m.Groups['alias'].Value.Trim();
            if ([string]::IsNullOrWhiteSpace($alias)) { $alias = [System.IO.Path]::GetFileName($target.Replace('\', '/')); }
            $contenido = $contenido.Replace($m.Value, "[$alias ↗ Abrir en Drive]($($resultado.Url))");
            $enlacesResueltos++;
            if ($resultado.Aproximado) { $enlacesAproximados++; }
        }
        else {
            [void]$unresolvedPdfLinks.Add("$($archivo.FullName) :: $target ($($resultado.Motivo))");
        }
    }

    foreach ($m in [regex]::Matches($contenido, $markdownPdfPattern)) {
        $target = $m.Groups['target'].Value.Trim();
        $resultado = Resolve-PdfUrl $target $sourceNote;
        if ($resultado.Privado) {
            $label = $m.Groups['label'].Value.Trim();
            $contenido = $contenido.Replace($m.Value, "$label (archivo privado)");
            $enlacesPrivados++;
            continue;
        }
        if ($resultado.Url) {
            $label = $m.Groups['label'].Value.Trim();
            if ($label -notmatch '(?i)abrir en drive') { $label = "$label ↗ Abrir en Drive"; }
            $contenido = $contenido.Replace($m.Value, "[$label]($($resultado.Url))");
            $enlacesResueltos++;
            if ($resultado.Aproximado) { $enlacesAproximados++; }
        }
        else {
            [void]$unresolvedPdfLinks.Add("$($archivo.FullName) :: $target ($($resultado.Motivo))");
        }
    }

    if ($contenido -ne $original) {
        [System.IO.File]::WriteAllText($archivo.FullName, $contenido, [System.Text.UTF8Encoding]::new($false));
    }
}

Write-Host "   $enlacesResueltos enlace(s) a PDF convertidos a Drive." -ForegroundColor Gray;
Write-Host "   $additionalPdfLinks PDF(s) incluidos en los indices de las nuevas carpetas." -ForegroundColor Gray;
if ($enlacesPrivados -gt 0) { Write-Host "   $enlacesPrivados referencia(s) privadas mostradas solo como texto (archivo privado)." -ForegroundColor Gray; }
if ($enlacesAproximados -gt 0) { Write-Host "   ($enlacesAproximados se resolvieron por nombre aproximado: sin tildes ni simbolos)" -ForegroundColor Gray; }

if ($unresolvedPdfLinks.Count -gt 0) {
    $uniqueUnresolved = @($unresolvedPdfLinks | Sort-Object -Unique);
    Write-Host "AVISO: $($uniqueUnresolved.Count) referencia(s) PDF no se pudieron enlazar a Drive. Quedan sin convertir, pero el sitio se publica igual:" -ForegroundColor Yellow;
    foreach ($item in($uniqueUnresolved | Select-Object -First 30)) { Write-Host "   - $item" -ForegroundColor Yellow; }
    if ($uniqueUnresolved.Count -gt 30) { Write-Host "   ... y $($uniqueUnresolved.Count - 30) mas." -ForegroundColor Yellow; }
}

# Freno SOLO para el caso catastrofico: si ninguna referencia se pudo enlazar, algo falla al leer la lista de Drive.
# Las referencias privadas se cuentan aparte y no participan en este freno ni en los avisos de PDF ausentes.
$totalReferencias = $enlacesResueltos + $unresolvedPdfLinks.Count;
if ($enlacesResueltos -eq 0 -and $totalReferencias -ge 5) {
    throw "Ninguna de las $totalReferencias referencias a PDF coincidio con los $pdfCount PDF de Drive. Probablemente falla la lectura de la lista de Drive; no se publica para no romper los enlaces del sitio.";
}

Write-Host '   Generando lista de copias de los archivos publicados en Drive...' -ForegroundColor Cyan;
$drivePageLines = New-Object System.Collections.Generic.List[string];
[void]$drivePageLines.Add('---');
[void]$drivePageLines.Add('title: "Archivos en Drive"');
[void]$drivePageLines.Add('---');
[void]$drivePageLines.Add('');
[void]$drivePageLines.Add('# Copias de archivos publicados en Google Drive');
[void]$drivePageLines.Add('');
[void]$drivePageLines.Add('Solo se incluyen páginas y archivos que ya aparecen enlazados en Quartz.');
[void]$drivePageLines.Add('');
[void]$drivePageLines.Add('## Copias de las páginas publicadas');
[void]$drivePageLines.Add('');
[void]$drivePageLines.Add('| Página en Quartz | Copia en Drive |');
[void]$drivePageLines.Add('|---|---|');
$driveNoteLinks = 0;
$driveNoteMissing = 0;
$vaultPrefix = $VaultPath.TrimEnd('\','/') + [System.IO.Path]::DirectorySeparatorChar;
foreach ($contentPath in @($sourceNoteByContent.Keys | Sort-Object)) {
    $sourceNote = [System.IO.Path]::GetFullPath([string]$sourceNoteByContent[$contentPath]);
    if (-not $sourceNote.StartsWith($vaultPrefix, [System.StringComparison]::OrdinalIgnoreCase)) { continue; }
    $vaultRelative = $sourceNote.Substring($VaultPath.Length).TrimStart('\','/').Replace('\','/');
    $remoteCandidates = New-Object System.Collections.Generic.List[string];
    if ($vaultRelative.StartsWith('compartidos/', [System.StringComparison]::OrdinalIgnoreCase)) {
        $sharedRelative = $vaultRelative.Substring('compartidos/'.Length);
        [void]$remoteCandidates.Add($sharedRelative);
        if ($sharedRelative.StartsWith('clases/clases-pasadas/', [System.StringComparison]::OrdinalIgnoreCase)) {
            [void]$remoteCandidates.Add('clases-pasadas/' + $sharedRelative.Substring('clases/clases-pasadas/'.Length));
        }
    } else {
        [void]$remoteCandidates.Add($AdditionalRemoteFolder + '/' + $vaultRelative);
        [void]$remoteCandidates.Add($vaultRelative);
    }
    $remoteCandidate = $null;
    foreach ($candidate in $remoteCandidates) {
        if (-not $ambiguousDrivePaths.ContainsKey($candidate) -and $driveUrlByPath.ContainsKey($candidate)) { $remoteCandidate = $candidate; break; }
    }
    if (-not $remoteCandidate) {
        $driveNoteMissing++;
        continue;
    }
    $publishedPath = $contentPath.Substring($quartzContentDir.Length).TrimStart('\','/').Replace('\','/');
    $safeLabel = $publishedPath.Replace('|','\|').Replace('[','\[').Replace(']','\]');
    $encodedPath = @($publishedPath.Split('/') | ForEach-Object { [Uri]::EscapeDataString($_) }) -join '/';
    $publishedLink = '[' + $safeLabel + '](' + $encodedPath + ')';
    [void]$drivePageLines.Add('| ' + $publishedLink + ' | [Abrir copia en Drive](' + $driveUrlByPath[$remoteCandidate] + ') |');
    $driveNoteLinks++;
}
[void]$drivePageLines.Add('');
[void]$drivePageLines.Add('## Archivos de Drive enlazados desde Quartz');
[void]$drivePageLines.Add('');
[void]$drivePageLines.Add('| Archivo | Enlace directo |');
[void]$drivePageLines.Add('|---|---|');
$driveLinksByUrl = @{};
$driveLinkPattern = '\[(?<label>[^\]\r\n]+)\]\((?<url>https://drive\.google\.com/[^)\s]+)\)';
foreach ($publishedMarkdown in @(Get-ChildItem -LiteralPath $quartzContentDir -Filter '*.md' -File -Recurse)) {
    $publishedText = [System.IO.File]::ReadAllText($publishedMarkdown.FullName, [System.Text.Encoding]::UTF8);
    foreach ($driveMatch in [regex]::Matches($publishedText, $driveLinkPattern)) {
        $url = $driveMatch.Groups['url'].Value;
        $label = $driveMatch.Groups['label'].Value.Trim();
        $label = [regex]::Replace($label, '(?i)\s*↗?\s*Abrir(?: PDF)? en Drive\s*', '').Trim();
        if ([string]::IsNullOrWhiteSpace($label)) { $label = 'Archivo en Google Drive'; }
        if (-not $driveLinksByUrl.ContainsKey($url)) { $driveLinksByUrl[$url] = $label; }
    }
}
foreach ($url in @($driveLinksByUrl.Keys | Sort-Object)) {
    $safeLabel = ([string]$driveLinksByUrl[$url]).Replace('|','\|').Replace('[','\[').Replace(']','\]');
    [void]$drivePageLines.Add('| ' + $safeLabel + ' | [Abrir en Drive](' + $url + ') |');
}
$drivePagePath = Join-Path $quartzContentDir 'Archivos en Drive.md';
[System.IO.File]::WriteAllText($drivePagePath, ($drivePageLines -join "`n") + "`n", [System.Text.UTF8Encoding]::new($false));
Write-Host "   $driveNoteLinks copia(s) de páginas y $($driveLinksByUrl.Count) archivo(s) enlazado(s) listados en Drive." -ForegroundColor Gray;
if ($driveNoteMissing -gt 0) { Write-Host "   $driveNoteMissing página(s) publicada(s) no tienen una copia de Drive con ruta exacta; se omitieron." -ForegroundColor Yellow; }
Write-Host '6. Ajustando configuración de Quartz / Explorer...' -ForegroundColor Cyan;
$configText = [System.IO.File]::ReadAllText($quartzConfigPath, [System.Text.Encoding]::UTF8);
$configNewline = if ($configText.Contains("`r`n")) { "`r`n" } else { "`n" };

$baseUrlPattern = '(?m)^([ \t]*baseUrl:[ \t]*)[^\r\n]*';
if ([regex]::IsMatch($configText, $baseUrlPattern)) { $configText = ([regex]::new($baseUrlPattern)).Replace($configText, ('${1}' + $expectedBaseUrl), 1); }

$explorerHeadPattern = '(?m)^(?<indent>[ \t]*)-\s*source:\s*["'']@quartz-community/explorer["''][ \t]*\r?\n(?<childIndent>[ \t]+)enabled:\s*true[ \t]*\r?\n';
$explorerMatch = [regex]::Match($configText,$explorerHeadPattern);
if ($explorerMatch.Success) {$restStart = $explorerMatch.Index +$explorerMatch.Length;
    $restText = $configText.Substring($restStart);
    $nextPlugin = [regex]::Match($restText, '(?m)^[ \t]*-\s*source:');
    $blockEnd = if ($nextPlugin.Success) { $restStart +$nextPlugin.Index } else { $configText.Length };$explorerBlock = $configText.Substring($explorerMatch.Index, $blockEnd -$explorerMatch.Index);

    if ($explorerBlock -notmatch '(?m)^[ \t]*options:') {
        $indent =$explorerMatch.Groups['childIndent'].Value;
        $optionsText = @(($indent + 'options:'), ($indent + '  title: Explorer'), ($indent + '  folderClickBehavior: link'), ($indent + '  folderDefaultState: open'), ($indent + '  useSavedState: false')) -join $configNewline;
        $insertion =$explorerMatch.Value + $optionsText +$configNewline;
        $configText =$configText.Substring(0, $explorerMatch.Index) +$insertion + $configText.Substring($restStart);
    } else {
        $explorerBlockUpdated =$explorerBlock;
        $folderStatePattern = '(?m)^([ \t]*folderDefaultState:[ \t]*)[^\r\n]*';
        $savedStatePattern = '(?m)^([ \t]*useSavedState:[ \t]*)[^\r\n]*';
        if ([regex]::IsMatch($explorerBlockUpdated, $folderStatePattern)) { $explorerBlockUpdated = ([regex]::new($folderStatePattern)).Replace($explorerBlockUpdated, '${1}open', 1); }
        if ([regex]::IsMatch($explorerBlockUpdated, $savedStatePattern)) { $explorerBlockUpdated = ([regex]::new($savedStatePattern)).Replace($explorerBlockUpdated, '${1}false', 1); }
        $configText =$configText.Substring(0, $explorerMatch.Index) +$explorerBlockUpdated + $configText.Substring($blockEnd);
    }
}
[System.IO.File]::WriteAllText($quartzConfigPath, $configText, [System.Text.UTF8Encoding]::new($false));

Write-Host '7. Eliminando archivos PDF físicos para no saturar GitHub...' -ForegroundColor Cyan;
Get-ChildItem -LiteralPath $quartzContentDir -Filter '*.pdf' -File -Recurse | Remove-Item -Force;

if ($PrepareOnly) {
    Write-Host 'Contenido preparado y comprobado. -PrepareOnly no ejecuta git ni publica en Internet.' -ForegroundColor Green;
    return;
}

Write-Host '8. Subiendo a GitHub...' -ForegroundColor Cyan;
Set-Location -LiteralPath $quartzRepoDir;

# Corre git sin que sus mensajes (que salen por stderr) se confundan con errores de PowerShell.
# Deja el codigo de salida en $script:CodigoGit y las lineas que imprimio en $script:SalidaGit.
function Invoke-Git([string[]]$GitArgs, [switch]$Silencioso) {
    $previousPreference = $ErrorActionPreference;
    $ErrorActionPreference = 'Continue';
    try {
        $salida = & git @GitArgs 2>&1;
        $script:CodigoGit = $LASTEXITCODE;
    }
    finally { $ErrorActionPreference = $previousPreference; }
    $script:SalidaGit = @();
    foreach ($linea in @($salida)) {
        if ($null -eq $linea) { continue; }
        $texto = "$linea";
        $script:SalidaGit += $texto;
        if (-not $Silencioso) { Write-Host "   $texto" -ForegroundColor Gray; }
    }
}

# Commit the generated content and this workflow only. Never pick up unrelated
# work that happens to be in the same checkout.
Invoke-Git @('diff', '--cached', '--quiet') -Silencioso;
if ($script:CodigoGit -ne 0) { throw 'Hay cambios preparados previamente en Git. Se conservan para que los revises antes de publicar.'; }
Invoke-Git @('add', '--all', '--', 'content', 'quartz.config.yaml', 'publish-notes-visible.ps1', 'site-data/mineralogy-links.json');
if ($script:CodigoGit -ne 0) { throw 'git add fallo. No se publico nada.'; }

Invoke-Git @('diff', '--cached', '--name-only') -Silencioso;
$cambiosPendientes = @($script:SalidaGit | Where-Object { $_.Trim() });

if ($cambiosPendientes.Count -gt 0) {
    Invoke-Git @('commit', '-m', 'Actualizar notas y secciones del vault con enlaces PDF de Drive');
    if ($script:CodigoGit -ne 0) { throw 'git commit fallo. No se publico nada.'; }
} else {
    Write-Host '   No hay cambios nuevos respecto a lo ya publicado.' -ForegroundColor Gray;
}

Invoke-Git @('push', 'origin', 'main');
if ($script:CodigoGit -ne 0) { throw 'git push fallo: los cambios NO se publicaron en GitHub.'; }

Write-Host '¡Proceso terminado exitosamente!' -ForegroundColor Green;
}
finally {
    $mutexPublicar.ReleaseMutex();
    $mutexPublicar.Dispose();
}

if (-not $NoPause -and [Environment]::UserInteractive -and -not [Console]::IsInputRedirected) { Read-Host -Prompt 'Presiona Enter para salir...' | Out-Null; }
