# SPDX-License-Identifier: Apache-2.0

# Aggiornamento della documentazione nella run del documento (Update-Documentation.ps1). Il cambiamento e' la
# differenza delle cartelle osservate fra il ramo di base del documento e il checkout, dove i passi precedenti della
# run hanno scritto modello e decisioni. Il modello linguistico risponde prima con il piano dei documenti da cambiare,
# poi con il testo di un documento per risposta: il testo di tutti i documenti in una risposta sola supera il massimo
# di uscita del modello quando il cambiamento ne tocca molti. Piano e documenti scritti vanno subito sul ramo delle
# stesure con l'impronta del cambiamento, cosi' una run interrotta riprende dai documenti mancanti e il lavoro pagato
# non si ripaga. Le verifiche della documentazione giudicano i documenti scritti, e un rilievo nuovo rimanda al modello
# solo i documenti che cita. Il passo non apre PR: la PR della run porta i documenti. Un rifiuto a ogni stesura fa
# fallire il passo con i motivi dell'ultima stesura, e la run successiva riscrive i documenti scartati.

. "$PSScriptRoot/../LanguageModel/LanguageModel.ps1"
. "$PSScriptRoot/../Common/DocumentLanguage.ps1"
. "$PSScriptRoot/../Common/SideBranchStore.ps1"

$DefaultVerifications = @('Adr/Test-AdrCorpus.ps1', 'Arc42/Test-Arc42Document.ps1', 'Documentation/Test-Documentation.ps1', 'Mermaid/Test-MermaidDiagrams.ps1', 'Mermaid/Test-DiagramFlows.ps1')
$DecisionFilePattern = '^\d{4}-[a-z0-9-]+\.md$'
$RequestTimeoutSeconds = 900
# I commit del ramo delle stesure non avviano le pipeline con trigger sui rami.
$SkipCi = '[skip ci]'

$UpdateInstructions = @'
Aggiorni la documentazione di architettura dopo un cambiamento arrivato nel ramo principale. Il messaggio
riporta il cambiamento (i commit con le differenze delle decisioni e del modello del sistema), l'indice
delle decisioni, e i documenti che puoi riscrivere, ognuno con il suo percorso: le sezioni del documento,
le guide e le decisioni che il cambiamento tocca o che descrivono il codice, nel testo di partenza.

Porta nel testo cio' che il cambiamento introduce:
- una decisione nuova: la sezione che tratta il suo argomento spiega la scelta e rimanda alla decisione con
  un link relativo al suo file;
- una decisione che ne sostituisce un'altra: il testo spiega la scelta nuova e non presenta piu' la
  decisione sostituita come scelta in vigore;
- un elemento nuovo, cambiato o tolto nel modello del sistema (applicazioni, componenti, comunicazioni,
  risorse di un ambiente): la sezione che lo tratta lo spiega e ne dice il ruolo;
- una classe nuova o cambiata nel codice governato da una decisione: la struttura e il flusso nel codice di
  quella decisione la mostrano. L'esito di una decisione non cambia mai.

Cambia solo cio' che il cambiamento richiede e segui la guida di stile. L'intestazione dei metadati di una
decisione e la sua sezione delle versioni non si toccano: la versione la scrive la pipeline.

Il lavoro si fa in due passi, e il messaggio dice quale.

Con PIANO RICHIESTO rispondi con:
- documents: un elemento per ogni documento da cambiare. path e' il percorso come nel messaggio; changes dice
  che cosa cambia in quel documento; note, solo per una decisione, dice in poche parole che cosa cambia, per
  la voce della sua versione nuova; per gli altri documenti note e' vuota.
- summary: che cosa aggiorni e perche', in poche frasi.
Se il cambiamento non chiede di cambiare nulla, documents e' vuoto.

Con DOCUMENTO DA SCRIVERE rispondi con text, il testo intero nuovo di quel solo documento, come dice il piano e
coerente con i testi gia' scritti degli altri documenti.

Se il messaggio riporta un piano o una stesura scartati, la risposta nuova evita i motivi dello scarto.
'@

function Split-List([string]$Value) {
    return @("$Value" -split ';' | ForEach-Object Trim | Where-Object { $_ })
}

# Una variabile della pipeline non definita arriva come la sua macro, $(nome), non come stringa vuota.
function Get-Setting([string]$Value, [string]$Default) {
    $text = "$Value".Trim() -replace '^\$\(.*\)$', ''
    if ($text) { return $text }
    return $Default
}

