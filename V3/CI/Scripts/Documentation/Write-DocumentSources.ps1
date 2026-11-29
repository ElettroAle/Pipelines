# SPDX-License-Identifier: Apache-2.0

# Registra nel documento, in DOCUMENT_SOURCES_FILE, il ramo, il commit e l'albero git di ogni repository sorgente che
# la run documenta, il repository, il commit e l'albero git dei passi in DOCUMENT_TEMPLATES_DIRECTORY che la scrivono e
# l'impronta di ogni file generato (DocumentSources.ps1): la promozione confronta gli alberi della bozza con quelli
# della run del ramo principale, il controllo di qualita' confronta i file generati con le loro impronte.

. "$PSScriptRoot/DocumentSources.ps1"

try { $sources = Write-DocumentSources (Get-DocumentSourcesSettings) }
catch {
    Write-Host "##vso[task.logissue type=error]sorgenti del documento: $($_.Exception.Message)"
    exit 1
}
$sources.sources | ForEach-Object { Write-Host "$($_.repository): $($_.branch) @ $($_.commit), albero $($_.tree)" }
Write-Host "$($sources.templates.repository) (passi della documentazione): $($sources.templates.commit), albero $($sources.templates.tree)"
Write-Host "File generati registrati: $($sources.generated.Count)"
exit 0
