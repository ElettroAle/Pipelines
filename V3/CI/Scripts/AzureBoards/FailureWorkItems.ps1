# SPDX-License-Identifier: Apache-2.0

# Un work item per causa (Publish-FailureReport.ps1, i rifiuti della registrazione delle decisioni e
# dell'aggiornamento della documentazione). La causa e' un tag, come failure:<impronta di una chiave>: la run dopo con
# la stessa causa, su qualunque ramo, ritrova il work item aperto, lo aggiorna con un commento invece di aprirne un
# altro, e lo chiude quando la causa sparisce. I work item aperti prima del tag si ritrovano dal loro titolo. Chi
# tiene in coda le proprie cause ritrova i loro work item aperti dal testo del titolo, e ne cambia il titolo quando
# la causa cambia.

$FailureTagPrefix = 'failure:'
$FailureTagLength = 12
$FailureTitleLength = 255
$FailureApiVersion = '7.1'
$FailureRemovedState = 'Removed'
$FailureBatchSize = 200

function Get-FailureFingerprint([string]$Text) {
    $bytes = [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Text))
    return [Convert]::ToHexString($bytes).ToLowerInvariant()
}

function Get-FailureTag([string]$Key) {
    return $FailureTagPrefix + (Get-FailureFingerprint $Key).Substring(0, $FailureTagLength)
}

# Una variabile della pipeline non definita arriva come la sua macro, $(nome), non come stringa vuota.
function Get-FailureSetting([string]$Value, [string]$Default) {
    $text = "$Value".Trim() -replace '^\$\(.*\)$', ''
    if ($text) { return $text }
    return $Default
}

function New-FailureBoard([string]$WorkItemType = 'Bug', [string]$AreaPath = '', [string]$ClosedState = 'Closed') {
    return @{
        CollectionUri = "$env:SYSTEM_COLLECTIONURI".TrimEnd('/')
        Project       = "$env:SYSTEM_TEAMPROJECT"
        AccessToken   = "$env:SYSTEM_ACCESSTOKEN"
        WorkItemType  = Get-FailureSetting $WorkItemType 'Bug'
        AreaPath      = Get-FailureSetting $AreaPath ''
        ClosedState   = Get-FailureSetting $ClosedState 'Closed'
    }
}

function Invoke-FailureBoardApi($Board, [string]$Method, [string]$Path, $Body, [string]$ContentType = 'application/json') {
    $separator = if ($Path.Contains('?')) { '&' } else { '?' }
    $project = [uri]::EscapeDataString($Board.Project)
    $parameters = @{
        Method  = $Method
        Uri     = "$($Board.CollectionUri)/$project/_apis/$Path${separator}api-version=$FailureApiVersion"
        Headers = @{ Authorization = "Bearer $($Board.AccessToken)" }
    }
    if ($null -ne $Body) {
        $parameters.Body = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Body -Depth 10))
        $parameters.ContentType = "$ContentType; charset=utf-8"
    }
    return Invoke-RestMethod @parameters
}

function ConvertTo-WiqlText([string]$Text) {
    return $Text.Replace("'", "''")
}

function Find-OpenFailureWorkItemIds($Board, [string]$Cause) {
    $conditions = @(
        '[System.TeamProject] = @project'
        "[System.WorkItemType] = '$(ConvertTo-WiqlText $Board.WorkItemType)'"
        $Cause
        "[System.State] <> '$(ConvertTo-WiqlText $Board.ClosedState)'"
        "[System.State] <> '$FailureRemovedState'"
    )
    if ($Board.AreaPath) { $conditions += "[System.AreaPath] UNDER '$(ConvertTo-WiqlText $Board.AreaPath)'" }
    $query = "SELECT [System.Id] FROM WorkItems WHERE $($conditions -join ' AND ') ORDER BY [System.Id]"
    $result = Invoke-FailureBoardApi $Board 'POST' 'wit/wiql' @{ query = $query }
    return @($result.workItems | Where-Object { $_ } | ForEach-Object { [int]$_.id })
}

function Find-OpenFailureWorkItems($Board, [string]$Tag, [string]$LegacyTitle = '') {
    $cause = "[System.Tags] CONTAINS '$(ConvertTo-WiqlText $Tag)'"
    if ($LegacyTitle) { $cause = "($cause OR [System.Title] CONTAINS '$(ConvertTo-WiqlText $LegacyTitle)')" }
    return Find-OpenFailureWorkItemIds $Board $cause
}

