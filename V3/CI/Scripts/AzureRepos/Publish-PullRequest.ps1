# SPDX-License-Identifier: Apache-2.0

# Porta su un ramo del repository della cartella di lavoro le cartelle o i file di PULL_REQUEST_PATHS,
# come la pipeline li ha scritti, e apre una PR verso PULL_REQUEST_TARGET. Il ramo puo' gia' esistere
# con i commit di un passo precedente: si riparte da li' e si integra l'ultimo commit di PULL_REQUEST_TARGET,
# che fuori dalle cartelle prevale, cosi' la PR resta integrabile. Se le cartelle sul ramo non differiscono dal
# ramo di destinazione non si apre nessuna PR, e un ramo rimasto senza PR si cancella. Una PR gia'
# attiva sullo stesso ramo si aggiorna. Il repository e' quello di origin, nel progetto della pipeline.
# Con PULL_REQUEST_BASE_BRANCH diverso dalla destinazione, come la bozza che riparte ogni volta dal documento
# ufficiale, fuori dalle cartelle prevale invece il ramo di base: la destinazione non riceve altrimenti le sue
# pipeline, prove e guide, e il controllo di qualita' delle sue PR girerebbe su file vecchi.
# PULL_REQUEST_DESCRIPTION_FILE aggiunge alla descrizione i file scritti dai passi precedenti, separati da punto e
# virgola, che esistono: ad esempio le correzioni che quei passi hanno fatto senza fermarsi.
# Con PULL_REQUEST_WAIT_MINUTES maggiore di zero, una PR in completamento automatico e non in bozza si aspetta finche'
# non entra nella destinazione: chi tiene un lock sulla destinazione lo tiene fino al suo ingresso, e la run in fila
# non legge una destinazione senza la PR. Il passo fallisce se la PR viene abbandonata, se una policy bloccante la
# rifiuta o allo scadere del tempo.

$ErrorActionPreference = 'Stop'

$Paths = @("$env:PULL_REQUEST_PATHS" -split ';' | ForEach-Object Trim | Where-Object { $_ })
$Branch = "$env:PULL_REQUEST_BRANCH" -replace '^refs/heads/', ''
$Target = if ($env:PULL_REQUEST_TARGET) { $env:PULL_REQUEST_TARGET -replace '^refs/heads/', '' } else { 'main' }
$Base = "$env:PULL_REQUEST_BASE_BRANCH" -replace '^refs/heads/', '' -replace '^\$\(.*\)$', ''
$Title = "$env:PULL_REQUEST_TITLE"
$Description = "$env:PULL_REQUEST_DESCRIPTION"
$DescriptionFiles = @("$env:PULL_REQUEST_DESCRIPTION_FILE" -split ';' | ForEach-Object Trim | Where-Object { $_ })
$OriginDirectory = "$env:PULL_REQUEST_ORIGIN_DIRECTORY"
$MergeStrategy = if ($env:PULL_REQUEST_MERGE_STRATEGY) { $env:PULL_REQUEST_MERGE_STRATEGY } else { 'noFastForward' }
$OriginLabel = if ($env:PULL_REQUEST_ORIGIN_LABEL) { $env:PULL_REQUEST_ORIGIN_LABEL } else { 'Origin' }
$AutoComplete = "$env:PULL_REQUEST_AUTO_COMPLETE" -ne 'false'
$DeleteSourceBranch = "$env:PULL_REQUEST_DELETE_SOURCE_BRANCH" -ne 'false'
$Draft = "$env:PULL_REQUEST_DRAFT" -eq 'true'
$Invariant = [Globalization.CultureInfo]::InvariantCulture
$WaitMinutes = if ($env:PULL_REQUEST_WAIT_MINUTES) { [double]::Parse($env:PULL_REQUEST_WAIT_MINUTES, $Invariant) } else { 0 }
$WaitIntervalSeconds = if ($env:PULL_REQUEST_WAIT_INTERVAL_SECONDS) { [double]::Parse($env:PULL_REQUEST_WAIT_INTERVAL_SECONDS, $Invariant) } else { 20 }
$ApiVersion = '7.1'
# L'API delle valutazioni delle policy esiste solo in anteprima.
$PolicyApiVersion = '7.1-preview.1'
# Il limite della descrizione di una PR di Azure Repos.
$MaxDescriptionLength = 4000

