# SPDX-License-Identifier: Apache-2.0

# Verifica sulla PR delle descrizioni della reference (V3/CI/Common/Jobs/quality-reference.yaml): ogni variabile e
# output dei moduli Terraform e ogni task non interno del Taskfile ha la sua descrizione. Le voci si leggono come le
# legge la pubblicazione (ReferenceSources.ps1), con i percorsi relativi al checkout della PR; bloccante in modalita'
# enforce.

. "$PSScriptRoot/../Common/VerificationGate.ps1"
. "$PSScriptRoot/../Common/DocumentLanguage.ps1"
. "$PSScriptRoot/ReferenceSources.ps1"

$Labels = $DocumentLanguage.Reference

# Una variabile della pipeline non definita arriva come la sua macro, $(nome), non come stringa vuota.
function Get-DescriptionsSetting([string]$Value) {
    return "$Value".Trim() -replace '^\$\(.*\)$', ''
}

function Get-DescriptionIssues {
    $modulesDirectory = Get-DescriptionsSetting $env:REFERENCE_MODULES_DIRECTORY
    $taskfile = Get-DescriptionsSetting $env:REFERENCE_TASKFILE
    if (-not $modulesDirectory -and -not $taskfile) { return 'reference: nessuna sorgente da verificare (modulesDirectory, taskfile)' }
    try {
        if ($modulesDirectory) {
            Read-TerraformModules $modulesDirectory | ForEach-Object { Get-ModuleMissingDescriptions $_ $Labels } | ForEach-Object { $Labels.MissingDescription -f $modulesDirectory, $_ }
        }
        if ($taskfile) {
            $tasks = @(Read-TaskfileTasks ([IO.Path]::GetFullPath($taskfile, (Get-Location).Path)))
            Get-TaskMissingDescriptions $tasks $Labels | ForEach-Object { $Labels.MissingDescription -f $taskfile, $_ }
        }
    }
    catch { "reference: $($_.Exception.Message)" }
}

Invoke-Verification { Get-DescriptionIssues } 'Reference: ogni voce ha la sua descrizione' 'Verifica delle descrizioni della reference disattivata (mode: off)'