function Get-UpdateSettings {
    $docs = Get-Setting $env:DOCS_DIRECTORY 'docs/architecture'
    $decisions = Get-Setting $env:DECISIONS_DIRECTORY 'docs/decisions'
    $changePaths = Split-List $env:DOCS_UPDATE_CHANGE_PATHS
    $verifications = Split-List $env:DOCS_UPDATE_VERIFICATIONS
    return @{
        DocsDirectory      = $docs
        DecisionsDirectory = $decisions
        Guides             = Split-List $env:DOCS_UPDATE_GUIDES
        ChangePaths        = if ($changePaths) { $changePaths } else { @($decisions, "$docs/c4/generated") }
        ChangeFile         = Get-Setting $env:DOCS_UPDATE_CHANGE_FILE '.documentation-change'
        ChangesBranch      = (Get-Setting $env:DOCS_UPDATE_CHANGES_BRANCH 'documentation-changes') -replace '^refs/heads/', ''
        Verifications      = if ($verifications) { $verifications } else { $DefaultVerifications }
        MaxDrafts          = [math]::Max(1, [int](Get-Setting $env:DOCS_UPDATE_MAX_DRAFTS '3'))
        StyleGuide         = Get-Setting $env:STYLE_GUIDE ''
        OriginDirectory    = Get-Setting $env:DOCS_UPDATE_ORIGIN_DIRECTORY ''
        DescriptionFile    = Get-Setting $env:DOCS_UPDATE_DESCRIPTION_FILE ''
        Provider           = $env:DOCS_UPDATE_PROVIDER
        Endpoint           = Get-Setting $env:DOCS_UPDATE_ENDPOINT ''
        Model              = $env:DOCS_UPDATE_MODEL
        ReasoningEffort    = Get-Setting $env:DOCS_UPDATE_REASONING_EFFORT 'high'
        MaxTokens          = [int]"0$env:DOCS_UPDATE_MAX_TOKENS"
        AccessToken        = $env:DOCS_UPDATE_TOKEN
        BaseBranch         = (Get-Setting $env:BASE_BRANCH 'main') -replace '^refs/heads/', ''
        TargetBranch       = (Get-Setting $env:TARGET_BRANCH 'main') -replace '^refs/heads/', ''
    }
}

function Get-FullPath([string]$Path) {
    return [IO.Path]::GetFullPath($Path, (Get-Location).Path)
}

function Get-RelativePath([string]$Path) {
    return [IO.Path]::GetRelativePath((Get-Location).Path, $Path) -replace '\\', '/'
}

function Invoke-UpdateGit {
    $output = git @args 2>&1
    if ($LASTEXITCODE -ne 0) { throw "git $($args -join ' '): $output" }
    return @($output | ForEach-Object { "$_" })
}

function Get-ContentFingerprint([string]$Text) {
    $bytes = [Text.Encoding]::UTF8.GetBytes(($Text -replace "`r`n", "`n"))
    return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
}

function Get-UpdateGitAuthorization {
    if ($env:SYSTEM_ACCESSTOKEN) { return @('-c', "http.extraheader=AUTHORIZATION: bearer $env:SYSTEM_ACCESSTOKEN") }
    return @()
}

# Il ramo arriva come refs/remotes/origin/<ramo>; un ramo che non esiste ancora, come la bozza alla prima run, non
# ha riferimento.
function Get-BranchReference([string]$Branch) {
    $authorization = Get-UpdateGitAuthorization
    if (-not "$(Invoke-UpdateGit @authorization ls-remote origin "refs/heads/$Branch")".Trim()) { return $null }
    Invoke-UpdateGit @authorization fetch -q origin "+refs/heads/${Branch}:refs/remotes/origin/$Branch" | Out-Null
    return "refs/remotes/origin/$Branch"
}

# Il checkout porta file scritti e non salvati dai passi precedenti, anche nuovi: un indice a parte li confronta con
# il ramo di base senza toccare l'indice del checkout. L'indice prende tutto il checkout perche' git rifiuta una
# cartella osservata che non esiste ancora, come il modello generato alla prima run.
function Invoke-WorkingTreeDiff($Settings, [string]$Base, [string[]]$Options) {
    $index = [IO.Path]::GetTempFileName()
    $previous = $env:GIT_INDEX_FILE
    try {
        $env:GIT_INDEX_FILE = $index
        Invoke-UpdateGit read-tree HEAD | Out-Null
        Invoke-UpdateGit add -A | Out-Null
        $diff = @('-c', 'core.quotePath=false', 'diff', '--cached', '--no-color', '--no-ext-diff') + $Options + @($Base, '--') + $Settings.ChangePaths
        return @(Invoke-UpdateGit @diff)
    }
    finally {
        $env:GIT_INDEX_FILE = $previous
        Remove-Item $index -ErrorAction SilentlyContinue
    }
}

function Get-Change($Settings) {
    $base = Get-BranchReference $Settings.BaseBranch
    if (-not $base) { throw "ramo di base $($Settings.BaseBranch) assente dall'origin" }
    $files = @(Invoke-WorkingTreeDiff $Settings $base @('--name-only') | Where-Object { $_ })
    if (-not $files) { return @{ Files = @(); Text = ''; Fingerprint = ''; Subjects = @() } }
    $text = (Invoke-WorkingTreeDiff $Settings $base @()) -join "`n"
    return @{ Files = $files; Text = $text; Fingerprint = Get-ContentFingerprint $text; Subjects = $files }
}

