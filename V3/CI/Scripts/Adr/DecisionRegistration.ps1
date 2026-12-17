# SPDX-License-Identifier: Apache-2.0

# Registrazione delle decisioni dei Task arrivati nel ramo principale dei repository sorgente
# (Register-Decisions.ps1). Le integrazioni sono le PR completate nel ramo principale fra il punto di
# partenza registrato nel ramo di base del documento e l'istante del server all'avvio: per un repository
# con un ramo di sviluppo sono promozioni, e i Task vengono dalle PR di sviluppo da un ramo di lavoro che contengono.
# L'ADR del Task, in HTML o in Markdown, si verifica con la regola della PR (TaskDecision.ps1) ed entra nel corpus del
# checkout in Markdown, con il titolo del Task se non ne ha uno, accettato, con data, Task e PR nel frontmatter: il
# passo non apre PR, la PR della run porta il corpus. Ogni Task da' una sola decisione. Una bozza riparte dal ramo di
# base, e registra di nuovo, uguali, le decisioni dei Task arrivati nel suo ramo e non ancora nel ramo di base. Una
# decisione che quella regola o la verifica del corpus respingono resta in attesa, con la sua integrazione, nel file
# accanto al punto di partenza: la run successiva la riprova prima delle integrazioni nuove. Il ramo di integrazione
# dei repository sorgente e' SOURCE_BRANCH, di default il ramo di destinazione: un repository che non ha quel ramo si
# legge su main.

. "$PSScriptRoot/TaskDecision.ps1"

$DecisionFilePattern = '^\d{4}-[a-z0-9-]+\.md$'
$ApiVersion = '7.1'
$PageSize = 100
$SlugLength = 60

function Split-List([string]$Value) {
    return @("$Value" -split ';' | ForEach-Object Trim | Where-Object { $_ })
}

# Una variabile della pipeline non definita arriva come la sua macro, $(nome), non come stringa vuota.
function Get-Setting([string]$Value, [string]$Default) {
    $text = "$Value".Trim() -replace '^\$\(.*\)$', ''
    if ($text) { return $text }
    return $Default
}

# Una sorgente e' "Repository" se le PR vanno nel ramo principale, "Repository:ramo" se vanno nel ramo
# di sviluppo e arrivano nel principale con una promozione.
function ConvertTo-Source([string]$Text) {
    $name, $development = $Text -split ':', 2
    return [pscustomobject]@{ Name = $name.Trim(); DevelopmentBranch = "$development".Trim() }
}

function Get-RegistrationSettings {
    $sources = @(Split-List (Get-Setting $env:ADR_REGISTER_SOURCES '') | ForEach-Object { ConvertTo-Source $_ })
    if (-not $sources) { throw 'ADR_REGISTER_SOURCES e'' obbligatoria: i repository sorgente, es. "Repo" o "Repo:dev"' }
    return @{
        Sources            = $sources
        DecisionsDirectory = Get-Setting $env:DECISIONS_DIRECTORY 'docs/decisions'
        BaselineFile       = Get-Setting $env:ADR_REGISTER_BASELINE '.decisions-baseline'
        PendingFile        = Get-Setting $env:ADR_REGISTER_PENDING '.decisions-pending'
        BaseBranch         = (Get-Setting $env:BASE_BRANCH 'main') -replace '^refs/heads/', ''
        TargetBranch       = (Get-Setting $env:TARGET_BRANCH 'main') -replace '^refs/heads/', ''
        SourceBranch       = (Get-Setting $env:SOURCE_BRANCH (Get-Setting $env:TARGET_BRANCH 'main')) -replace '^refs/heads/', ''
        DescriptionFile    = Get-Setting $env:ADR_REGISTER_DESCRIPTION_FILE ''
        CollectionUri      = "$env:SYSTEM_COLLECTIONURI".TrimEnd('/')
        Project            = "$env:SYSTEM_TEAMPROJECT"
        AccessToken        = "$env:SYSTEM_ACCESSTOKEN"
    }
}

