# SPDX-License-Identifier: Apache-2.0

#Requires -Modules Pester

<#
.SYNOPSIS
    Test Pester per V3/CI/Scripts/Documentation/DocumentationUpdate.ps1 e Update-Documentation.ps1

.DESCRIPTION
    Ogni prova costruisce un repository git temporaneo con il documento valido delle prove della documentazione nel
    ramo di base, con un bare repo come origin, e scrive nel checkout, senza salvarlo, il cambiamento che i passi
    precedenti della run avrebbero scritto. Il modello linguistico e' un endpoint locale che risponde con le stesure
    registrate e conserva le richieste; la board e' quella locale con stato delle prove dei work item per causa
    (../AzureBoards/Fixtures/BoardStub.ps1). Le funzioni girano nel processo delle prove; Update-Documentation.ps1
    gira come in pipeline, in un processo a parte. Le verifiche che giudicano le stesure sono quelle della
    documentazione e del corpus degli ADR.
#>

BeforeAll {
    . "$PSScriptRoot/../Common/Fixtures/Documentation/DocumentationFixture.ps1"
    . "$PSScriptRoot/../LanguageModel/Fixtures/ModelEndpointStub.ps1"
    . "$PSScriptRoot/../AzureBoards/Fixtures/BoardStub.ps1"
    . "$PSScriptRoot/../../../../../V3/CI/Scripts/Documentation/DocumentationUpdate.ps1"
    $ScriptPath = Resolve-Path "$PSScriptRoot/../../../../../V3/CI/Scripts/Documentation/Update-Documentation.ps1"

    $script:Model = Start-ModelEndpoint
    $script:Board = Start-BoardStub
    $script:Verifications = @('Documentation/Test-Documentation.ps1', 'Adr/Test-AdrCorpus.ps1')
    $script:Section = 'docs/architecture/04_solution_strategy.md'
    $script:DecisionPath = 'docs/decisions/0002-coda-dei-lavori.md'
    $script:ClosedEndpoint = & {
        $probe = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
        $probe.Start(); $port = $probe.LocalEndpoint.Port; $probe.Stop()
        "http://127.0.0.1:$port"
    }

    function Invoke-Git {
        $output = git -c user.name=t -c user.email=t@t -c core.autocrlf=false @args 2>&1
        if ($LASTEXITCODE -ne 0) { throw "git ${args}: $output" }
        return $output
    }

    function New-DecisionText([string]$Outcome = 'Si usa una coda.', [string]$Structure = 'La classe `Coda` riceve i lavori.', [string]$Extra = '') {
        return "---`nstatus: accepted`ndate: 2026-10-02`ngoverns: Esempio.Coda.*`n---`n`n# Coda dei lavori`n`n## Contesto e problema`n`nI lavori lunghi bloccano le richieste.`n`n## Opzioni considerate`n`n- Coda`n- Chiamata diretta`n`n## Esito della decisione`n`n$Outcome`n`n## Struttura nel codice`n`n$Structure`n$Extra"
    }

    function Write-Files([System.Collections.IDictionary]$Files, [string]$Root) {
        foreach ($path in $Files.Keys) {
            $file = Join-Path $Root $path
            New-Item -ItemType Directory -Force -Path (Split-Path $file) | Out-Null
            [IO.File]::WriteAllText($file, ($Files[$path] -replace "`r`n", "`n"))
        }
    }

    function Save-Commit([string]$Root, [string]$Message) {
        Invoke-Git -C $Root add -A | Out-Null
        Invoke-Git -C $Root commit -q -m $Message | Out-Null
    }

    # Il documento valido nel ramo main dell'origin, salvato con l'oggetto di una PR integrata; se indicato, un ramo di
    # destinazione con i file dati sopra main; il checkout su main con il cambiamento scritto e non salvato.
    function New-UpdateRepository([System.Collections.IDictionary]$Change, [System.Collections.IDictionary]$Target, [string]$TargetBranch = 'staging', [string]$Subject = 'Merged PR 77: coda dei lavori') {
        $root = Join-Path ([IO.Path]::GetTempPath()) "pester-docs-update-$(New-Guid)"
        $bare = "$root-origin.git"
        Invoke-Git init -q --bare -b main $bare | Out-Null
        $docs = New-ValidDocs
        $docs[$DecisionPath] = New-DecisionText
        Write-Files $docs $root
        Invoke-Git -C $root init -q -b main | Out-Null
        Invoke-Git -C $root config core.autocrlf false | Out-Null
        Save-Commit $root $Subject
        Invoke-Git -C $root remote add origin $bare | Out-Null
        Invoke-Git -C $root push -q origin main | Out-Null
        if ($Target) {
            Invoke-Git -C $root checkout -q -b $TargetBranch | Out-Null
            Write-Files $Target $root
            Save-Commit $root "docs: document of $TargetBranch"
            Invoke-Git -C $root push -q origin $TargetBranch | Out-Null
            Invoke-Git -C $root checkout -q main | Out-Null
        }
        if ($Change) { Write-Files $Change $root }
        return @{ Root = $root; Bare = $bare }
    }

    function Remove-UpdateRepository($Repository) {
        Remove-Item -Recurse -Force $Repository.Root, $Repository.Bare -ErrorAction SilentlyContinue
    }

    function Get-RepositoryFile($Repository, [string]$Path) {
        return [IO.File]::ReadAllText((Join-Path $Repository.Root $Path))
    }

    function Get-DocumentedChange($Repository) {
        return Get-RepositoryFile $Repository '.documentation-change' | ConvertFrom-Json
    }

    function New-Draft([object[]]$Documents, [string]$Summary = 'Spiegata la coda dei lavori.') {
        $content = @{ summary = $Summary; documents = @($Documents) } | ConvertTo-Json -Depth 10 -Compress
        return New-ModelResponse 200 @{ choices = @(@{ message = @{ role = 'assistant'; content = $content } }); usage = @{ prompt_tokens = 10; completion_tokens = 5 } }
    }

    function New-SectionDraft([string]$Path = $Section, [string]$Text) {
        return @{ path = $Path; text = $Text; note = '' }
    }

    function Get-SectionText([string]$Body) {
        return New-Section 'Strategia della soluzione' 'come è divisa la piattaforma?' $Body
    }

    function New-TestSettings([hashtable]$Overrides = @{}) {
        $settings = Get-UpdateSettings
        $settings.Endpoint = $Model.Endpoint
        $settings.Model = 'scrittore'
        $settings.AccessToken = 'token-di-prova'
        $settings.Verifications = $Verifications
        $settings.DescriptionFile = Join-Path ([IO.Path]::GetTempPath()) "pester-docs-update-description-$(New-Guid).md"
        foreach ($name in $Overrides.Keys) { $settings[$name] = $Overrides[$name] }
        return $settings
    }

    function Invoke-InRepository($Repository, [scriptblock]$Action) {
        $previous = @{ SYSTEM_COLLECTIONURI = $env:SYSTEM_COLLECTIONURI; SYSTEM_TEAMPROJECT = $env:SYSTEM_TEAMPROJECT; SYSTEM_ACCESSTOKEN = $env:SYSTEM_ACCESSTOKEN; TARGET_BRANCH = $env:TARGET_BRANCH }
        $env:SYSTEM_COLLECTIONURI = "$($Board.Endpoint)/organizzazione/"
        $env:SYSTEM_TEAMPROJECT = 'Progetto di prova'
        $env:SYSTEM_ACCESSTOKEN = ''
        $env:TARGET_BRANCH = 'main'
        Push-Location $Repository.Root
        try { return & $Action }
        finally {
            Pop-Location
            foreach ($name in $previous.Keys) { [Environment]::SetEnvironmentVariable($name, $previous[$name]) }
        }
    }

    function Invoke-Update($Repository, [hashtable]$Overrides = @{}) {
        $settings = New-TestSettings $Overrides
        $outcome = Invoke-InRepository $Repository { Invoke-DocumentationUpdate $settings }
        $description = if (Test-Path $settings.DescriptionFile) { [IO.File]::ReadAllText($settings.DescriptionFile) } else { $null }
        Remove-Item $settings.DescriptionFile -ErrorAction SilentlyContinue
        return @{ Outcome = $outcome; Description = $description }
    }

    function Get-UserMessage($Request) {
        return ($Request.Body.messages | Where-Object role -EQ 'user').content
    }

    function Get-CreatedWorkItems {
        return @(Get-BoardRequests $Board | Where-Object { $_.Method -eq 'POST' -and $_.Path -match '/wit/workitems/' })
    }

    $script:NewStrategy = Get-SectionText "La piattaforma divide il lavoro fra applicazioni piccole. Ogni applicazione fa una cosa sola.`n`nI lavori lunghi passano da una coda, come dice la decisione [0002-coda-dei-lavori](../decisions/0002-coda-dei-lavori.md)."
    $script:BrokenStrategy = Get-SectionText 'La piattaforma usa una coda, come dice la [decisione](../decisions/0099-assente.md).'
    $script:QueueChange = [ordered]@{ $DecisionPath = New-DecisionText -Structure "La classe ``Coda`` riceve i lavori. La classe ``Turno`` li ordina." }
    $script:OriginalSection = (New-ValidDocs)[$Section] -replace "`r`n", "`n"
}