# Un rifiuto salvato da una run precedente non si riprende: il cambiamento si ritenta con una stesura nuova. Una voce
# parziale porta il piano e i documenti gia' scritti di una run interrotta.
$PartialStatus = 'partial'

function Test-ResumableRecord($Record) {
    return "$($Record.status)" -ne 'rejected'
}

function New-RecordedChange([string]$Reference, [string]$Source, $Record) {
    return @{
        Reference = $Reference; Source = $Source; Change = "$($Record.change)"; Status = "$($Record.status)"
        Documents = @($Record.documents | Where-Object { $_ }); Plan = @($Record.plan | Where-Object { $_ }); Summary = "$($Record.summary)"
    }
}

function Read-DocumentedChange($Settings) {
    $target = Get-BranchReference $Settings.TargetBranch
    if (-not $target) { return $null }
    $object = "${target}:$($Settings.ChangeFile -replace '\\', '/' -replace '^\./', '')"
    git cat-file -e $object 2>$null
    $found = $LASTEXITCODE -eq 0
    $global:LASTEXITCODE = 0
    if (-not $found) { return $null }
    $record = (Invoke-UpdateGit show $object) -join "`n" | ConvertFrom-Json
    if (-not (Test-ResumableRecord $record)) { return $null }
    return New-RecordedChange $target "da $($Settings.TargetBranch)" $record
}

function Save-DocumentedChange($Settings, $Change, [string]$Status, [string[]]$Documents) {
    $path = Get-FullPath $Settings.ChangeFile
    New-Item -ItemType Directory -Force -Path (Split-Path $path) | Out-Null
    $record = [ordered]@{ change = $Change.Fingerprint; status = $Status; documents = @($Documents) }
    [IO.File]::WriteAllText($path, (ConvertTo-Json -InputObject $record -Depth 3) + "`n")
}

# Il ramo delle stesure tiene il lavoro pagato dell'ultimo cambiamento di ogni ramo di destinazione, sotto il nome del
# ramo: una run fallita dopo l'aggiornamento non ha aperto la PR, e la successiva lo riprende da li', anche verso un
# altro ramo, cercando l'impronta fra le voci di tutti i rami.
$StoredRecord = 'record.json'
# Le voci salvate sotto l'impronta del cambiamento, prima della voce per ramo, si tolgono al primo salvataggio.
$LegacyStoredEntry = '^[0-9a-f]{64}/'

function Read-StoredRecord([string]$Reference, [string]$Path) {
    try { return Read-SideStoreJson $Reference $Path }
    catch { return $null }
}

function Get-StoredEntries([string]$Reference, [string]$Preferred) {
    $folders = @(Get-SideStorePaths $Reference | Where-Object { $_.EndsWith("/$StoredRecord") } | ForEach-Object { $_.Substring(0, $_.Length - $StoredRecord.Length - 1) })
    return @($folders | Where-Object { $_ -eq $Preferred }) + @($folders | Where-Object { $_ -ne $Preferred })
}

function Read-StoredChange($Settings, $Change) {
    $reference = Update-SideStore $Settings.ChangesBranch
    foreach ($folder in Get-StoredEntries $reference $Settings.TargetBranch) {
        $record = Read-StoredRecord $reference "$folder/$StoredRecord"
        if (-not $record -or "$($record.change)" -ne $Change.Fingerprint -or -not (Test-ResumableRecord $record)) { continue }
        return New-RecordedChange "${reference}:$folder" "dal ramo $($Settings.ChangesBranch)" $record
    }
    return $null
}

function Save-StoredChange($Settings, $Change, [string]$Status, [string[]]$Documents, $Draft) {
    $folder = $Settings.TargetBranch
    $record = [ordered]@{ change = $Change.Fingerprint; status = $Status; documents = @($Documents) }
    if ($Draft) {
        $record.plan = @($Draft.Plan | ForEach-Object { [ordered]@{ path = $_.Path; changes = $_.Changes; note = $_.Note } })
        $record.summary = $Draft.Summary
    }
    $files = [ordered]@{ "$folder/$StoredRecord" = (ConvertTo-Json -InputObject $record -Depth 3) + "`n" }
    foreach ($document in $Documents) { $files["$folder/$document"] = Get-Item -LiteralPath (Get-FullPath $document) }
    $removed = @("^$([regex]::Escape($folder))/", $LegacyStoredEntry)
    try { Save-SideStoreFiles $Settings.ChangesBranch $files @("docs: record the documentation of change $($Change.Fingerprint) for $folder", $SkipCi) $removed }
    catch {
        $script:UnsavedChange = "stesura non salvata sul ramo $($Settings.ChangesBranch): $($_.Exception.Message)"
        Write-Host "##vso[task.logissue type=warning]$script:UnsavedChange"
    }
}