function Get-FullPath([string]$Path) {
    return [IO.Path]::GetFullPath($Path, (Get-Location).Path)
}

function Invoke-RegistrationGit {
    $authorization = if ($env:SYSTEM_ACCESSTOKEN) { @('-c', "http.extraheader=AUTHORIZATION: bearer $env:SYSTEM_ACCESSTOKEN") } else { @() }
    $output = git @authorization @args 2>&1
    if ($LASTEXITCODE -ne 0) { throw "git $($args -join ' '): $output" }
    return @($output | ForEach-Object { "$_" })
}

function Invoke-DevOpsApi($Settings, [string]$Path, [string]$Method = 'GET', $Body, [string]$ContentType = 'application/json') {
    $separator = if ($Path.Contains('?')) { '&' } else { '?' }
    $project = [uri]::EscapeDataString($Settings.Project)
    $parameters = @{
        Method                  = $Method
        Uri                     = "$($Settings.CollectionUri)/$project/_apis/$Path${separator}api-version=$ApiVersion"
        Headers                 = @{ Authorization = "Bearer $($Settings.AccessToken)" }
        ResponseHeadersVariable = 'responseHeaders'
    }
    if ($null -ne $Body) {
        $parameters.Body = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Body -Depth 10))
        $parameters.ContentType = "$ContentType; charset=utf-8"
    }
    $response = Invoke-RestMethod @parameters
    return [pscustomobject]@{ Body = $response; Headers = $responseHeaders }
}

function Get-Header($Response, [string]$Name) {
    $key = @($Response.Headers.Keys | Where-Object { $_ -ieq $Name }) | Select-Object -First 1
    if (-not $key) { return '' }
    return "$(@($Response.Headers[$key])[0])"
}

# La finestra si chiude sull'orologio del server, lo stesso che data il completamento delle PR: una PR
# completata dopo resta per la run successiva.
function Get-ServerNow($Settings) {
    $response = Invoke-DevOpsApi $Settings 'git/repositories'
    $date = Get-Header $response 'Date'
    if ($date) { return [DateTimeOffset]::Parse($date, [Globalization.CultureInfo]::InvariantCulture).ToUniversalTime() }
    return [DateTimeOffset]::UtcNow
}

function Get-RepositoryPath([string]$Repository) {
    return "git/repositories/$([uri]::EscapeDataString($Repository))"
}

function Get-IntegrationBranch($Settings, [string]$Repository) {
    if ($Settings.SourceBranch -eq 'main') { return 'main' }
    $heads = @((Invoke-DevOpsApi $Settings "$(Get-RepositoryPath $Repository)/refs?filter=heads/$([uri]::EscapeDataString($Settings.SourceBranch))").Body.value)
    if (@($heads | Where-Object { $_.name -eq "refs/heads/$($Settings.SourceBranch)" }).Count) { return $Settings.SourceBranch }
    return 'main'
}

function Get-CompletedPullRequests($Settings, [string]$Repository, [string]$Branch, [DateTimeOffset]$From, [DateTimeOffset]$To) {
    $criteria = "searchCriteria.status=completed&searchCriteria.targetRefName=refs/heads/$Branch" +
    "&searchCriteria.queryTimeRangeType=closed&searchCriteria.minTime=$($From.ToString('o'))&searchCriteria.maxTime=$($To.ToString('o'))"
    $found = [Collections.Generic.List[object]]::new()
    for ($skip = 0; ; $skip += $PageSize) {
        $page = @((Invoke-DevOpsApi $Settings "$(Get-RepositoryPath $Repository)/pullrequests?$criteria&`$top=$PageSize&`$skip=$skip").Body.value)
        $page | ForEach-Object { $found.Add($_) }
        if ($page.Count -lt $PageSize) { break }
    }
    return @($found | Where-Object {
            $closed = [DateTimeOffset]$_.closedDate
            $closed -gt $From -and $closed -le $To
        })
}