AfterAll {
    Stop-ModelEndpoint $Model
    Stop-BoardStub $Board
}

Describe 'Impostazioni dalle variabili della pipeline' {
    It 'Senza variabili valgono le cartelle, le verifiche e i rami di default' {
        $settings = Get-UpdateSettings
        $settings.DocsDirectory | Should -Be 'docs/architecture'
        $settings.DecisionsDirectory | Should -Be 'docs/decisions'
        $settings.ChangePaths | Should -Be @('docs/decisions', 'docs/architecture/c4/generated')
        $settings.ChangeFile | Should -Be '.documentation-change'
        $settings.Verifications | Should -Be $DefaultVerifications
        $settings.MaxDrafts | Should -Be 3
        $settings.WorkItemType | Should -Be 'Bug'
        $settings.ReasoningEffort | Should -Be 'high'
        $settings.BaseBranch | Should -Be 'main'
        $settings.TargetBranch | Should -Be 'main'
    }

    It 'I rami arrivano senza il prefisso refs/heads' {
        $previous = @{ TARGET_BRANCH = $env:TARGET_BRANCH; BASE_BRANCH = $env:BASE_BRANCH }
        $env:TARGET_BRANCH = 'refs/heads/staging'
        $env:BASE_BRANCH = 'refs/heads/principale'
        try {
            (Get-UpdateSettings).TargetBranch | Should -Be 'staging'
            (Get-UpdateSettings).BaseBranch | Should -Be 'principale'
        }
        finally { foreach ($name in $previous.Keys) { [Environment]::SetEnvironmentVariable($name, $previous[$name]) } }
    }

    It 'Una variabile non definita arriva come macro e vale il default' {
        $previous = $env:DOCS_UPDATE_ORIGIN_DIRECTORY
        $env:DOCS_UPDATE_ORIGIN_DIRECTORY = '$(originDirectory)'
        try { (Get-UpdateSettings).OriginDirectory | Should -Be '' }
        finally { $env:DOCS_UPDATE_ORIGIN_DIRECTORY = $previous }
    }

    It 'Le liste arrivano separate da punto e virgola' {
        $previous = $env:DOCS_UPDATE_CHANGE_PATHS
        $env:DOCS_UPDATE_CHANGE_PATHS = ' adr ; modello ;'
        try { (Get-UpdateSettings).ChangePaths | Should -Be @('adr', 'modello') }
        finally { $env:DOCS_UPDATE_CHANGE_PATHS = $previous }
    }
}