# I work item aperti il cui titolo contiene il testo, con id e titolo, in ordine di id.
function Find-OpenFailureWorkItemsByTitle($Board, [string]$TitleText) {
    $ids = @(Find-OpenFailureWorkItemIds $Board "[System.Title] CONTAINS '$(ConvertTo-WiqlText $TitleText)'")
    $found = for ($start = 0; $start -lt $ids.Count; $start += $FailureBatchSize) {
        $batch = $ids[$start..([math]::Min($start + $FailureBatchSize, $ids.Count) - 1)]
        $result = Invoke-FailureBoardApi $Board 'GET' "wit/workitems?ids=$($batch -join ',')&fields=System.Title"
        @($result.value) | ForEach-Object { [pscustomobject]@{ Id = [int]$_.id; Title = "$($_.fields.'System.Title')" } }
    }
    return @($found | Sort-Object Id)
}

function Limit-FailureTitle([string]$Title) {
    if ($Title.Length -le $FailureTitleLength) { return $Title }
    return $Title.Substring(0, $FailureTitleLength)
}

function Add-FailureComment($Board, [int]$Id, [string]$Html) {
    $operations = @(@{ op = 'add'; path = '/fields/System.History'; value = $Html })
    Invoke-FailureBoardApi $Board 'PATCH' "wit/workitems/$Id" $operations 'application/json-patch+json' | Out-Null
}

# La stessa causa ancora aperta riceve un commento; altrimenti si apre il work item con il tag della causa e i tag
# indicati. Restituisce l'id e se il work item e' nuovo.
function Publish-FailureWorkItem($Board, [string]$Tag, [string]$Title, [string]$Html, [string[]]$Tags = @(), [object[]]$Operations = @(), [string]$LegacyTitle = '') {
    $open = @(Find-OpenFailureWorkItems $Board $Tag $LegacyTitle) | Select-Object -First 1
    if ($open) {
        Add-FailureComment $Board $open $Html
        return @{ Id = $open; Created = $false }
    }
    $fields = @(
        @{ op = 'add'; path = '/fields/System.Title'; value = Limit-FailureTitle $Title }
        @{ op = 'add'; path = '/fields/Microsoft.VSTS.TCM.ReproSteps'; value = $Html }
        @{ op = 'add'; path = '/fields/System.Tags'; value = (@($Tag) + @($Tags | Where-Object { $_ })) -join '; ' }
    )
    if ($Board.AreaPath) { $fields += @{ op = 'add'; path = '/fields/System.AreaPath'; value = $Board.AreaPath } }
    $type = [uri]::EscapeDataString($Board.WorkItemType)
    $created = Invoke-FailureBoardApi $Board 'POST' "wit/workitems/`$$type" (@($fields) + @($Operations)) 'application/json-patch+json'
    return @{ Id = [int]$created.id; Created = $true }
}

function Set-FailureWorkItemTitle($Board, [int]$Id, [string]$Title, [string]$Html) {
    $operations = @(
        @{ op = 'add'; path = '/fields/System.Title'; value = Limit-FailureTitle $Title }
        @{ op = 'add'; path = '/fields/System.History'; value = $Html }
    )
    Invoke-FailureBoardApi $Board 'PATCH' "wit/workitems/$Id" $operations 'application/json-patch+json' | Out-Null
}

function Close-FailureWorkItem($Board, [int]$Id, [string]$Html) {
    $operations = @(
        @{ op = 'add'; path = '/fields/System.State'; value = $Board.ClosedState }
        @{ op = 'add'; path = '/fields/System.History'; value = $Html }
    )
    Invoke-FailureBoardApi $Board 'PATCH' "wit/workitems/$Id" $operations 'application/json-patch+json' | Out-Null
}

# Chiude ogni work item aperto della causa: la causa e' sparita. Restituisce gli id chiusi.
function Close-FailureWorkItems($Board, [string]$Tag, [string]$Html, [string]$LegacyTitle = '') {
    $closed = foreach ($id in Find-OpenFailureWorkItems $Board $Tag $LegacyTitle) {
        Close-FailureWorkItem $Board $id $Html
        $id
    }
    return @($closed)
}

# La chiusura e' pulizia: un errore della board non ferma il passo che ha gia' fatto il suo lavoro.
function Close-FailureWorkItemsQuietly($Board, [string]$Tag, [string]$Html, [string]$LegacyTitle = '') {
    try { return Close-FailureWorkItems $Board $Tag $Html $LegacyTitle }
    catch {
        Write-Host "##vso[task.logissue type=warning]work item della causa risolta non chiusi: $($_.Exception.Message)"
        return @()
    }
}