# Il piano e i documenti scritti finora, salvati appena scritti: una run interrotta li riprende senza ripagarli.
function Save-PartialChange($Settings, $Change, $Draft) {
    Save-StoredChange $Settings $Change $PartialStatus @($Draft.Written) $Draft
}

function Save-ChangeOutcome($Settings, $Change, [string]$Status, [string[]]$Documents) {
    Save-DocumentedChange $Settings $Change $Status $Documents
    Save-StoredChange $Settings $Change $Status $Documents
}

# Il testo gia' scritto per lo stesso cambiamento torna nel checkout com'e'.
function Restore-DocumentedText($Recorded) {
    foreach ($document in $Recorded.Documents) {
        Invoke-UpdateGit restore "--source=$($Recorded.Reference)" --worktree -- $document | Out-Null
    }
}

function Get-RepositoryName([string]$Directory) {
    $remote = "$(git -C $Directory remote get-url origin 2>$null)".Trim()
    $global:LASTEXITCODE = 0
    if ($remote) { return ($remote.TrimEnd('/') -split '[\\/]')[-1] -replace '\.git$', '' }
    return Split-Path -Leaf (Get-FullPath $Directory)
}

# L'origine e' il commit che ha avviato la run: quello del repository sorgente, se il consumer ne indica
# il checkout, altrimenti l'ultimo del repository della documentazione.
function Get-Origin($Settings) {
    $directory = if ($Settings.OriginDirectory) { $Settings.OriginDirectory } else { (Get-Location).Path }
    $subject = "$(Invoke-UpdateGit -C $directory log -1 --format=%s)".Trim()
    $commit = "$(Invoke-UpdateGit -C $directory rev-parse --short=8 HEAD)".Trim()
    $repository = Get-RepositoryName $directory
    $pullRequest = if ($subject -match '\bPR (\d+)') { $Matches[1] } else { $null }
    return @{ Label = "$subject ($repository@$commit)"; Repository = $repository; Commit = $commit; PullRequest = $pullRequest }
}

function Get-VersionOrigin($Origin) {
    if ($Origin.PullRequest) { return $DocumentLanguage.UpdateOriginPullRequest -f $Origin.PullRequest, $Origin.Repository }
    return $DocumentLanguage.UpdateOriginCommit -f $Origin.Commit, $Origin.Repository
}

function Split-Decision([string]$Text) {
    $match = [regex]::Match($Text, '\A---\r?\n(.*?)\r?\n---\r?\n', 'Singleline')
    if (-not $match.Success) { return @{ Front = @(); Fields = @{}; Body = $Text } }
    $front = @($match.Groups[1].Value -split '\r?\n')
    $fields = @{}
    $front | Where-Object { $_ -match '^([\w-]+):\s*(.*)$' } | ForEach-Object { $fields[$Matches[1]] = $Matches[2].Trim() }
    return @{ Front = $front; Fields = $fields; Body = $Text.Substring($match.Length) }
}

function Get-DecisionVersion($Fields) {
    if ("$($Fields['version'])" -match '^\d+$') { return [int]$Fields['version'] }
    return 1
}

function Set-FrontField([string[]]$Front, [string]$Name, [string]$Value) {
    $line = "${Name}: $Value"
    $index = [Array]::FindIndex($Front, [Predicate[string]] { param($l) $l -match "^$([regex]::Escape($Name)):" })
    if ($index -lt 0) { return @($Front) + $line }
    $copy = @($Front)
    $copy[$index] = $line
    return $copy
}

function Add-VersionEntry([string]$Body, [string]$Entry) {
    $section = $DocumentLanguage.AdrVersionsSection
    $lines = [Collections.Generic.List[string]]::new([string[]]($Body.TrimEnd() -split '\r?\n'))
    $heading = $lines.FindIndex([Predicate[string]] { param($l) $l -match "^##\s+$([regex]::Escape($section))\s*$" })
    if ($heading -lt 0) { return "$($Body.TrimEnd())`n`n## $section`n`n$Entry`n" }
    $end = $heading + 1
    while ($end -lt $lines.Count -and $lines[$end] -notmatch '^#{1,2}\s') { $end++ }
    $insert = $end
    while ($insert -gt $heading + 1 -and -not $lines[$insert - 1].Trim()) { $insert-- }
    if ($insert -eq $heading + 1) { $lines.Insert($insert, ''); $insert++ }
    $lines.Insert($insert, $Entry)
    return ($lines -join "`n") + "`n"
}

