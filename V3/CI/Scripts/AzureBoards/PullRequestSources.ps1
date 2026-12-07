# SPDX-License-Identifier: Apache-2.0

# Fonti di una PR (Test-PullRequestSources.ps1): la PR e' collegata ad almeno un Task, ogni Task porta la decisione
# che la registrazione accetterebbe (../Adr/TaskDecision.ps1) e il suo padre e' un requisito con i criteri di
# accettazione o un Bug con i passi di riproduzione. Una sostituzione si verifica sul corpus in main del repository
# delle decisioni, letto con l'API di Azure Repos.

. "$PSScriptRoot/../Adr/TaskDecision.ps1"

$ApiVersion = '7.1'
$ParentRelation = 'System.LinkTypes.Hierarchy-Reverse'
$RequirementTypes = @('Requirement', 'User Story', 'Product Backlog Item')

# Una variabile della pipeline non definita arriva come la sua macro, $(nome), non come stringa vuota.
function Get-SourcesSetting([string]$Value, [string]$Default) {
    $text = "$Value".Trim() -replace '^\$\(.*\)$', ''
    if ($text) { return $text }
    return $Default
}

function Get-SourcesSettings {
    $pullRequest = 0
    if (-not [int]::TryParse("$env:PULL_REQUEST_ID".Trim(), [ref]$pullRequest) -or $pullRequest -le 0) {
        throw "la verifica delle fonti gira solo nella build di una PR: PULL_REQUEST_ID non e' un numero di PR ('$env:PULL_REQUEST_ID')"
    }
    return @{
        PullRequest         = $pullRequest
        CollectionUri       = "$env:SYSTEM_COLLECTIONURI".TrimEnd('/')
        Project             = "$env:SYSTEM_TEAMPROJECT"
        AccessToken         = "$env:SYSTEM_ACCESSTOKEN"
        DecisionsRepository = Get-SourcesSetting $env:DECISIONS_REPOSITORY ''
        DecisionsDirectory  = (Get-SourcesSetting $env:DECISIONS_DIRECTORY 'docs/decisions').Trim('/')
    }
}

function Invoke-BoardsApi($Settings, [string]$Path) {
    $separator = if ($Path.Contains('?')) { '&' } else { '?' }
    $project = [uri]::EscapeDataString($Settings.Project)
    $uri = "$($Settings.CollectionUri)/$project/_apis/$Path${separator}api-version=$ApiVersion"
    return Invoke-RestMethod -Uri $uri -Headers @{ Authorization = "Bearer $($Settings.AccessToken)" }
}

function Get-PullRequestWorkItemIds($Settings) {
    $repository = (Invoke-BoardsApi $Settings "git/pullrequests/$($Settings.PullRequest)").repository.id
    $linked = Invoke-BoardsApi $Settings "git/repositories/$([uri]::EscapeDataString($repository))/pullRequests/$($Settings.PullRequest)/workitems"
    return @($linked.value | ForEach-Object { [int]$_.id } | Sort-Object -Unique)
}

function Get-WorkItem($Settings, [int]$Id) {
    $item = Invoke-BoardsApi $Settings "wit/workitems/${Id}?`$expand=relations"
    $parent = @($item.relations | Where-Object rel -EQ $ParentRelation) | Select-Object -First 1
    $format = if ($item.multilineFieldsFormat) { "$($item.multilineFieldsFormat.'System.Description')" } else { 'html' }
    return [pscustomobject]@{
        Id                 = $Id
        Type               = "$($item.fields.'System.WorkItemType')"
        Description        = "$($item.fields.'System.Description')"
        IsMarkdown         = $format -eq 'markdown'
        AcceptanceCriteria = "$($item.fields.'Microsoft.VSTS.Common.AcceptanceCriteria')"
        ReproSteps         = "$($item.fields.'Microsoft.VSTS.TCM.ReproSteps')"
        ParentId           = if ($parent) { [int]($parent.url -replace '^.*/', '') } else { 0 }
    }
}

# Lo stato di una decisione del corpus in main, o niente se il file non c'e'.
function Get-MainDecisionStatus($Settings, [string]$Id) {
    $path = [uri]::EscapeDataString("/$($Settings.DecisionsDirectory)/$Id.md")
    $repository = [uri]::EscapeDataString($Settings.DecisionsRepository)
    $query = "path=$path&versionDescriptor.version=main&versionDescriptor.versionType=branch&includeContent=true&`$format=json"
    try { $item = Invoke-BoardsApi $Settings "git/repositories/$repository/items?$query" }
    catch {
        if ([int]$_.Exception.Response.StatusCode -eq 404) { return $null }
        throw
    }
    return Get-DecisionFrontmatterStatus "$($item.content)"
}

function ConvertTo-PlainText([string]$Html) {
    $text = [Net.WebUtility]::HtmlDecode(($Html -replace '<[^>]*>', ' '))
    return ($text -replace '\s+', ' ').Trim()
}

function Test-HasText([string]$Value) {
    return [bool](ConvertTo-PlainText $Value)
}

function New-SourceIssue([string]$Element, [string]$Part) {
    return "${Element}: manca `"$Part`""
}

function Get-ParentIssue($Parent, [int]$TaskId) {
    if ($Parent.Type -eq 'Bug') {
        if (Test-HasText $Parent.ReproSteps) { return $null }
        return New-SourceIssue "Bug $($Parent.Id)" 'passi di riproduzione'
    }
    if ($RequirementTypes -notcontains $Parent.Type) { return New-SourceIssue "Task $TaskId" 'Requirement o Bug padre' }
    if (Test-HasText $Parent.AcceptanceCriteria) { return $null }
    return New-SourceIssue "$($Parent.Type) $($Parent.Id)" 'criteri di accettazione'
}

function Get-DecisionIssues($Settings, $Task) {
    $markdown = ConvertTo-DecisionMarkdown $Task.Description $Task.IsMarkdown
    $readStatus = if ($Settings.DecisionsRepository) { { param($Context, $Id) Get-MainDecisionStatus $Context $Id } } else { $null }
    return @(Get-TaskDecisionIssues $markdown $readStatus $Settings | ForEach-Object { "Task $($Task.Id): $_" })
}

function Get-TaskIssues($Settings, $Task, [hashtable]$Read) {
    $issues = @(Get-DecisionIssues $Settings $Task)
    if (-not $Task.ParentId) { return $issues + (New-SourceIssue "Task $($Task.Id)" 'Requirement o Bug padre') }
    if (-not $Read.ContainsKey($Task.ParentId)) { $Read[$Task.ParentId] = Get-WorkItem $Settings $Task.ParentId }
    return @($issues + (Get-ParentIssue $Read[$Task.ParentId] $Task.Id) | Where-Object { $_ })
}

function Get-SourceIssues($Settings) {
    if (-not $Settings.DecisionsRepository) { Write-Host $DocumentLanguage.TaskDecision.SupersessionUnchecked }
    $read = @{}
    Get-PullRequestWorkItemIds $Settings | ForEach-Object { $read[$_] = Get-WorkItem $Settings $_ }
    $tasks = @($read.Values | Where-Object Type -EQ 'Task' | Sort-Object Id)
    if (-not $tasks) { return @(New-SourceIssue "PR $($Settings.PullRequest)" 'Task collegato') }
    return @($tasks | ForEach-Object { Get-TaskIssues $Settings $_ $read })
}
