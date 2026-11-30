# SPDX-License-Identifier: Apache-2.0

# Il guasto di una run sulla board (Publish-FailureReport.ps1). Con il job fallito la causa e' il primo passo
# fallito della timeline della build e il suo primo errore, senza numeri, date e identificativi che cambiano da una
# run all'altra: la stessa causa ha un solo work item aperto (FailureWorkItems.ps1), che ogni run fallita aggiorna
# con il link alla run. Con il job riuscito si chiudono i work item aperti della pipeline.

. "$PSScriptRoot/FailureWorkItems.ps1"

$FailurePipelineTagPrefix = 'failure-pipeline:'
$FailureMessageLength = 200
$FailedJobStatuses = @('Failed')
$SucceededJobStatuses = @('Succeeded', 'SucceededWithIssues')

function Get-FailureReportSettings {
    return @{
        JobStatus    = "$env:AGENT_JOBSTATUS".Trim()
        BuildId      = Get-FailureSetting $env:BUILD_BUILDID ''
        PipelineName = Get-FailureSetting $env:FAILURE_PIPELINE_NAME (Get-FailureSetting $env:BUILD_DEFINITIONNAME 'pipeline')
        Board        = New-FailureBoard $env:FAILURE_WORK_ITEM_TYPE $env:FAILURE_AREA_PATH $env:FAILURE_CLOSED_STATE
    }
}

function Get-PipelineTag([string]$PipelineName) {
    return "$FailurePipelineTagPrefix$PipelineName"
}

function Get-RunLink($Settings) {
    $project = [uri]::EscapeDataString($Settings.Board.Project)
    return "$($Settings.Board.CollectionUri)/$project/_build/results?buildId=$($Settings.BuildId)"
}

# Cio' che cambia da una run all'altra per la stessa causa non entra nella chiave: identificativi, impronte,
# numeri, date e orari.
function ConvertTo-FailureCause([string]$Message) {
    $text = $Message -replace '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}', '#'
    $text = $text -replace '\b[0-9a-fA-F]*\d[0-9a-fA-F]*\b', '#'
    $text = $text -replace '\d+', '#'
    $text = ($text -replace '\s+', ' ').Trim()
    if ($text.Length -gt $FailureMessageLength) { $text = $text.Substring(0, $FailureMessageLength) }
    return $text
}

function Get-BuildTimeline($Settings) {
    if (-not $Settings.BuildId) { throw 'BUILD_BUILDID mancante: la timeline della run non si legge' }
    return Invoke-FailureBoardApi $Settings.Board 'GET' "build/builds/$($Settings.BuildId)/timeline" $null
}

# Il primo passo fallito in ordine di fine; il suo primo errore, o il suo nome se il passo non ne ha scritti.
function Get-FirstFailure($Timeline) {
    $failed = @($Timeline.records | Where-Object { $_.type -eq 'Task' -and $_.result -eq 'failed' } |
        Sort-Object @{ Expression = { if ($_.finishTime) { [DateTimeOffset]$_.finishTime } else { [DateTimeOffset]::MaxValue } } }, @{ Expression = { [int]$_.order } })
    if (-not $failed) { return $null }
    $step = $failed[0]
    $errorIssue = @($step.issues | Where-Object { $_.type -eq 'error' -and $_.message }) | Select-Object -First 1
    $message = if ($errorIssue) { "$($errorIssue.message)" } else { "$($step.name) fallito" }
    return @{ Step = "$($step.name)"; Message = $message }
}

function ConvertTo-FailureHtml([string]$Text) {
    return [Net.WebUtility]::HtmlEncode($Text)
}

function Get-FailureHtml($Settings, $Failure) {
    $link = Get-RunLink $Settings
    return "<p>Passo fallito: $(ConvertTo-FailureHtml $Failure.Step)</p><p>Errore: $(ConvertTo-FailureHtml $Failure.Message)</p>" +
    "<p>Run: <a href=`"$link`">$(ConvertTo-FailureHtml $link)</a></p>"
}

function Publish-RunFailure($Settings) {
    $failure = Get-FirstFailure (Get-BuildTimeline $Settings)
    if (-not $failure) { $failure = @{ Step = 'job'; Message = 'job fallito senza un passo fallito nella timeline' } }
    $key = "$($Settings.PipelineName)|$($failure.Step)|$(ConvertTo-FailureCause $failure.Message)"
    $title = "$($Settings.PipelineName): $($failure.Step) fallito"
    $workItem = Publish-FailureWorkItem $Settings.Board (Get-FailureTag $key) $title (Get-FailureHtml $Settings $failure) @(Get-PipelineTag $Settings.PipelineName)
    $verb = if ($workItem.Created) { 'aperto' } else { 'aggiornato' }
    return "Guasto di $($Settings.PipelineName) nel passo $($failure.Step): work item $($workItem.Id) $verb"
}

function Close-RunFailures($Settings) {
    $link = Get-RunLink $Settings
    $html = "<p>La run <a href=`"$link`">$(ConvertTo-FailureHtml $link)</a> e' riuscita: il guasto non si ripete.</p>"
    $closed = @(Close-FailureWorkItems $Settings.Board (Get-PipelineTag $Settings.PipelineName) $html)
    if (-not $closed) { return "Run riuscita, nessun guasto aperto per $($Settings.PipelineName)" }
    return "Run riuscita, guasti chiusi: work item $($closed -join ', ')"
}

function Invoke-FailureReport($Settings) {
    if ($Settings.JobStatus -in $FailedJobStatuses) { return Publish-RunFailure $Settings }
    if ($Settings.JobStatus -in $SucceededJobStatuses) { return Close-RunFailures $Settings }
    return "Job $($Settings.JobStatus): nessun guasto da riportare"
}