function Get-PullRequestCommitMessages($Settings, [string]$Repository, [int]$PullRequest) {
    $messages = [Collections.Generic.List[string]]::new()
    $token = ''
    do {
        $continuation = if ($token) { "&continuationToken=$([uri]::EscapeDataString($token))" } else { '' }
        $response = Invoke-DevOpsApi $Settings "$(Get-RepositoryPath $Repository)/pullRequests/$PullRequest/commits?`$top=$PageSize$continuation"
        @($response.Body.value) | ForEach-Object { $messages.Add("$($_.comment)") }
        $token = Get-Header $response 'x-ms-continuationtoken'
    } while ($token)
    return $messages
}

function Get-PullRequest($Settings, [int]$Id) {
    return (Invoke-DevOpsApi $Settings "git/pullrequests/$Id").Body
}

# Una PR verso il ramo di sviluppo che parte dal ramo principale, dal ramo di integrazione o dal ramo sorgente della
# promozione e' un back-merge o una promozione intermedia: riporta lavoro gia' contato, non lavoro nuovo.
function Get-FlowBranches($Source, [string]$Branch, $Promotion) {
    $names = @('main', $Branch, $Source.DevelopmentBranch)
    $branches = @($names | ForEach-Object { "refs/heads/$_" }) + "$($Promotion.sourceRefName)"
    return @($branches | Where-Object { $_ } | Sort-Object -Unique)
}

function Test-DevelopmentPullRequest($PullRequest, $Source, [string[]]$FlowBranches) {
    return $PullRequest.status -eq 'completed' -and $PullRequest.repository.name -eq $Source.Name -and
    $PullRequest.targetRefName -eq "refs/heads/$($Source.DevelopmentBranch)" -and
    $FlowBranches -notcontains "$($PullRequest.sourceRefName)"
}

# Azure Repos chiude ogni PR con il commit "Merged PR <numero>: <titolo>": i commit di una promozione
# nominano cosi' le PR che porta nel ramo principale, anche quelle passate da un ramo intermedio.
function Get-DevelopmentPullRequests($Settings, $Source, $Integration, [string]$Branch) {
    if (-not $Source.DevelopmentBranch) { return @([int]$Integration.pullRequestId) }
    $flowBranches = Get-FlowBranches $Source $Branch $Integration
    $ids = @(Get-PullRequestCommitMessages $Settings $Source.Name $Integration.pullRequestId |
        Where-Object { $_ -match '^Merged PR (\d+):' } | ForEach-Object { [int]$Matches[1] } | Sort-Object -Unique)
    return @($ids | Where-Object { Test-DevelopmentPullRequest (Get-PullRequest $Settings $_) $Source $flowBranches })
}

function Get-LinkedWorkItems($Settings, [string]$Repository, [int]$PullRequest) {
    return @((Invoke-DevOpsApi $Settings "$(Get-RepositoryPath $Repository)/pullRequests/$PullRequest/workitems").Body.value | ForEach-Object { [int]$_.id } | Sort-Object)
}

function Get-IntegrationBranches($Settings) {
    $branches = @{}
    foreach ($source in $Settings.Sources) { $branches[$source.Name] = Get-IntegrationBranch $Settings $source.Name }
    return $branches
}

function New-Integration($Source, [string]$Branch, [int]$PullRequest, $Promotion, $Closed, [int[]]$WorkItems = @()) {
    return [pscustomobject]@{
        Repository  = $Source.Name
        Branch      = $Branch
        PullRequest = $PullRequest
        Promotion   = $Promotion
        Closed      = [DateTimeOffset]$Closed
        WorkItems   = $WorkItems
    }
}

function Get-Integrations($Settings, [hashtable]$Branches, [DateTimeOffset]$From, [DateTimeOffset]$To) {
    $integrations = foreach ($source in $Settings.Sources) {
        $branch = $Branches[$source.Name]
        foreach ($integration in Get-CompletedPullRequests $Settings $source.Name $branch $From $To) {
            $promotion = if ($source.DevelopmentBranch) { [int]$integration.pullRequestId } else { $null }
            foreach ($pullRequest in Get-DevelopmentPullRequests $Settings $source $integration $branch) {
                New-Integration $source $branch $pullRequest $promotion $integration.closedDate (Get-LinkedWorkItems $Settings $source.Name $pullRequest)
            }
        }
    }
    return @($integrations | Sort-Object Closed, PullRequest)
}