Describe 'Versione nuova di una decisione' {
    It 'Una decisione senza versione passa alla 2 con la voce che nomina la PR' {
        $origin = @{ PullRequest = '77'; Repository = 'Sorgente'; Commit = 'abcd1234' }
        $result = Get-VersionedDecision (New-DecisionText) (New-DecisionText -Structure 'Le classi cambiano.') 'struttura nel codice' $origin
        $result | Should -Match '(?m)^version: 2$'
        $result | Should -Match '(?m)^## Versioni\n\n- 2: struttura nel codice \(PR 77 di Sorgente\)$'
    }

    It "Senza PR nell'origine la voce nomina il commit" {
        $origin = @{ PullRequest = $null; Repository = 'Sorgente'; Commit = 'abcd1234' }
        $result = Get-VersionedDecision (New-DecisionText) (New-DecisionText -Structure 'Le classi cambiano.') 'struttura' $origin
        $result | Should -Match '- 2: struttura \(commit abcd1234 di Sorgente\)'
    }

    It 'Una sezione delle versioni esistente riceve la voce dopo le altre' {
        $original = (New-DecisionText -Extra "`n## Versioni`n`n- 2: prima modifica`n") -replace 'date: 2026-10-02', "date: 2026-10-02`nversion: 2"
        $drafted = $original.Replace('riceve i lavori', 'riceve e conta i lavori')
        $result = Get-VersionedDecision $original $drafted 'conteggio' @{ PullRequest = '9'; Repository = 'R' }
        $result | Should -Match '(?m)^version: 3$'
        $result | Should -Match '- 2: prima modifica\n- 3: conteggio \(PR 9 di R\)'
    }

    It 'Una sezione delle versioni vuota riceve la voce dopo una riga vuota' {
        $original = New-DecisionText -Extra "`n## Versioni`n"
        $result = Get-VersionedDecision $original $original.Replace('riceve i lavori', 'ordina i lavori') 'ordine' @{ PullRequest = '9'; Repository = 'R' }
        $result | Should -Match '## Versioni\n\n- 2: ordine'
    }

    It 'Una sezione dopo le versioni resta dopo la voce nuova' {
        $original = New-DecisionText -Extra "`n## Versioni`n`n- 2: prima`n`n## Pattern di riferimento`n`nCoda.`n"
        $result = Get-VersionedDecision ($original -replace 'date: 2026-10-02', "date: 2026-10-02`nversion: 2") $original.Replace('riceve i lavori', 'ordina i lavori') 'ordine' @{ PullRequest = '9'; Repository = 'R' }
        $result | Should -Match '- 2: prima\n- 3: ordine \(PR 9 di R\)\n\n## Pattern di riferimento'
    }

    It "L'intestazione dei metadati resta quella del corpus anche se la stesura la cambia" {
        $drafted = (New-DecisionText -Structure 'Altro.') -replace 'status: accepted', 'status: proposed'
        $result = Get-VersionedDecision (New-DecisionText) $drafted 'nota' @{ PullRequest = '1'; Repository = 'R' }
        $result | Should -Match '(?m)^status: accepted$'
    }

    It 'Una decisione con il corpo invariato resta identica' {
        $original = New-DecisionText
        Get-VersionedDecision $original ($original -replace 'status: accepted', 'status: proposed') 'nota' @{} | Should -BeExactly $original
    }

    It 'Un testo senza metadati e una versione non numerica valgono la versione 1' {
        (Split-Decision '# Titolo').Body | Should -Be '# Titolo'
        Get-DecisionVersion @{ version = 'due' } | Should -Be 1
    }
}

Describe 'Rilievi delle verifiche' {
    It 'Solo le righe di errore sono rilievi' {
        Get-ErrorIssues @('##vso[task.logissue type=error]rimando rotto', '##vso[task.logissue type=warning]avviso', 'testo') | Should -Be @('rimando rotto')
    }

    It 'Una verifica che fallisce senza rilievi dice il suo codice di uscita' {
        $repository = New-UpdateRepository
        try {
            $issues = Invoke-InRepository $repository { Get-VerificationIssues (New-TestSettings @{ Verifications = @('Assente/Test-Assente.ps1') }) }
            $issues | Should -Match '^Assente/Test-Assente\.ps1 terminata con codice '
        }
        finally { Remove-UpdateRepository $repository }
    }
}

Describe 'Cambiamento rispetto al ramo di base (ADR-2232)' {
    It 'Senza differenze nelle cartelle osservate nulla cambia e il modello non si chiama' {
        $repository = New-UpdateRepository -Change ([ordered]@{ 'README.md' = 'Altro.' })
        Reset-ModelEndpoint $Model @()
        try {
            $result = Invoke-Update $repository
            $result.Outcome.Status | Should -Be 'unchanged'
            $result.Outcome.Paths | Should -BeNullOrEmpty
            Get-ModelEndpointRequests $Model | Should -BeNullOrEmpty
            Test-Path (Join-Path $repository.Root '.documentation-change') | Should -BeFalse
        }
        finally { Remove-UpdateRepository $repository }
    }

    It 'Il cambiamento sono i file scritti e non salvati nel checkout, anche nuovi, e l''indice non cambia' {
        $newDecision = 'docs/decisions/0003-turni.md'
        $repository = New-UpdateRepository -Change ([ordered]@{ $DecisionPath = $QueueChange[$DecisionPath]; $newDecision = New-DecisionText -Outcome 'Si usano i turni.' })
        try {
            $change = Invoke-InRepository $repository { Get-Change (New-TestSettings) }
            $change.Files | Should -Be @($DecisionPath, $newDecision)
            $change.Text | Should -Match '\+La classe `Coda` riceve i lavori\. La classe `Turno` li ordina\.'
            $change.Text | Should -Match 'Si usano i turni'
            $change.Fingerprint | Should -Match '^[0-9a-f]{64}$'
            Invoke-Git -C $repository.Root diff --cached --name-only | Should -BeNullOrEmpty
            "$(Invoke-Git -C $repository.Root status --porcelain -- $newDecision)" | Should -Match '^\?\?'
        }
        finally { Remove-UpdateRepository $repository }
    }

    It 'Lo stesso cambiamento ha la stessa impronta, un cambiamento diverso un''altra' {
        $repository = New-UpdateRepository -Change $QueueChange
        try {
            $first = Invoke-InRepository $repository { Get-Change (New-TestSettings) }
            $second = Invoke-InRepository $repository { Get-Change (New-TestSettings) }
            $second.Fingerprint | Should -Be $first.Fingerprint
            Write-Files ([ordered]@{ $DecisionPath = New-DecisionText -Structure 'Altre classi.' }) $repository.Root
            $other = Invoke-InRepository $repository { Get-Change (New-TestSettings) }
            $other.Fingerprint | Should -Not -Be $first.Fingerprint
        }
        finally { Remove-UpdateRepository $repository }
    }

    It 'Un ramo di base assente dall''origin ferma il passo nominandolo' {
        $repository = New-UpdateRepository -Change $QueueChange
        try { { Invoke-Update $repository @{ BaseBranch = 'assente' } } | Should -Throw '*ramo di base assente*' }
        finally { Remove-UpdateRepository $repository }
    }
}