# Il modello riscrive il corpo di una decisione; l'intestazione dei metadati resta quella del corpus e la
# versione nuova, con la voce che nomina l'origine del cambiamento, la scrive il passo.
function Get-VersionedDecision([string]$Original, [string]$Drafted, [string]$Note, $Origin) {
    $before = Split-Decision $Original
    $after = Split-Decision $Drafted
    if ($after.Body.Trim() -eq $before.Body.Trim()) { return $Original }
    $version = (Get-DecisionVersion $before.Fields) + 1
    $front = Set-FrontField $before.Front 'version' "$version"
    $body = Add-VersionEntry $after.Body "- ${version}: $($Note.Trim()) ($(Get-VersionOrigin $Origin))"
    return "---`n$($front -join "`n")`n---`n$body"
}

function Get-Decisions($Settings) {
    $directory = Get-FullPath $Settings.DecisionsDirectory
    if (-not (Test-Path $directory)) { return @() }
    return @(Get-ChildItem $directory -File | Where-Object Name -Match $DecisionFilePattern | Sort-Object Name | ForEach-Object {
            $text = [IO.File]::ReadAllText($_.FullName)
            $decision = Split-Decision $text
            $title = if ($decision.Body -match '(?m)^#\s+(.+?)\s*$') { $Matches[1] } else { '' }
            @{ Id = $_.BaseName; Path = $_.FullName; Text = $text; Fields = $decision.Fields; Title = $title }
        })
}

function Format-DecisionIndex($Decisions) {
    $lines = @($Decisions | ForEach-Object {
            $status = "$($_.Fields['status'])"
            if ($_.Fields['superseded-by']) { $status += " da $($_.Fields['superseded-by'])" }
            if ($_.Fields['supersedes']) { $status += ", sostituisce $($_.Fields['supersedes'])" }
            "- $($_.Id) | $status | $($_.Title)"
        })
    return "INDICE DELLE DECISIONI (identificativo | stato | titolo)`n$($lines -join "`n")"
}

function New-Document([string]$Path, [bool]$IsDecision) {
    return @{ Path = $Path; Original = [IO.File]::ReadAllText($Path); IsDecision = $IsDecision }
}

# I documenti che il modello puo' riscrivere: le sezioni del documento, le guide, le decisioni che il
# cambiamento tocca e quelle che governano il codice, perche' una classe nuova cambia la loro struttura.
function Get-Documents($Settings, $Change, $Decisions) {
    $documents = [ordered]@{}
    $docsDirectory = Get-FullPath $Settings.DocsDirectory
    if (Test-Path $docsDirectory) {
        Get-ChildItem $docsDirectory -File -Filter '*.md' | Sort-Object Name | ForEach-Object { $documents[(Get-RelativePath $_.FullName)] = New-Document $_.FullName $false }
    }
    foreach ($guide in $Settings.Guides) {
        $path = Get-FullPath $guide
        if (Test-Path $path -PathType Leaf) { $documents[(Get-RelativePath $path)] = New-Document $path $false }
    }
    foreach ($decision in $Decisions) {
        $relative = Get-RelativePath $decision.Path
        if ($Change.Files -contains $relative -or $decision.Fields['governs']) { $documents[$relative] = New-Document $decision.Path $true }
    }
    return $documents
}

function New-PlanSchema {
    $entry = @{
        type                 = 'object'
        additionalProperties = $false
        required             = @('path', 'changes', 'note')
        properties           = @{ path = @{ type = 'string' }; changes = @{ type = 'string' }; note = @{ type = 'string' } }
    }
    return @{
        type                 = 'object'
        additionalProperties = $false
        required             = @('summary', 'documents')
        properties           = @{ summary = @{ type = 'string' }; documents = @{ type = 'array'; items = $entry } }
    }
}

function New-DocumentSchema {
    return @{ type = 'object'; additionalProperties = $false; required = @('text'); properties = @{ text = @{ type = 'string' } } }
}

function Get-UpdateSystemMessage($Settings) {
    $guide = if ($Settings.StyleGuide -and (Test-Path (Get-FullPath $Settings.StyleGuide) -PathType Leaf)) { [IO.File]::ReadAllText((Get-FullPath $Settings.StyleGuide)) } else { '' }
    return "$UpdateInstructions`nGUIDA DI STILE:`n$guide"
}

# Il contesto e' lo stesso in ogni richiesta dello stesso cambiamento, cosi' il fornitore lo puo' tenere in cache: il
# testo di partenza dei documenti, mai quello gia' riscritto.
function Get-UpdateContext($Change, $Origin, [string]$Index, $Documents) {
    $texts = @($Documents.Keys | ForEach-Object { "=== $_`n$($Documents[$_].Original)" }) -join "`n"
    return @("CAMBIAMENTO`nOrigine: $($Origin.Label)`n$($Change.Text)", $Index, "DOCUMENTI`n$texts") -join "`n`n"
}