function Get-GitAuthorization {
    if ($env:SYSTEM_ACCESSTOKEN) { return @('-c', "http.extraheader=AUTHORIZATION: bearer $env:SYSTEM_ACCESSTOKEN") }
    return @()
}

function Invoke-Git([string]$Directory) {
    $authorization = Get-GitAuthorization
    $out = git -C $Directory @authorization @args 2>&1
    if ($LASTEXITCODE -ne 0) { throw "git $($args -join ' '): $out" }
    return $out
}

function Test-RemoteBranch([string]$Name) {
    $authorization = Get-GitAuthorization
    $found = git @authorization ls-remote origin "refs/heads/$Name" 2>&1
    if ($LASTEXITCODE -ne 0) { throw "origin non raggiungibile: $found" }
    return [bool]"$found".Trim()
}

function Get-ProjectApi {
    return "$($env:SYSTEM_COLLECTIONURI.TrimEnd('/'))/$env:SYSTEM_TEAMPROJECT/_apis"
}

function Get-RepositoryApi {
    $origin = "$(git remote get-url origin)".Trim()
    $name = ($origin.TrimEnd('/') -split '[\\/]')[-1] -replace '\.git$', ''
    return "$(Get-ProjectApi)/git/repositories/$name"
}

function Invoke-Api([string]$Method, [string]$Url, $Body, [string]$Version = $ApiVersion) {
    $headers = @{ Authorization = "Bearer $env:SYSTEM_ACCESSTOKEN" }
    $separator = if ($Url.Contains('?')) { '&' } else { '?' }
    $parameters = @{ Method = $Method; Uri = "$Url${separator}api-version=$Version"; Headers = $headers; ContentType = 'application/json; charset=utf-8' }
    if ($null -ne $Body) { $parameters.Body = [Text.Encoding]::UTF8.GetBytes(($Body | ConvertTo-Json -Depth 10)) }
    return Invoke-RestMethod @parameters
}

function Get-RepositoryPath([string]$Path) {
    $prefix = "$(git rev-parse --show-prefix)".Trim()
    return ($prefix + ($Path -replace '\\', '/' -replace '^\./', '')).TrimEnd('/')
}

function Get-OriginLine {
    if (-not $OriginDirectory) { return }
    $subject = "$(git -C $OriginDirectory log -1 --format=%s)".Trim()
    $commit = "$(git -C $OriginDirectory rev-parse --short=8 HEAD)".Trim()
    $repository = Split-Path -Leaf "$(git -C $OriginDirectory remote get-url origin)".Trim().TrimEnd('/')
    return "${OriginLabel}: $subject ($repository@$commit)"
}

function Get-DescriptionFileText {
    $texts = foreach ($file in $DescriptionFiles) {
        if (Test-Path $file -PathType Leaf) { "$(Get-Content -Raw $file)".Trim() }
    }
    return (@($texts | Where-Object { $_ }) -join "`n`n")
}

function Get-PullRequestDescription {
    $text = (@($Description, (Get-DescriptionFileText), (Get-OriginLine)) | Where-Object { $_ }) -join "`n`n"
    if ($text.Length -gt $MaxDescriptionLength) { $text = $text.Substring(0, $MaxDescriptionLength) }
    return $text
}

function New-BranchWorktree([bool]$BranchExists) {
    Invoke-Git . fetch -q origin "+refs/heads/${Target}:refs/remotes/origin/$Target" | Out-Null
    $start = "refs/remotes/origin/$Target"
    if ($BranchExists) {
        Invoke-Git . fetch -q origin "+refs/heads/${Branch}:refs/remotes/origin/$Branch" | Out-Null
        $start = "refs/remotes/origin/$Branch"
    }
    $worktree = Join-Path ([IO.Path]::GetTempPath()) "pull-request-$(New-Guid)"
    Invoke-Git . worktree add -q --detach $worktree $start | Out-Null
    return $worktree
}

function Get-CommitIdentity {
    $name = if ($env:BUILD_REQUESTEDFOR) { $env:BUILD_REQUESTEDFOR } else { 'Pipeline' }
    $email = if ($env:BUILD_REQUESTEDFOREMAIL) { $env:BUILD_REQUESTEDFOREMAIL } else { 'pipeline@noreply.local' }
    return @('-c', "user.name=$name", '-c', "user.email=$email")
}