Describe 'Stesura accettata' {
    BeforeAll {
        $repository = New-UpdateRepository -Change $QueueChange
        Reset-BoardStub $Board
        Reset-ModelEndpoint $Model @(New-Draft @((New-SectionDraft -Text $NewStrategy), @{ path = $DecisionPath; text = New-DecisionText -Structure "La classe ``Coda`` riceve i lavori. La classe ``Turno`` li ordina. La classe ``Conteggio`` li conta."; note = 'diagramma del codice con la classe Conteggio' }))
        $result = Invoke-Update $repository @{ StyleGuide = 'docs/architecture/01_introduction_and_goals.md' }
        $requests = Get-ModelEndpointRequests $Model
        $message = Get-UserMessage $requests[0]
    }

    AfterAll { Remove-UpdateRepository $repository }

    It 'La sezione riscritta entra nel checkout' {
        $result.Outcome.Status | Should -Be 'updated'
        Get-RepositoryFile $repository $Section | Should -Match 'decisione \[0002-coda-dei-lavori\]'
    }

    It 'La decisione cambiata riceve la versione nuova con la voce che nomina la PR' {
        $decision = Get-RepositoryFile $repository $DecisionPath
        $decision | Should -Match '(?m)^version: 2$'
        $decision | Should -Match '- 2: diagramma del codice con la classe Conteggio \(PR 77 di '
    }

    It 'Il checkout registra l''impronta del cambiamento documentato e i documenti scritti' {
        $recorded = Get-DocumentedChange $repository
        $recorded.status | Should -Be 'updated'
        $recorded.documents | Should -Be @($Section, $DecisionPath)
        $recorded.change | Should -Match '^[0-9a-f]{64}$'
    }

    It 'L''esito porta solo i documenti riscritti, non le altre sezioni né la parte generata' {
        $result.Outcome.Paths | Should -Be @($Section, $DecisionPath)
    }

    It 'Il passo non salva commit nel checkout e pubblica solo il ramo delle stesure' {
        "$(Invoke-Git -C $repository.Root log -1 --format=%s)".Trim() | Should -Be 'Merged PR 77: coda dei lavori'
        @(Invoke-Git -C $repository.Bare for-each-ref --format='%(refname)') | Should -Be @('refs/heads/documentation-changes', 'refs/heads/main')
    }

    It 'La descrizione per la PR riporta il riassunto e il cambiamento' {
        $result.Description | Should -Match 'Spiegata la coda dei lavori\.'
        $result.Description | Should -Match 'Cambiamento: Merged PR 77: coda dei lavori'
        $result.Description | Should -Match "- $([regex]::Escape($DecisionPath))"
    }

    It 'Il modello riceve il cambiamento, l indice delle decisioni, i documenti e la guida di stile' {
        $message | Should -Match 'CAMBIAMENTO\nOrigine: Merged PR 77: coda dei lavori'
        $message | Should -Match '\+La classe `Coda` riceve i lavori\. La classe `Turno` li ordina\.'
        $message | Should -Match '- 0002-coda-dei-lavori \| accepted \| Coda dei lavori'
        $message | Should -Match "=== $([regex]::Escape($Section))"
        $message | Should -Match "=== $([regex]::Escape($DecisionPath))"
        ($requests[0].Body.messages | Where-Object role -EQ 'system').content | Should -Match 'GUIDA DI STILE:\n# Introduzione e obiettivi'
    }

    It 'Una sola stesura, nessun work item aperto' {
        $requests.Count | Should -Be 1
        Get-CreatedWorkItems | Should -BeNullOrEmpty
    }
}

Describe 'Stesure scartate' {
    It 'Una stesura che rompe un rimando torna al modello con il motivo e la seconda entra' {
        $repository = New-UpdateRepository -Change $QueueChange
        Reset-ModelEndpoint $Model @((New-Draft @(New-SectionDraft -Text $BrokenStrategy)), (New-Draft @(New-SectionDraft -Text $NewStrategy)))
        try {
            $result = Invoke-Update $repository
            $result.Outcome.Status | Should -Be 'updated'
            $requests = Get-ModelEndpointRequests $Model
            $requests.Count | Should -Be 2
            Get-UserMessage $requests[1] | Should -Match 'STESURA SCARTATA[\s\S]*Motivi dello scarto:\n- .*0099-assente'
            Get-RepositoryFile $repository $Section | Should -Be ($NewStrategy -replace "`r`n", "`n")
        }
        finally { Remove-UpdateRepository $repository }
    }

    It 'Un documento fuori dall aggiornamento e una decisione senza nota scartano la stesura' {
        $repository = New-UpdateRepository -Change $QueueChange
        $draft = New-Draft @(@{ path = 'docs/altro.md'; text = 'x'; note = '' }, @{ path = $DecisionPath; text = New-DecisionText -Structure 'Altro.'; note = ' ' })
        Reset-ModelEndpoint $Model @($draft)
        Reset-BoardStub $Board
        try {
            $result = Invoke-Update $repository @{ MaxDrafts = 1 }
            $result.Outcome.Status | Should -Be 'rejected'
            $result.Outcome.Message | Should -Match "documento fuori dall'aggiornamento: docs/altro\.md"
            $result.Outcome.Message | Should -Match "decisione $([regex]::Escape($DecisionPath)) cambiata senza la nota della versione"
        }
        finally { Remove-UpdateRepository $repository }
    }

    It "Una decisione accettata con l'esito cambiato si scarta per la verifica del corpus" {
        $repository = New-UpdateRepository -Change $QueueChange
        Reset-ModelEndpoint $Model @(New-Draft @(@{ path = $DecisionPath; text = New-DecisionText -Outcome 'Si chiama direttamente.'; note = 'esito' }))
        Reset-BoardStub $Board
        try {
            $result = Invoke-Update $repository @{ MaxDrafts = 1 }
            $result.Outcome.Status | Should -Be 'rejected'
            $result.Outcome.Message | Should -Match 'Esito della decisione'
            Get-RepositoryFile $repository $DecisionPath | Should -Be ($QueueChange[$DecisionPath] -replace "`r`n", "`n")
        }
        finally { Remove-UpdateRepository $repository }
    }

    Context 'Tutte le stesure scartate' {
        BeforeAll {
            $repository = New-UpdateRepository -Change $QueueChange
            Reset-ModelEndpoint $Model @(New-Draft @(New-SectionDraft -Text $BrokenStrategy))
            Reset-BoardStub $Board
            $result = Invoke-Update $repository
            $created = Get-CreatedWorkItems
        }

        AfterAll { Remove-UpdateRepository $repository }

        It 'Il modello scrive tre stesure, la prima e due correzioni' {
            (Get-ModelEndpointRequests $Model).Count | Should -Be 3
        }

        It 'I documenti restano quelli del checkout' {
            Get-RepositoryFile $repository $Section | Should -Be $OriginalSection
            Get-RepositoryFile $repository $DecisionPath | Should -Be ($QueueChange[$DecisionPath] -replace "`r`n", "`n")
        }

        It 'Si apre un Bug che nomina il cambiamento e il motivo del rifiuto' {
            $created.Count | Should -Be 1
            $created[0].Path | Should -Be '/organizzazione/Progetto di prova/_apis/wit/workitems/$Bug'
            $fields = @($created[0].Body | ConvertFrom-Json)
            ($fields | Where-Object path -EQ '/fields/System.Title').value | Should -Match '^Documentazione non aggiornata in main: Merged PR 77: coda dei lavori'
            ($fields | Where-Object path -EQ '/fields/Microsoft.VSTS.TCM.ReproSteps').value | Should -Match 'Merged PR 77[\s\S]*Motivi del rifiuto[\s\S]*0099-assente'
        }

        It 'Il rifiuto si registra nel checkout e la descrizione nomina il work item' {
            $result.Outcome.Status | Should -Be 'rejected'
            $result.Outcome.Paths | Should -BeNullOrEmpty
            (Get-DocumentedChange $repository).status | Should -Be 'rejected'
            $result.Description | Should -Match 'work item 5001'
        }
    }

    It "Un rilievo che c'era gia' prima della stesura non la scarta" {
        $repository = New-UpdateRepository -Change ([ordered]@{ $DecisionPath = New-DecisionText -Structure 'Rimando alla [decisione](0099-assente.md).' })
        Reset-ModelEndpoint $Model @(New-Draft @(New-SectionDraft -Text $NewStrategy))
        try { (Invoke-Update $repository).Outcome.Status | Should -Be 'updated' }
        finally { Remove-UpdateRepository $repository }
    }
}