function Format-Rejection([string]$Heading, [string]$Previous, [string[]]$Reasons) {
    return "$Heading`n$Previous`nMotivi dello scarto:`n$(($Reasons | ForEach-Object { "- $_" }) -join "`n")"
}

function Get-PlanMessage($Previous, [string[]]$Rejections) {
    if (-not $Rejections) { return 'PIANO RICHIESTO' }
    return "PIANO RICHIESTO`n`n$(Format-Rejection 'PIANO SCARTATO' ($Previous | ConvertTo-Json -Depth 10) $Rejections)"
}

function Get-DocumentMessage($Draft, $Documents, [string]$Path, $Rejected) {
    $parts = [Collections.Generic.List[string]]::new()
    $parts.Add("PIANO`n$(@($Draft.Plan | ForEach-Object { "- $($_.Path): $($_.Changes)" }) -join "`n")")
    $written = @($Draft.Written | Where-Object { $_ -ne $Path })
    if ($written) { $parts.Add("TESTI GIA' SCRITTI`n$(@($written | ForEach-Object { "=== $_`n$([IO.File]::ReadAllText($Documents[$_].Path))" }) -join "`n")") }
    $entry = $Draft.Plan | Where-Object Path -EQ $Path | Select-Object -First 1
    $parts.Add("DOCUMENTO DA SCRIVERE: $Path`nCosa cambia: $($entry.Changes)")
    if ($Rejected) { $parts.Add((Format-Rejection 'STESURA SCARTATA' $Rejected.Text $Rejected.Reasons)) }
    return $parts -join "`n`n"
}

function Write-Document($Document, [string]$Text) {
    $newline = if ($Document.Original.Contains("`r`n")) { "`r`n" } else { "`n" }
    [IO.File]::WriteAllText($Document.Path, ($Text -replace '\r?\n', $newline))
}

function Restore-Document($Document) {
    [IO.File]::WriteAllText($Document.Path, $Document.Original)
}

function Restore-Documents($Documents) {
    foreach ($document in $Documents.Values) { Restore-Document $document }
}

# La versione di una decisione si calcola sempre sul testo di partenza: una riscrittura dopo un rilievo non la
# incrementa una seconda volta.
function Set-DocumentText($Document, $Entry, [string]$Text, $Origin) {
    if ($Document.IsDecision) { $Text = Get-VersionedDecision $Document.Original $Text $Entry.Note $Origin }
    Write-Document $Document $Text
}

function ConvertTo-Plan([object[]]$Entries) {
    $plan = [ordered]@{}
    foreach ($entry in @($Entries | Where-Object { $_ })) {
        $path = "$($entry.path)"
        if (-not $plan.Contains($path)) { $plan[$path] = [pscustomobject]@{ Path = $path; Changes = "$($entry.changes)"; Note = "$($entry.note)" } }
    }
    return @($plan.Values)
}

function Test-Plan($Documents, [object[]]$Plan) {
    foreach ($entry in $Plan) {
        $document = $Documents[$entry.Path]
        if (-not $document) { "documento fuori dall'aggiornamento: $($entry.Path)"; continue }
        if ($document.IsDecision -and -not $entry.Note.Trim()) { "decisione $($entry.Path) da cambiare senza la nota della versione" }
    }
}

function Get-ErrorIssues([object[]]$Output) {
    $issues = foreach ($line in $Output) { if ("$line" -match '^##vso\[task\.logissue type=error\](.*)$') { $Matches[1] } }
    return @($issues)
}

# Ogni verifica gira come in pipeline, in un processo a parte che termina con il suo codice di uscita.
function Get-VerificationIssues($Settings) {
    $pwsh = (Get-Process -Id $PID).Path
    $previousMode = $env:GATE_MODE
    $env:GATE_MODE = 'enforce'
    try {
        foreach ($verification in $Settings.Verifications) {
            $script = Join-Path $PSScriptRoot "../$verification"
            $output = @(& $pwsh -NoProfile -NonInteractive -WorkingDirectory (Get-Location).Path -File $script 2>&1)
            $code = $LASTEXITCODE
            $issues = Get-ErrorIssues $output
            if ($code -ne 0 -and -not $issues) { $issues = @("$verification terminata con codice ${code}: $((@($output | Select-Object -Last 3) | ForEach-Object { "$_" }) -join ' ')") }
            $issues
        }
    }
    finally {
        $env:GATE_MODE = $previousMode
        $global:LASTEXITCODE = 0
    }
}

# Le verifiche nominano un documento all'inizio del rilievo, con il suo titolo o il nome della decisione, oppure
# dentro il rilievo con il nome del file; un rilievo che non ne nomina nessuno vale per tutti i documenti del piano.
function Get-DocumentScopes($Document) {
    $titles = foreach ($text in $Document.Original, [IO.File]::ReadAllText($Document.Path)) {
        if ((Split-Decision $text).Body -match '(?m)^#\s+(.+?)\s*$') { $Matches[1] }
    }
    return @([IO.Path]::GetFileNameWithoutExtension($Document.Path)) + @($titles)
}

