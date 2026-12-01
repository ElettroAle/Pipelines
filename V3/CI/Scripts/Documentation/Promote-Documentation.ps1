# SPDX-License-Identifier: Apache-2.0

# All'inizio della run del ramo principale, il documento della bozza entra nel checkout se i repository sorgente vi
# arrivano con gli alberi che la bozza documenta e i passi sono quelli che l'hanno scritta (DocumentSources.ps1): la
# variabile documentationPromoted ferma la nuova stesura nei passi successivi, e la PR della run porta la bozza.

. "$PSScriptRoot/DocumentSources.ps1"

try { $outcome = Invoke-DocumentationPromotion (Get-DocumentSourcesSettings) }
catch {
    Write-Host "##vso[task.logissue type=error]promozione della bozza: $($_.Exception.Message)"
    exit 1
}
if ($outcome.Promoted) { Write-Host '##vso[task.setvariable variable=documentationPromoted]True' }
Write-Host $outcome.Message
exit 0