function Get-Task($Settings, [int]$Id) {
    $item = (Invoke-DevOpsApi $Settings "wit/workitems/$Id").Body
    if ($item.fields.'System.WorkItemType' -ne 'Task') { return $null }
    $format = if ($item.multilineFieldsFormat) { "$($item.multilineFieldsFormat.'System.Description')" } else { 'html' }
    return [pscustomobject]@{
        Id           = $Id
        Title        = "$($item.fields.'System.Title')"
        Description  = "$($item.fields.'System.Description')"
        IsMarkdown   = $format -eq 'markdown'
    }
}

function Read-BaseBranchFile($Settings, [string]$Path) {
    $object = "refs/remotes/origin/$($Settings.BaseBranch):$($Path -replace '\\', '/' -replace '^\./', '')"
    git cat-file -e $object 2>$null
    $found = $LASTEXITCODE -eq 0
    $global:LASTEXITCODE = 0
    if (-not $found) { return $null }
    return (Invoke-RegistrationGit show $object) -join "`n"
}

# Il punto di partenza e le decisioni in attesa sono quelli del ramo di base: la bozza non ne ha di suoi, riparte ogni
# volta dal documento ufficiale.
function Read-Baseline($Settings) {
    $remote = Invoke-RegistrationGit ls-remote origin "refs/heads/$($Settings.BaseBranch)"
    if (-not "$remote".Trim()) { return $null }
    Invoke-RegistrationGit fetch -q origin "+refs/heads/$($Settings.BaseBranch):refs/remotes/origin/$($Settings.BaseBranch)" | Out-Null
    $text = Read-BaseBranchFile $Settings $Settings.BaselineFile
    if ($null -eq $text) { return $null }
    return [DateTimeOffset]::Parse($text.Trim(), [Globalization.CultureInfo]::InvariantCulture).ToUniversalTime()
}

function Save-Baseline($Settings, [DateTimeOffset]$Instant) {
    $path = Get-FullPath $Settings.BaselineFile
    New-Item -ItemType Directory -Force -Path (Split-Path $path) | Out-Null
    [IO.File]::WriteAllText($path, "$($Instant.UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ'))`n")
}

function Get-Frontmatter([string]$Content) {
    $fields = @{}
    $lines = $Content -split "`r?`n"
    if ($lines[0] -ne '---') { return $fields }
    $end = [Array]::IndexOf($lines, '---', 1)
    if ($end -lt 1) { return $fields }
    $lines[1..($end - 1)] | Where-Object { $_ -match '^([\w-]+):\s*(.*)$' } | ForEach-Object { $fields[$Matches[1]] = $Matches[2].Trim() }
    return $fields
}

function Get-Corpus($Settings) {
    $directory = Get-FullPath $Settings.DecisionsDirectory
    $files = if (Test-Path $directory) { @(Get-ChildItem $directory -File | Where-Object Name -Match $DecisionFilePattern) } else { @() }
    $tasks = @{}
    $last = 0
    foreach ($file in $files) {
        $last = [math]::Max($last, [int]$file.Name.Substring(0, 4))
        $task = (Get-Frontmatter ([IO.File]::ReadAllText($file.FullName)))['task']
        if ($task) { $tasks[[int]$task] = $file.BaseName }
    }
    return @{ Directory = $directory; Tasks = $tasks; Last = $last }
}

function ConvertTo-Slug([string]$Title) {
    $plain = -join ($Title.Normalize([Text.NormalizationForm]::FormD).ToCharArray() |
        Where-Object { [Globalization.CharUnicodeInfo]::GetUnicodeCategory($_) -ne 'NonSpacingMark' })
    $words = @($plain.ToLowerInvariant() -split '[^a-z0-9]+' | Where-Object { $_ })
    $slug = ''
    foreach ($word in $words) {
        $next = if ($slug) { "$slug-$word" } else { $word }
        if ($slug -and $next.Length -gt $SlugLength) { break }
        $slug = $next
    }
    if ($slug) { return $slug }
    return 'decisione'
}