Describe 'Un work item per i rifiuti del documento, su ogni ramo (ADR-2237)' {
    BeforeAll {
        Reset-BoardStub $Board
        $outcomes = foreach ($target in 'main', 'staging') {
            $repository = New-UpdateRepository -Change $QueueChange
            Reset-ModelEndpoint $Model @(New-Draft @(New-SectionDraft -Text $BrokenStrategy))
            try { (Invoke-Update $repository @{ MaxDrafts = 1; TargetBranch = $target }).Outcome }
            finally { Remove-UpdateRepository $repository }
        }
        $afterRejections = @(Get-BoardWorkItems $Board)
        $repository = New-UpdateRepository -Change $QueueChange
        Reset-ModelEndpoint $Model @(New-Draft @(New-SectionDraft -Text $NewStrategy))
        try { $accepted = (Invoke-Update $repository).Outcome }
        finally { Remove-UpdateRepository $repository }
        $afterSuccess = @(Get-BoardWorkItems $Board)
    }

    It 'Due rifiuti, anche di rami diversi, hanno un solo work item, aggiornato dalla seconda run' {
        @($outcomes | ForEach-Object Status) | Should -Be @('rejected', 'rejected')
        $afterRejections.Count | Should -Be 1
        @($afterRejections[0].tags) | Should -Contain 'documentation-rejected'
        @($afterRejections[0].comments).Count | Should -Be 1
        $afterRejections[0].comments[0] | Should -Match '0099-assente'
    }

    It 'Il primo aggiornamento riuscito lo chiude' {
        $accepted.Status | Should -Be 'updated'
        $afterSuccess[0].state | Should -Be 'Closed'
        @($afterSuccess[0].comments)[-1] | Should -Match 'aggiornata'
    }

    It 'Un rifiuto con il work item aperto dal flusso precedente, senza tag, aggiorna quello' {
        Reset-BoardStub $Board @(@{ id = 2230; type = 'Bug'; state = 'New'; title = 'Documentazione non aggiornata in staging: Merged PR 70'; tags = @(); comments = @() })
        $repository = New-UpdateRepository -Change $QueueChange
        Reset-ModelEndpoint $Model @(New-Draft @(New-SectionDraft -Text $BrokenStrategy))
        try { (Invoke-Update $repository @{ MaxDrafts = 1; TargetBranch = 'staging' }).Outcome.Message | Should -Match 'work item 2230' }
        finally { Remove-UpdateRepository $repository }
        @(Get-BoardWorkItems $Board).Count | Should -Be 1
    }

    It 'Una board che non risponde non ferma un aggiornamento riuscito' {
        Reset-BoardStub $Board -Failing
        $repository = New-UpdateRepository -Change $QueueChange
        Reset-ModelEndpoint $Model @(New-Draft @(New-SectionDraft -Text $NewStrategy))
        try { (Invoke-Update $repository).Outcome.Status | Should -Be 'updated' }
        finally {
            Remove-UpdateRepository $repository
            Reset-BoardStub $Board
        }
    }
}

Describe 'Ripresa dal ramo di destinazione (ADR-2232)' {
    It 'Lo stesso cambiamento documentato nel ramo di destinazione riprende il testo senza modello' {
        $repository = New-UpdateRepository -Change $QueueChange
        Reset-ModelEndpoint $Model @(New-Draft @(New-SectionDraft -Text $NewStrategy))
        try {
            (Invoke-Update $repository @{ TargetBranch = 'staging' }).Outcome.Status | Should -Be 'updated'
            Invoke-Git -C $repository.Root checkout -q -b staging | Out-Null
            Save-Commit $repository.Root 'docs: document of staging'
            Invoke-Git -C $repository.Root push -q origin staging | Out-Null
            Invoke-Git -C $repository.Root push -q origin --delete documentation-changes | Out-Null
            Invoke-Git -C $repository.Root checkout -q main | Out-Null
            Write-Files $QueueChange $repository.Root
            Get-RepositoryFile $repository $Section | Should -Be $OriginalSection

            Reset-ModelEndpoint $Model @()
            Reset-BoardStub $Board
            $result = Invoke-Update $repository @{ TargetBranch = 'staging' }
            $result.Outcome.Status | Should -Be 'resumed'
            $result.Outcome.Paths | Should -Be @($Section)
            Get-ModelEndpointRequests $Model | Should -BeNullOrEmpty
            Get-RepositoryFile $repository $Section | Should -Be ($NewStrategy -replace "`r`n", "`n")
            (Get-DocumentedChange $repository).status | Should -Be 'updated'
            $result.Description | Should -Match 'Testo ripreso da staging'
        }
        finally { Remove-UpdateRepository $repository }
    }

    It 'Un cambiamento diverso da quello documentato chiama il modello' {
        $record = @{ change = '0' * 64; status = 'updated'; documents = @($Section) } | ConvertTo-Json
        $repository = New-UpdateRepository -Change $QueueChange -Target ([ordered]@{ '.documentation-change' = $record })
        Reset-ModelEndpoint $Model @(New-Draft @(New-SectionDraft -Text $NewStrategy))
        try {
            (Invoke-Update $repository @{ TargetBranch = 'staging' }).Outcome.Status | Should -Be 'updated'
            (Get-ModelEndpointRequests $Model).Count | Should -Be 1
        }
        finally { Remove-UpdateRepository $repository }
    }

    It 'Un rifiuto ripreso non apre un altro work item' {
        $probe = New-UpdateRepository -Change $QueueChange
        try { $fingerprint = (Invoke-InRepository $probe { Get-Change (New-TestSettings) }).Fingerprint }
        finally { Remove-UpdateRepository $probe }
        $record = @{ change = $fingerprint; status = 'rejected'; documents = @() } | ConvertTo-Json
        $repository = New-UpdateRepository -Change $QueueChange -Target ([ordered]@{ '.documentation-change' = $record })
        Reset-ModelEndpoint $Model @()
        Reset-BoardStub $Board
        try {
            $result = Invoke-Update $repository @{ TargetBranch = 'staging' }
            $result.Outcome.Status | Should -Be 'resumed'
            (Get-DocumentedChange $repository).status | Should -Be 'rejected'
            Get-ModelEndpointRequests $Model | Should -BeNullOrEmpty
            Get-BoardRequests $Board | Should -BeNullOrEmpty
        }
        finally { Remove-UpdateRepository $repository }
    }
}