function Get-CitedPaths([string]$Issue, $Documents, [string[]]$Paths) {
    $scoped = @($Paths | Where-Object { Get-DocumentScopes $Documents[$_] | Where-Object { $Issue.StartsWith("${_}:") } })
    if ($scoped) { return $scoped }
    $named = @($Paths | Where-Object { $Issue.Contains([IO.Path]::GetFileName($_)) })
    if ($named) { return $named }
    return $Paths
}

# Restituisce, per ogni documento citato dai rilievi, il testo scartato e i motivi, nell'ordine del piano.
function Get-RejectedDocuments([string[]]$Issues, $Documents, [string[]]$Paths) {
    $reasons = @{}
    foreach ($issue in $Issues) {
        foreach ($path in Get-CitedPaths $issue $Documents $Paths) {
            if (-not $reasons.Contains($path)) { $reasons[$path] = [Collections.Generic.List[string]]::new() }
            $reasons[$path].Add($issue)
        }
    }
    $rejected = [ordered]@{}
    foreach ($path in $Paths | Where-Object { $reasons.Contains($_) }) {
        $rejected[$path] = @{ Text = [IO.File]::ReadAllText($Documents[$path].Path); Reasons = @($reasons[$path]) }
    }
    return $rejected
}

function Request-Plan($Settings, $Client, [string]$System, [string]$Context, $Documents) {
    $previous = $null
    $rejections = @()
    for ($attempt = 1; $attempt -le $Settings.MaxDrafts; $attempt++) {
        try { $answer = Invoke-LanguageModel $Client $System (Get-PlanMessage $previous $rejections) (New-PlanSchema) 'documentation_plan' $Context }
        catch { return @{ Status = 'unavailable'; Reason = $_.Exception.Message } }
        $plan = @(ConvertTo-Plan $answer.Response.documents)
        $rejections = @(Test-Plan $Documents $plan)
        if (-not $rejections) { return @{ Status = 'planned'; Plan = $plan; Summary = "$($answer.Response.summary)" } }
        Write-Host "Piano $attempt scartato: $($rejections -join '; ')"
        $previous = $answer.Response
    }
    return @{ Status = 'rejected'; Rejections = $rejections }
}

# Il piano di una run interrotta vale se nomina ancora solo documenti dell'aggiornamento.
function Get-RecordedDraft($Recorded, $Documents) {
    if (-not $Recorded -or $Recorded.Status -ne $PartialStatus) { return $null }
    $plan = @(ConvertTo-Plan $Recorded.Plan)
    if (-not $plan -or @(Test-Plan $Documents $plan)) { return $null }
    $written = [Collections.Generic.List[string]]::new()
    $Recorded.Documents | Where-Object { $plan.Path -contains $_ } | ForEach-Object { $written.Add($_) }
    return @{ Plan = $plan; Summary = $Recorded.Summary; Written = $written }
}

# Ogni documento del piano si scrive con una risposta sua e si salva subito; poi le verifiche giudicano i documenti
# scritti, e solo quelli citati da un rilievo che prima non c'era tornano com'erano e al modello con i motivi.
function Write-Update($Settings, $Client, $Change, $Origin, $Documents, [string]$Index, $Recorded) {
    $system = Get-UpdateSystemMessage $Settings
    $context = Get-UpdateContext $Change $Origin $Index $Documents
    $before = @(Get-VerificationIssues $Settings)
    $draft = Get-RecordedDraft $Recorded $Documents
    if ($draft) { Restore-DocumentedText @{ Reference = $Recorded.Reference; Documents = @($draft.Written) } }
    else {
        $planned = Request-Plan $Settings $Client $system $context $Documents
        if ($planned.Status -ne 'planned') { return $planned }
        if (-not $planned.Plan.Count) { return @{ Status = 'empty'; Summary = $planned.Summary } }
        $draft = @{ Plan = $planned.Plan; Summary = $planned.Summary; Written = [Collections.Generic.List[string]]::new() }
        Save-PartialChange $Settings $Change $draft
    }
    $paths = @($draft.Plan.Path)
    $pending = @($paths | Where-Object { -not $draft.Written.Contains($_) })
    $rejected = @{}
    for ($round = 1; $round -le $Settings.MaxDrafts; $round++) {
        foreach ($path in $pending) {
            $entry = $draft.Plan | Where-Object Path -EQ $path | Select-Object -First 1
            try { $answer = Invoke-LanguageModel $Client $system (Get-DocumentMessage $draft $Documents $path $rejected[$path]) (New-DocumentSchema) 'documentation_document' $context }
            catch {
                Restore-Documents $Documents
                return @{ Status = 'unavailable'; Reason = $_.Exception.Message }
            }
            Set-DocumentText $Documents[$path] $entry "$($answer.Response.text)" $Origin
            $draft.Written.Add($path)
            Save-PartialChange $Settings $Change $draft
        }
        $issues = @(Get-VerificationIssues $Settings | Where-Object { $before -notcontains $_ })
        if (-not $issues) { return @{ Status = 'accepted'; Summary = $draft.Summary } }
        $rejected = Get-RejectedDocuments $issues $Documents $paths
        foreach ($path in $rejected.Keys) {
            Restore-Document $Documents[$path]
            [void]$draft.Written.Remove($path)
        }
        Save-PartialChange $Settings $Change $draft
        Write-Host "Stesura $round scartata: $($issues -join '; ')"
        $pending = @($rejected.Keys)
    }
    Restore-Documents $Documents
    return @{ Status = 'rejected'; Rejections = $issues }
}