function Get-CorpusDecisionStatus($Corpus, [string]$Id) {
    $path = Join-Path $Corpus.Directory "$Id.md"
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    return Get-DecisionFrontmatterStatus ([IO.File]::ReadAllText($path))
}

function New-DecisionContent($Decision, $Integration, [string]$Supersedes) {
    $front = @('---', 'status: accepted', 'version: 1', "date: $($Integration.Closed.UtcDateTime.ToString('yyyy-MM-dd'))", "task: $($Decision.Task)", "pull-request: $($Integration.PullRequest)")
    if ($Integration.Promotion) { $front += "promotion: $($Integration.Promotion)" }
    if ($Supersedes) { $front += "supersedes: $Supersedes" }
    $text = $Decision.Markdown.TrimEnd() + "`n"
    if (-not @(Get-DecisionHeadings $Decision.Markdown 1)) { $text = "# $($Decision.Title)`n`n$text" }
    return (($front + '---' + '') -join "`n") + "`n" + $text
}

# La sostituita cambia solo stato e rimando alla sostituta: il resto del testo resta com'e'.
function Set-Superseded([string]$Content, [string]$By) {
    $newline = if ($Content.Contains("`r`n")) { "`r`n" } else { "`n" }
    $lines = [Collections.Generic.List[string]]($Content -split [regex]::Escape($newline))
    $lines.RemoveAll([Predicate[string]] { param($line) $line -match '^superseded-by:' }) | Out-Null
    $end = $lines.IndexOf('---', 1)
    $status = $lines.FindIndex(1, $end - 1, [Predicate[string]] { param($line) $line -match '^status:' })
    if ($status -lt 0) { $lines.Insert($end, ''); $status = $end }
    $lines[$status] = 'status: superseded'
    $lines.Insert($status + 1, "superseded-by: $By")
    return $lines -join $newline
}

function Get-CorpusIssues($Settings) {
    $script = Join-Path $PSScriptRoot 'Test-AdrCorpus.ps1'
    $environment = @{ DECISIONS_DIRECTORY = $Settings.DecisionsDirectory; TARGET_BRANCH = $Settings.TargetBranch; GATE_MODE = 'enforce' }
    $saved = @{}
    foreach ($name in $environment.Keys) { $saved[$name] = [Environment]::GetEnvironmentVariable($name); [Environment]::SetEnvironmentVariable($name, $environment[$name]) }
    try { $output = & pwsh -NoProfile -NonInteractive -File $script 2>&1 }
    finally { foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) } }
    $global:LASTEXITCODE = 0
    return @($output | ForEach-Object { "$_" } | Where-Object { $_ -match '^##vso\[task\.logissue type=error\](.*)$' } | ForEach-Object { $Matches[1] })
}

function Restore-Files([hashtable]$Originals) {
    foreach ($path in $Originals.Keys) {
        if ($null -eq $Originals[$path]) { Remove-Item -Force $path -ErrorAction SilentlyContinue }
        else { [IO.File]::WriteAllText($path, $Originals[$path]) }
    }
}