# Un ramo nato da un commit vecchio della destinazione cambia le stesse righe che la destinazione ha cambiato
# dopo, e la PR resta in conflitto per sempre: le run successive scrivono lo stesso contenuto e non fanno commit.
function Merge-Target([string]$Worktree) {
    $targetRef = "refs/remotes/origin/$Target"
    git -C $Worktree merge-base --is-ancestor $targetRef HEAD
    if ($LASTEXITCODE -eq 0) { return }
    $identity = Get-CommitIdentity
    git -C $Worktree @identity merge -q --no-commit --no-ff -X theirs $targetRef 2>&1 | Out-Null
    git -C $Worktree rev-parse -q --verify MERGE_HEAD 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "$Target non integrato nel ramo $Branch" }
}

# Fuori dalle cartelle proposte il ramo non ha niente da proporre: un conflitto rimasto si risolve con la destinazione.
function Resolve-Conflicts([string]$Worktree) {
    $targetRef = "refs/remotes/origin/$Target"
    foreach ($file in @(git -C $Worktree diff --name-only --diff-filter=U | Sort-Object -Unique)) {
        git -C $Worktree cat-file -e "${targetRef}:$file" 2>$null
        if ($LASTEXITCODE -eq 0) { Invoke-Git $Worktree checkout $targetRef -- $file | Out-Null }
        else { Invoke-Git $Worktree rm -q -- $file | Out-Null }
    }
}

function Set-BaseContent([string]$Worktree) {
    if (-not $Base -or $Base -eq $Target) { return }
    Invoke-Git . fetch -q origin "+refs/heads/${Base}:refs/remotes/origin/$Base" | Out-Null
    Invoke-Git $Worktree rm -r -q -f -- . | Out-Null
    Invoke-Git $Worktree checkout "refs/remotes/origin/$Base" -- . | Out-Null
}

function Test-Merging([string]$Worktree) {
    git -C $Worktree rev-parse -q --verify MERGE_HEAD 2>&1 | Out-Null
    $merging = $LASTEXITCODE -eq 0
    $global:LASTEXITCODE = 0
    return $merging
}

function Copy-Paths([string]$Worktree) {
    foreach ($path in $Paths) {
        $relative = Get-RepositoryPath $path
        Invoke-Git $Worktree rm -r -q -f --ignore-unmatch -- $relative | Out-Null
        $destination = Join-Path $Worktree $relative
        Remove-Item -Recurse -Force $destination -ErrorAction SilentlyContinue
        if (-not (Test-Path $path)) { continue }
        New-Item -ItemType Directory -Force -Path (Split-Path $destination) | Out-Null
        Copy-Item -Recurse -Force $path $destination
        Invoke-Git $Worktree add -A -- $relative | Out-Null
    }
}

function Save-Branch([string]$Worktree) {
    git -C $Worktree diff --cached --quiet
    if ($LASTEXITCODE -eq 0 -and -not (Test-Merging $Worktree)) { return $false }
    $identity = Get-CommitIdentity
    Invoke-Git $Worktree @identity commit -q -m $Title | Out-Null
    Invoke-Git $Worktree push -q origin "HEAD:refs/heads/$Branch" | Out-Null
    return $true
}

function Test-BranchDiffers([string]$Worktree) {
    $relatives = @($Paths | ForEach-Object { Get-RepositoryPath $_ })
    git -C $Worktree diff --quiet "refs/remotes/origin/$Target" HEAD -- @relatives
    return $LASTEXITCODE -ne 0
}

function Get-ActivePullRequest([string]$Api) {
    $query = "searchCriteria.sourceRefName=refs/heads/$Branch&searchCriteria.targetRefName=refs/heads/$Target&searchCriteria.status=active"
    return @((Invoke-Api 'GET' "$Api/pullrequests?$query" $null).value) | Select-Object -First 1
}

function New-PullRequest([string]$Api) {
    $created = Invoke-Api 'POST' "$Api/pullrequests" @{
        sourceRefName = "refs/heads/$Branch"; targetRefName = "refs/heads/$Target"
        title = $Title; description = Get-PullRequestDescription; isDraft = $Draft
    }
    $completion = @{ completionOptions = @{ mergeStrategy = $MergeStrategy; deleteSourceBranch = $DeleteSourceBranch; transitionWorkItems = $false } }
    if ($AutoComplete) { $completion.autoCompleteSetBy = @{ id = $created.createdBy.id } }
    Invoke-Api 'PATCH' "$Api/pullrequests/$($created.pullRequestId)" $completion | Out-Null
    return $created
}