# Una run fallita dopo l'aggiornamento non ha aperto la PR: il ramo delle stesure, unico per tutti i rami, riporta il
# lavoro pagato alla run successiva con lo stesso cambiamento.
Describe 'Ripresa dal ramo delle stesure (ADR-2232)' {
    BeforeAll {
        function Reset-Checkout($Repository) {
            Invoke-Git -C $Repository.Root checkout -q -- . | Out-Null
            Invoke-Git -C $Repository.Root clean -fdq | Out-Null
            Write-Files $QueueChange $Repository.Root
        }
    }

    Context 'Una stesura accettata in una run fallita dopo' {
        BeforeAll {
            $repository = New-UpdateRepository -Change $QueueChange
            Reset-ModelEndpoint $Model @(New-Draft @(New-SectionDraft -Text $NewStrategy))
            $first = Invoke-Update $repository @{ TargetBranch = 'staging' }
            $fingerprint = (Get-DocumentedChange $repository).change
            Reset-Checkout $repository
            Reset-ModelEndpoint $Model @()
            Reset-BoardStub $Board
            $second = Invoke-Update $repository @{ TargetBranch = 'main' }
        }

        AfterAll { Remove-UpdateRepository $repository }

        It 'La stesura accettata va nel ramo delle stesure sotto il ramo di destinazione, con l impronta del cambiamento' {
            $first.Outcome.Status | Should -Be 'updated'
            $record = (Invoke-Git -C $repository.Bare show "documentation-changes:staging/record.json") -join "`n" | ConvertFrom-Json
            $record.change | Should -Be $fingerprint
            $record.status | Should -Be 'updated'
            @($record.documents) | Should -Be @($Section)
            $expected = [IO.Path]::GetTempFileName()
            [IO.File]::WriteAllText($expected, ($NewStrategy -replace "`r`n", "`n"))
            try { "$(Invoke-Git -C $repository.Bare rev-parse "documentation-changes:staging/$Section")".Trim() | Should -Be "$(Invoke-Git hash-object --no-filters -- $expected)".Trim() }
            finally { Remove-Item $expected }
        }

        It 'La run successiva con lo stesso cambiamento, anche verso un altro ramo, riprende il testo senza modello' {
            $second.Outcome.Status | Should -Be 'resumed'
            $second.Outcome.Paths | Should -Be @($Section)
            Get-ModelEndpointRequests $Model | Should -BeNullOrEmpty
            Get-RepositoryFile $repository $Section | Should -Be ($NewStrategy -replace "`r`n", "`n")
            (Get-DocumentedChange $repository).status | Should -Be 'updated'
            $second.Description | Should -Match 'Testo ripreso dal ramo documentation-changes'
        }
    }

    It 'Un rifiuto salvato non chiama il modello e non apre un altro work item' {
        $repository = New-UpdateRepository -Change $QueueChange
        Reset-ModelEndpoint $Model @(New-Draft @(New-SectionDraft -Text $BrokenStrategy))
        try {
            (Invoke-Update $repository @{ MaxDrafts = 1 }).Outcome.Status | Should -Be 'rejected'
            Reset-Checkout $repository
            Reset-ModelEndpoint $Model @()
            Reset-BoardStub $Board
            $again = Invoke-Update $repository
            $again.Outcome.Status | Should -Be 'resumed'
            (Get-DocumentedChange $repository).status | Should -Be 'rejected'
            Get-ModelEndpointRequests $Model | Should -BeNullOrEmpty
            Get-BoardRequests $Board | Should -BeNullOrEmpty
        }
        finally { Remove-UpdateRepository $repository }
    }

    It 'Un ramo delle stesure che non accetta il push non ferma un aggiornamento riuscito, e l esito lo dice' {
        $repository = New-UpdateRepository -Change $QueueChange
        Reset-ModelEndpoint $Model @(New-Draft @(New-SectionDraft -Text $NewStrategy))
        # Un origin che respinge il push, come Azure Repos senza il permesso di creare il ramo: un hook non basta,
        # perche' git lo esegue solo se il file e' eseguibile e i permessi non si portano fra sistemi.
        Invoke-Git -C $repository.Root config remote.origin.pushurl "$($repository.Bare)-senza-permesso" | Out-Null
        try {
            $result = Invoke-Update $repository
            $result.Outcome.Status | Should -Be 'updated'
            $result.Outcome.Message | Should -Match 'stesura non salvata sul ramo documentation-changes'
            Get-RepositoryFile $repository $Section | Should -Be ($NewStrategy -replace "`r`n", "`n")
            @(Invoke-Git -C $repository.Bare for-each-ref --format='%(refname)') | Should -Be @('refs/heads/main')
        }
        finally { Remove-UpdateRepository $repository }
    }

    It 'Le voci salvate sotto l impronta prima della voce per ramo si cancellano al primo salvataggio, le voci degli altri rami restano' {
        $repository = New-UpdateRepository -Change $QueueChange
        $legacy = 'a' * 64
        $store = "$($repository.Root)-store"
        try {
            Write-Files ([ordered]@{ "$legacy/record.json" = '{"change":"' + $legacy + '"}'; "$legacy/$Section" = 'vecchio'; 'staging/record.json' = 'non e'' json'; 'staging/docs/a.md' = 'x' }) $store
            Invoke-Git -C $store init -q -b changes | Out-Null
            Save-Commit $store 'voci precedenti'
            Invoke-Git -C $store push -q $repository.Bare 'changes:refs/heads/documentation-changes' | Out-Null
            Reset-ModelEndpoint $Model @(New-Draft @(New-SectionDraft -Text $NewStrategy))
            (Invoke-Update $repository @{ TargetBranch = 'main' }).Outcome.Status | Should -Be 'updated'
            @(Invoke-Git -C $repository.Bare ls-tree -r --name-only documentation-changes) | Should -Be @("main/$Section", 'main/record.json', 'staging/docs/a.md', 'staging/record.json')
        }
        finally {
            Remove-UpdateRepository $repository
            Remove-Item -Recurse -Force $store -ErrorAction SilentlyContinue
        }
    }

    It 'Il ramo delle stesure e'' quello che il consumer indica, sotto un prefisso che possiede' {
        $repository = New-UpdateRepository -Change $QueueChange
        Reset-ModelEndpoint $Model @(New-Draft @(New-SectionDraft -Text $NewStrategy))
        try {
            (Invoke-Update $repository @{ ChangesBranch = 'docs-bot/changes' }).Outcome.Status | Should -Be 'updated'
            @(Invoke-Git -C $repository.Bare for-each-ref --format='%(refname)') | Should -Be @('refs/heads/docs-bot/changes', 'refs/heads/main')
        }
        finally { Remove-UpdateRepository $repository }
    }
}