function Add-Decision($Settings, $Corpus, $Task, $Integration, [string[]]$KnownIssues) {
    $markdown = ConvertTo-DecisionMarkdown $Task.Description $Task.IsMarkdown
    $reasons = @(Get-TaskDecisionIssues $markdown { param($Context, $Id) Get-CorpusDecisionStatus $Context $Id } $Corpus)
    if ($reasons) { return @{ Registered = $null; Reasons = $reasons } }

    $decision = @{ Task = $Task.Id; Markdown = $markdown; Title = Get-TaskDecisionTitle $markdown $Task.Title }
    $number = $Corpus.Last + 1
    $id = '{0:D4}-{1}' -f $number, (ConvertTo-Slug $decision.Title)
    $path = Join-Path $Corpus.Directory "$id.md"
    $supersedes = Get-SupersededDecision $markdown
    $originals = @{ $path = $null }
    New-Item -ItemType Directory -Force -Path $Corpus.Directory | Out-Null
    [IO.File]::WriteAllText($path, (New-DecisionContent $decision $Integration $supersedes))
    $replaced = if ($supersedes) { Join-Path $Corpus.Directory "$supersedes.md" }
    if ($replaced -and (Test-Path $replaced -PathType Leaf)) {
        $originals[$replaced] = [IO.File]::ReadAllText($replaced)
        [IO.File]::WriteAllText($replaced, (Set-Superseded $originals[$replaced] $id))
    }

    $issues = @(Get-CorpusIssues $Settings | Where-Object { $KnownIssues -notcontains $_ })
    if ($issues) {
        Restore-Files $originals
        return @{ Registered = $null; Reasons = $issues }
    }
    $Corpus.Last = $number
    $Corpus.Tasks[$Task.Id] = $id
    return @{ Registered = $id; Reasons = @() }
}

function Get-IntegrationLabel($Integration) {
    $label = "PR $($Integration.PullRequest) di $($Integration.Repository)"
    if ($Integration.Promotion) { $label += ", promossa con la PR $($Integration.Promotion)" }
    return $label
}

function Test-TaskHandled($Run, [int]$Task) {
    return $Run.Seen.ContainsKey($Task) -or $Run.Corpus.Tasks.ContainsKey($Task)
}

function New-PendingDecision([int]$Task, $Integration, [string[]]$Reasons) {
    return [pscustomobject]@{ Task = $Task; Integration = Get-IntegrationLabel $Integration; Reasons = @($Reasons); Record = $Integration }
}

function Get-PendingDecisionMessage($Pending) {
    return "Decisione del Task $($Pending.Task) non registrata ($($Pending.Integration)): $($Pending.Reasons -join '; ')"
}

function ConvertTo-PendingText([object[]]$Pending) {
    $entries = @($Pending | Sort-Object Task | ForEach-Object {
            [ordered]@{
                task        = $_.Task
                repository  = $_.Record.Repository
                branch      = $_.Record.Branch
                pullRequest = $_.Record.PullRequest
                promotion   = $_.Record.Promotion
                closed      = $_.Record.Closed.UtcDateTime.ToString('o')
                reasons     = @($_.Reasons)
            }
        })
    return (ConvertTo-Json -InputObject $entries -Depth 5) + "`n"
}

function ConvertFrom-PendingText([string]$Text) {
    if (-not $Text.Trim()) { return @() }
    return @($Text | ConvertFrom-Json | ForEach-Object {
            $source = [pscustomobject]@{ Name = $_.repository }
            $integration = New-Integration $source $_.branch $_.pullRequest $_.promotion ([DateTimeOffset]$_.closed)
            New-PendingDecision $_.task $integration @($_.reasons)
        })
}

function Read-PendingDecisions($Settings) {
    return @(ConvertFrom-PendingText "$(Read-BaseBranchFile $Settings $Settings.PendingFile)")
}

function Save-PendingDecisions($Settings, [object[]]$Pending) {
    $path = Get-FullPath $Settings.PendingFile
    if (-not $Pending) {
        Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        return
    }
    New-Item -ItemType Directory -Force -Path (Split-Path $path) | Out-Null
    [IO.File]::WriteAllText($path, (ConvertTo-PendingText $Pending))
}

# La verifica dopo la PR del documento: i Task in attesa nel checkout, con la loro integrazione e i motivi.
function Get-PendingDecisionIssues([string]$Path) {
    $full = Get-FullPath $Path
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { return @() }
    return @(ConvertFrom-PendingText ([IO.File]::ReadAllText($full)) | ForEach-Object { Get-PendingDecisionMessage $_ })
}

function New-RegistrationRun($Settings) {
    return @{
        Corpus      = Get-Corpus $Settings
        KnownIssues = @(Get-CorpusIssues $Settings)
        Registered  = [Collections.Generic.List[string]]::new()
        Rejected    = [Collections.Generic.List[object]]::new()
        Lines       = [Collections.Generic.List[string]]::new()
        Seen        = @{}
    }
}