function Update-PullRequest([string]$Api, $PullRequest) {
    Invoke-Api 'PATCH' "$Api/pullrequests/$($PullRequest.pullRequestId)" @{ title = $Title; description = Get-PullRequestDescription } | Out-Null
    return $PullRequest
}

function Get-RejectingPolicies($PullRequest) {
    $artifact = "vstfs:///CodeReview/CodeReviewId/$($PullRequest.repository.project.id)/$($PullRequest.pullRequestId)"
    $evaluations = @((Invoke-Api 'GET' "$(Get-ProjectApi)/policy/evaluations?artifactId=$([uri]::EscapeDataString($artifact))" $null $PolicyApiVersion).value)
    return @($evaluations | Where-Object { $_.status -eq 'rejected' -and $_.configuration.isBlocking } | ForEach-Object {
            if ($_.configuration.settings.displayName) { $_.configuration.settings.displayName } else { $_.configuration.type.displayName }
        })
}

function Wait-PullRequestCompleted([string]$Api, [int]$Id) {
    $minutes = $WaitMinutes.ToString($Invariant)
    $deadline = [DateTime]::UtcNow.AddMinutes($WaitMinutes)
    Write-Host "Attesa del completamento della PR $Id in $Target, al massimo $minutes minuti"
    while ($true) {
        $pullRequest = Invoke-Api 'GET' "$Api/pullrequests/$Id" $null
        if ($pullRequest.status -eq 'completed') { Write-Host "PR $Id completata in $Target"; return }
        if ($pullRequest.status -eq 'abandoned') { throw "PR $Id abbandonata prima di entrare in $Target" }
        $rejecting = Get-RejectingPolicies $pullRequest
        if ($rejecting) { throw "PR $Id rifiutata dalla policy bloccante $($rejecting -join ', ')" }
        if ([DateTime]::UtcNow -ge $deadline) { throw "PR $Id non completata entro $minutes minuti" }
        Start-Sleep -Milliseconds ([int]($WaitIntervalSeconds * 1000))
    }
}

function Wait-PullRequest([string]$Api, [int]$Id) {
    if ($WaitMinutes -le 0) { return }
    if ($Draft -or -not $AutoComplete) {
        Write-Host "##vso[task.logissue type=warning]pull request: PR $Id in bozza o senza completamento automatico: nessuna attesa"
        return
    }
    Wait-PullRequestCompleted $Api $Id
}

function Remove-StaleBranch([string]$Api, [bool]$BranchExists) {
    if (-not $BranchExists -or (Get-ActivePullRequest $Api)) { return }
    Invoke-Git . push -q origin --delete $Branch | Out-Null
    Write-Host "Ramo $Branch senza differenze da ${Target}: cancellato"
}

function Publish-PullRequest {
    if (-not $Paths -or -not $Branch -or -not $Title) { throw 'PULL_REQUEST_PATHS, PULL_REQUEST_BRANCH e PULL_REQUEST_TITLE sono obbligatori' }
    $api = Get-RepositoryApi
    $branchExists = Test-RemoteBranch $Branch
    $worktree = New-BranchWorktree $branchExists
    try {
        if ($branchExists) { Merge-Target $worktree }
        Set-BaseContent $worktree
        Copy-Paths $worktree
        Resolve-Conflicts $worktree
        $pushed = Save-Branch $worktree
        if (-not (Test-BranchDiffers $worktree)) {
            Write-Host "Nessuna differenza da ${Target} in $($Paths -join ', '): nessuna PR"
            Remove-StaleBranch $api ($branchExists -or $pushed)
            return
        }
        $active = Get-ActivePullRequest $api
        $pullRequest = if ($active) { Update-PullRequest $api $active } else { New-PullRequest $api }
        Write-Host "PR $($pullRequest.pullRequestId) da $Branch verso $Target"
        Wait-PullRequest $api $pullRequest.pullRequestId
    }
    finally {
        git worktree remove --force $worktree 2>&1 | Out-Null
        $global:LASTEXITCODE = 0
    }
}

try {
    Publish-PullRequest
}
catch {
    Write-Host "##vso[task.logissue type=error]pull request: $($_.Exception.Message)"
    exit 1
}