function Save-Description($Settings, [string]$Text) {
    if (-not $Settings.DescriptionFile) { return }
    $path = Get-FullPath $Settings.DescriptionFile
    New-Item -ItemType Directory -Force -Path (Split-Path $path) | Out-Null
    [IO.File]::WriteAllText($path, $Text)
}

function Format-Description([string]$Text, $Origin, $Change) {
    $files = @($Change.Subjects | ForEach-Object { "- $_" }) -join "`n"
    return "$Text`n`nCambiamento: $($Origin.Label)`n`n$files`n"
}

function New-Outcome([string]$Status, [string]$Message, [string[]]$Paths = @()) {
    return @{ Status = $Status; Message = $Message; Paths = $Paths }
}

function Get-WrittenPaths($Documents) {
    return @($Documents.Keys | Where-Object { [IO.File]::ReadAllText($Documents[$_].Path) -cne $Documents[$_].Original })
}

function Complete-Update($Settings, $Result, $Origin, $Change, $Documents) {
    switch ($Result.Status) {
        'unavailable' { return New-Outcome 'unavailable' "Modello non disponibile, la documentazione resta com'e' e la run successiva riprende lo stesso cambiamento dai documenti mancanti: $($Result.Reason)" }
        'empty' {
            Save-ChangeOutcome $Settings $Change 'unchanged' @()
            Save-Description $Settings (Format-Description "Nessun documento da cambiare. $($Result.Summary)".Trim() $Origin $Change)
            return New-Outcome 'unchanged' 'Il cambiamento non chiede di cambiare la documentazione'
        }
        'accepted' {
            $written = Get-WrittenPaths $Documents
            Save-ChangeOutcome $Settings $Change 'updated' $written
            Save-Description $Settings (Format-Description $Result.Summary $Origin $Change)
            return New-Outcome 'updated' "Documentazione aggiornata: $($Result.Summary)" $written
        }
        default { return New-Outcome 'rejected' "Aggiornamento respinto a ogni stesura, la documentazione non cambia e la run successiva riscrive i documenti scartati: $($Result.Rejections -join '; ')" }
    }
}

# Lo stesso cambiamento gia' documentato nel ramo delle stesure o nel ramo di destinazione non si paga di nuovo: il
# testo torna com'era.
function Resume-Update($Settings, $Recorded, $Origin, $Change) {
    Restore-DocumentedText $Recorded
    Save-DocumentedChange $Settings $Change $Recorded.Status $Recorded.Documents
    Save-Description $Settings (Format-Description "Testo ripreso $($Recorded.Source): lo stesso cambiamento era gia' documentato (impronta $($Change.Fingerprint))." $Origin $Change)
    return New-Outcome 'resumed' "Testo ripreso $($Recorded.Source) per lo stesso cambiamento, senza modello" $Recorded.Documents
}

function Invoke-DocumentationUpdate($Settings) {
    $change = Get-Change $Settings
    if (-not $change.Files) { return New-Outcome 'unchanged' "Nessun cambiamento da documentare rispetto a $($Settings.BaseBranch)" }

    $script:UnsavedChange = ''
    $origin = Get-Origin $Settings
    $recorded = Read-StoredChange $Settings $change
    if (-not $recorded) { $recorded = Read-DocumentedChange $Settings }
    if (-not $recorded -or $recorded.Change -ne $change.Fingerprint) { $recorded = $null }
    elseif ($recorded.Status -ne $PartialStatus) { return Resume-Update $Settings $recorded $origin $change }
    $client = New-LanguageModel $Settings.Provider $Settings.Endpoint $Settings.Model $Settings.ReasoningEffort -AccessToken $Settings.AccessToken -MaxTokens $Settings.MaxTokens -TimeoutSeconds $RequestTimeoutSeconds
    $decisions = Get-Decisions $Settings
    $documents = Get-Documents $Settings $change $decisions
    $result = Write-Update $Settings $client $change $origin $documents (Format-DecisionIndex $decisions) $recorded
    $outcome = Complete-Update $Settings $result $origin $change $documents
    if ($script:UnsavedChange) { $outcome.Message += " ($script:UnsavedChange)" }
    return $outcome
}