function Register-IntegratedTask($Settings, $Run, $Task, $Integration) {
    $result = Add-Decision $Settings $Run.Corpus $Task $Integration $Run.KnownIssues
    if ($result.Registered) {
        $Run.Registered.Add($result.Registered)
        $Run.Lines.Add("- $($result.Registered): Task $($Task.Id), $(Get-IntegrationLabel $Integration)")
        return
    }
    $Run.Rejected.Add((New-PendingDecision $Task.Id $Integration $result.Reasons))
}

function Register-WorkItem($Settings, $Run, [int]$WorkItem, $Integration) {
    if (Test-TaskHandled $Run $WorkItem) { return }
    $Run.Seen[$WorkItem] = $true
    $task = Get-Task $Settings $WorkItem
    if ($task) { Register-IntegratedTask $Settings $Run $task $Integration }
}

function Get-RunDescription($Run) {
    $lines = @()
    if ($Run.Registered.Count) { $lines += @('Decisioni dei Task arrivati nel ramo principale:') + $Run.Lines }
    if ($Run.Rejected.Count) {
        $lines += 'Task in attesa di una decisione valida, riprovati alla run successiva:'
        $lines += @($Run.Rejected | ForEach-Object { "- Task $($_.Task) ($($_.Integration)): $($_.Reasons -join '; ')" })
    }
    return $lines
}

function Save-Description($Settings, [string[]]$Lines) {
    if (-not $Settings.DescriptionFile) { return }
    $path = Get-FullPath $Settings.DescriptionFile
    New-Item -ItemType Directory -Force -Path (Split-Path $path) | Out-Null
    [IO.File]::WriteAllText($path, ($Lines -join "`n") + "`n")
}

function New-Outcome([string]$Status, [string[]]$Lines, [bool]$Publish, [string[]]$Registered = @(), [object[]]$Rejected = @()) {
    return @{ Status = $Status; Lines = $Lines; Publish = $Publish; Registered = $Registered; Rejected = $Rejected }
}

# I Task in attesa si riprovano prima delle integrazioni nuove. Una decisione respinta non ferma le altre: il punto di
# partenza avanza e il Task resta in attesa, cosi' il documento esce e la verifica dopo la sua PR fa fallire la run.
function Invoke-DecisionRegistration($Settings) {
    $now = Get-ServerNow $Settings
    $baseline = Read-Baseline $Settings
    if (-not $baseline) {
        Save-Baseline $Settings $now
        $lines = @("Punto di partenza della registrazione: $($now.UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ'))")
        Save-Description $Settings $lines
        return New-Outcome 'baseline' $lines $true
    }

    $run = New-RegistrationRun $Settings
    $pending = @(Read-PendingDecisions $Settings)
    foreach ($decision in $pending) { Register-WorkItem $Settings $run $decision.Task $decision.Record }
    $branches = Get-IntegrationBranches $Settings
    foreach ($integration in Get-Integrations $Settings $branches $baseline $now) {
        foreach ($workItem in $integration.WorkItems) { Register-WorkItem $Settings $run $workItem $integration }
    }

    $pendingChanged = (ConvertTo-PendingText $run.Rejected) -ne (ConvertTo-PendingText $pending)
    if (-not $run.Registered.Count -and -not $pendingChanged) {
        if ($run.Rejected.Count) { Save-Description $Settings (Get-RunDescription $run) }
        return New-Outcome 'unchanged' (@('Nessuna decisione da registrare') + (Get-RunDescription $run)) $false @() $run.Rejected
    }
    Save-Baseline $Settings $now
    Save-PendingDecisions $Settings $run.Rejected
    $lines = Get-RunDescription $run
    Save-Description $Settings $lines
    $status = if ($run.Rejected.Count) { 'pending' } else { 'registered' }
    return New-Outcome $status $lines $true $run.Registered $run.Rejected
}