# Gli scenari del requisito «Un documento, una run, una PR» che riguardano l'aggiornamento del testo, con il testo dei
# criteri di accettazione. La run della bozza parte dal ramo di base e apre la PR verso il ramo di bozza.
Describe 'Funzionalità: Un documento, una run, una PR' {

    Context 'Scenario: La bozza riparte da main' {
        BeforeAll {
            $stale = Get-SectionText 'Testo vecchio della bozza, mai arrivato in main.'
            $repository = New-UpdateRepository -Change $QueueChange -Target ([ordered]@{ $Section = $stale })
            Reset-ModelEndpoint $Model @(New-Draft @(New-SectionDraft -Text $NewStrategy))
            Reset-BoardStub $Board
            $result = Invoke-Update $repository @{ BaseBranch = 'main'; TargetBranch = 'staging' }
            $message = Get-UserMessage (Get-ModelEndpointRequests $Model)[0]
        }

        AfterAll { Remove-UpdateRepository $repository }

        It 'Allora la bozza è il documento di main più le sole modifiche delle sorgenti di staging' {
            $result.Outcome.Status | Should -Be 'updated'
            $message | Should -Not -Match 'Testo vecchio della bozza'
            $message | Should -Match "=== $([regex]::Escape($Section))\n$([regex]::Escape(($OriginalSection -split "`n")[0]))"
            $message | Should -Match "diff --git a/$([regex]::Escape($DecisionPath))"
            ([regex]::Matches($message, '(?m)^diff --git ')).Count | Should -Be 1
            Get-RepositoryFile $repository $Section | Should -Be ($NewStrategy -replace "`r`n", "`n")
        }

        It 'E nessuna PR di riallineamento si apre' {
            @(Invoke-Git -C $repository.Bare for-each-ref --format='%(refname)') | Should -Be @('refs/heads/documentation-changes', 'refs/heads/main', 'refs/heads/staging')
            @(Get-BoardRequests $Board | Where-Object Path -NotMatch '/_apis/wit/wiql$') | Should -BeNullOrEmpty
        }
    }
}

# Lo scenario del requisito «Le verifiche della documentazione stanno sulla PR» che riguarda il ramo delle stesure, con
# il testo dei criteri di accettazione.
Describe 'Funzionalità: Le verifiche della documentazione stanno sulla PR' {

    Context 'Scenario: Il ramo delle stesure tiene una sola voce per ramo di destinazione' {
        BeforeAll {
            $repository = New-UpdateRepository -Change $QueueChange
            Reset-ModelEndpoint $Model @(New-Draft @(New-SectionDraft -Text $NewStrategy))
            Invoke-Update $repository @{ TargetBranch = 'main' } | Out-Null
            $previous = (Get-DocumentedChange $repository).change
            Invoke-Git -C $repository.Root checkout -q -- . | Out-Null
            Invoke-Git -C $repository.Root clean -fdq | Out-Null
            Write-Files ([ordered]@{ $DecisionPath = New-DecisionText -Structure 'La classe `Coda` riceve i lavori. La classe `Conteggio` li conta.' }) $repository.Root
            Reset-ModelEndpoint $Model @(New-Draft @(New-SectionDraft -Text $NewStrategy))
            $result = Invoke-Update $repository @{ TargetBranch = 'main' }
            $current = (Get-DocumentedChange $repository).change
        }

        AfterAll { Remove-UpdateRepository $repository }

        It 'Allora il ramo delle stesure ha per main solo la voce del nuovo cambiamento' {
            $result.Outcome.Status | Should -Be 'updated'
            $current | Should -Not -Be $previous
            @(Invoke-Git -C $repository.Bare ls-tree -r --name-only documentation-changes) | Should -Be @("main/$Section", 'main/record.json')
            ((Invoke-Git -C $repository.Bare show 'documentation-changes:main/record.json') -join "`n" | ConvertFrom-Json).change | Should -Be $current
        }
    }
}

Describe 'Modello senza documenti da cambiare o non disponibile' {
    It 'Una risposta senza documenti lascia la documentazione com era e registra il cambiamento' {
        $repository = New-UpdateRepository -Change $QueueChange
        Reset-ModelEndpoint $Model @(New-Draft @() 'Nulla da cambiare.')
        try {
            $result = Invoke-Update $repository
            $result.Outcome.Status | Should -Be 'unchanged'
            $result.Outcome.Paths | Should -BeNullOrEmpty
            Get-RepositoryFile $repository $Section | Should -Be $OriginalSection
            (Get-DocumentedChange $repository).status | Should -Be 'unchanged'
            $result.Description | Should -Match 'Nessun documento da cambiare\. Nulla da cambiare\.'
        }
        finally { Remove-UpdateRepository $repository }
    }

    It 'Un modello non raggiungibile non cambia nulla e non apre work item' {
        $repository = New-UpdateRepository -Change $QueueChange
        Reset-BoardStub $Board
        try {
            $result = Invoke-Update $repository @{ Endpoint = $ClosedEndpoint }
            $result.Outcome.Status | Should -Be 'unavailable'
            $result.Outcome.Paths | Should -BeNullOrEmpty
            Test-Path (Join-Path $repository.Root '.documentation-change') | Should -BeFalse
            Get-RepositoryFile $repository $Section | Should -Be $OriginalSection
            Get-BoardRequests $Board | Should -BeNullOrEmpty
        }
        finally { Remove-UpdateRepository $repository }
    }
}

Describe "Origine dal repository che ha avviato la run" {
    It "La voce della versione nomina la PR del repository sorgente" {
        $source = Join-Path ([IO.Path]::GetTempPath()) "pester-docs-update-source-$(New-Guid)"
        Invoke-Git init -q -b main $source | Out-Null
        Invoke-Git -C $source remote add origin 'https://dev.example/organizzazione/_git/Sorgente.Applicazione' | Out-Null
        Invoke-Git -C $source commit -q --allow-empty -m 'Merged PR 512: classe nuova' | Out-Null
        $repository = New-UpdateRepository -Change $QueueChange
        Reset-ModelEndpoint $Model @(New-Draft @(@{ path = $DecisionPath; text = New-DecisionText -Structure 'Classi nuove.'; note = 'classi' }))
        try {
            (Invoke-Update $repository @{ OriginDirectory = $source }).Outcome.Status | Should -Be 'updated'
            Get-RepositoryFile $repository $DecisionPath | Should -Match '- 2: classi \(PR 512 di Sorgente\.Applicazione\)'
        }
        finally {
            Remove-UpdateRepository $repository
            Remove-Item -Recurse -Force $source -ErrorAction SilentlyContinue
        }
    }
}

Describe 'Update-Documentation.ps1 come in pipeline' {
    BeforeAll {
        function Invoke-Script($Repository, [hashtable]$Environment) {
            $variables = @{
                DOCS_UPDATE_ENDPOINT = $Model.Endpoint; DOCS_UPDATE_MODEL = 'scrittore'; DOCS_UPDATE_TOKEN = 'token-di-prova'; DOCS_UPDATE_PROVIDER = ''
                DOCS_UPDATE_VERIFICATIONS = $Verifications -join ';'; DOCS_UPDATE_DESCRIPTION_FILE = ''; DOCS_UPDATE_ORIGIN_DIRECTORY = ''; DOCS_UPDATE_MAX_DRAFTS = ''
                SYSTEM_COLLECTIONURI = "$($Board.Endpoint)/organizzazione/"; SYSTEM_TEAMPROJECT = 'Progetto'; SYSTEM_ACCESSTOKEN = ''; TARGET_BRANCH = 'main'; BASE_BRANCH = 'main'
            }
            foreach ($name in $Environment.Keys) { $variables[$name] = $Environment[$name] }
            $previous = @{}
            foreach ($name in $variables.Keys) {
                $previous[$name] = [Environment]::GetEnvironmentVariable($name)
                [Environment]::SetEnvironmentVariable($name, $variables[$name])
            }
            Push-Location $Repository.Root
            try {
                $output = & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File $ScriptPath 2>&1
                return @{ ExitCode = $LASTEXITCODE; Output = ($output -join "`n") }
            }
            finally {
                Pop-Location
                foreach ($name in $previous.Keys) { [Environment]::SetEnvironmentVariable($name, $previous[$name]) }
            }
        }
    }

    It 'Un aggiornamento accettato chiude il passo con successo senza chiedere una PR' {
        $repository = New-UpdateRepository -Change $QueueChange
        Reset-ModelEndpoint $Model @(New-Draft @(New-SectionDraft -Text $NewStrategy))
        try {
            $run = Invoke-Script $repository @{}
            $run.ExitCode | Should -Be 0
            $run.Output | Should -Match '##\[section\]Documentazione aggiornata'
            $run.Output | Should -Not -Match 'task\.setvariable'
        }
        finally { Remove-UpdateRepository $repository }
    }

    It 'Un aggiornamento respinto chiude il passo con un avviso' {
        $repository = New-UpdateRepository -Change $QueueChange
        Reset-ModelEndpoint $Model @(New-Draft @(New-SectionDraft -Text $BrokenStrategy))
        Reset-BoardStub $Board
        try {
            $run = Invoke-Script $repository @{ DOCS_UPDATE_MAX_DRAFTS = '1' }
            $run.ExitCode | Should -Be 0
            $run.Output | Should -Match '##vso\[task\.logissue type=warning\]Aggiornamento respinto'
            $run.Output | Should -Match 'result=SucceededWithIssues'
        }
        finally { Remove-UpdateRepository $repository }
    }

    It 'Un modello non disponibile ferma il passo con un errore, cosi'' la run non apre la PR' {
        $repository = New-UpdateRepository -Change $QueueChange
        try {
            $run = Invoke-Script $repository @{ DOCS_UPDATE_ENDPOINT = $ClosedEndpoint }
            $run.ExitCode | Should -Be 1
            $run.Output | Should -Match '##vso\[task\.logissue type=error\]Modello non disponibile'
        }
        finally { Remove-UpdateRepository $repository }
    }

    It 'Un modello non configurato ferma il passo con un errore' {
        $repository = New-UpdateRepository -Change $QueueChange
        try {
            $run = Invoke-Script $repository @{ DOCS_UPDATE_MODEL = '' }
            $run.ExitCode | Should -Be 1
            $run.Output | Should -Match '##vso\[task\.logissue type=error\]aggiornamento della documentazione: endpoint o modello non configurati'
        }
        finally { Remove-UpdateRepository $repository }
    }
}

Describe 'documentation-update.yaml scrive nel checkout (ADR-2232)' {
    BeforeAll {
        $template = [IO.File]::ReadAllText((Resolve-Path "$PSScriptRoot/../../../../../V3/CI/Common/Steps/documentation-update.yaml")) -replace "`r`n", "`n"
        $code = @($template -split "`n" | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
    }

    It 'Il passo non apre PR e riceve il ramo di base e il file del cambiamento' {
        $code | Should -Not -Match 'azureRepos-pull-request\.yaml'
        $code | Should -Match '(?m)^  - name: baseBranch$'
        $code | Should -Match '(?m)^  - name: changeFile$'
        $template | Should -Not -Match 'baselineFile|documentationUpdatePaths|documentationUpdateChanged'
        ([regex]::Matches($code, '(?m)^        BASE_BRANCH: \$\{\{ parameters\.baseBranch \}\}$')).Count | Should -Be 2
        ([regex]::Matches($code, '(?m)^        DOCS_UPDATE_CHANGE_FILE: \$\{\{ parameters\.changeFile \}\}$')).Count | Should -Be 2
    }

    It 'Il ramo delle stesure e'' un parametro, con un default' {
        $code | Should -Match "(?m)^  - name: changesBranch\n    type: string\n    default: 'documentation-changes'$"
        ([regex]::Matches($code, '(?m)^        DOCS_UPDATE_CHANGES_BRANCH: \$\{\{ parameters\.changesBranch \}\}$')).Count | Should -Be 2
        (Get-UpdateSettings).ChangesBranch | Should -Be 'documentation-changes'
    }
}
