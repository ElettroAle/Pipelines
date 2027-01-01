#Requires -Modules Pester

<#
.SYNOPSIS
    Test Pester per V3/CI/Scripts/Documentation/Test-DocumentationStyle.ps1

.DESCRIPTION
    Il modello e' sostituito da un endpoint locale che risponde come Azure OpenAI, o come l'API
    Messages di Anthropic sul suo percorso: per ogni regola registrata restituisce una violazione,
    con il titolo della regola, per ogni unita' segnata della sezione che contiene la frase indicata,
    con la correzione registrata, e non cita le regole senza violazioni; conserva le richieste ricevute e, in route-<n>.json, il percorso e
    le intestazioni di autenticazione; l'API dei modelli di Anthropic risponde con il massimo di uscita
    del modello. Le prove verificano cosa lo script manda al modello, come riporta la
    risposta e come applica le correzioni; il giudizio vero del modello si prova con gli esempi
    della guida di stile del repository della documentazione.
#>

BeforeAll {
    $ScriptPath = Resolve-Path "$PSScriptRoot/../../../../../V3/CI/Scripts/Documentation/Test-DocumentationStyle.ps1"
    . "$PSScriptRoot/../LanguageModel/Fixtures/AzureCliProbe.ps1"

    $script:StubState = Join-Path ([IO.Path]::GetTempPath()) "pester-style-judge-$(New-Guid)"
    New-Item -ItemType Directory -Path $StubState | Out-Null
    $probe = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $probe.Start(); $port = $probe.LocalEndpoint.Port; $probe.Stop()
    $script:StubEndpoint = "http://127.0.0.1:$port"

    $script:Stub = Start-ThreadJob -ArgumentList $StubEndpoint, $StubState -ScriptBlock {
        param($Endpoint, $State)

        function Read-Units([string]$Text) {
            $units = [Collections.Generic.List[object]]::new()
            foreach ($line in ($Text -split "`n")) {
                if ($line -match '^\[(\d+)(\*?)\] (.*)$') { $units.Add([pscustomobject]@{ Number = [int]$Matches[1]; Marked = $Matches[2] -eq '*'; Text = $Matches[3] }) }
                elseif ($units.Count) { $units[$units.Count - 1].Text += "`n$line" }
            }
            return , $units
        }

        function New-Verdict($Request, [object[]]$Rules) {
            $user = ($Request.messages | Where-Object role -EQ 'user').content
            $glossaryPart, $sectionPart = $user -split '(?:SEZIONE|DECISIONE) DA GIUDICARE \([^)]*\)', 2
            $section = Read-Units $sectionPart
            $glossary = Read-Units $glossaryPart
            $violations = [Collections.Generic.List[object]]::new()
            $schema = if ($Request.output_config) { $Request.output_config.format.schema } else { $Request.response_format.json_schema.schema }
            $allowed = @($schema.properties.violations.items.properties.rule.enum)
            foreach ($rule in $Rules) {
                if ($allowed -notcontains $rule.rule) { continue }
                if ($rule.until -and $user.Contains($rule.until)) { continue }
                if ($rule.after -and -not $user.Contains($rule.after)) { continue }
                foreach ($unit in ($section | Where-Object { ($_.Marked -or $rule.everywhere) -and $_.Text.Contains($rule.match) })) {
                    $find = if ($rule.find) { $rule.find } else { $rule.match }
                    $target = $unit.Number
                    $edits = [Collections.Generic.List[object]]::new()
                    $replacement = if ($null -ne $rule.retryReplacement -and $user.Contains('CORREZIONI SCARTATE')) { $rule.retryReplacement } else { $rule.replacement }
                    if ($null -ne $replacement) { $edits.Add(@{ kind = 'replace'; unit = $target; find = $find; text = $replacement }) }
                    elseif ($rule.remove) { $edits.Add(@{ kind = 'remove'; unit = $target; find = ''; text = '' }) }
                    elseif ($rule.insert) { $edits.Add(@{ kind = 'insert'; unit = $target; find = ''; text = $rule.insert }) }
                    if ($rule.glossaryInsert) { $edits.Add(@{ kind = 'insert'; unit = $glossary[0].Number; find = ''; text = $rule.glossaryInsert }) }
                    if (-not $edits.Count) { $edits.Add(@{ kind = 'none'; unit = $target; find = ''; text = '' }) }
                    $violations.Add(@{ rule = $rule.rule; unit = $unit.Number; excerpt = $rule.match; explanation = 'viola la regola'; edits = @($edits) })
                }
            }
            return @{ violations = @($violations) }
        }

        $listener = [Net.HttpListener]::new()
        $listener.Prefixes.Add("$Endpoint/")
        $listener.Start()
        $count = 0
        $stopFile = Join-Path $State 'stop'
        while (-not (Test-Path $stopFile)) {
            $pending = $listener.GetContextAsync()
            while (-not $pending.Wait(200)) { if (Test-Path $stopFile) { break } }
            if (-not $pending.IsCompleted) { break }
            $context = $pending.Result
            $reader = [IO.StreamReader]::new($context.Request.InputStream, [Text.Encoding]::UTF8)
            $body = $reader.ReadToEnd()
            if ($context.Request.Url.AbsolutePath.StartsWith('/v1/models/')) {
                $model = [Text.Encoding]::UTF8.GetBytes((@{ type = 'model'; id = $context.Request.Url.Segments[-1]; max_tokens = 64000 } | ConvertTo-Json -Compress))
                $context.Response.ContentType = 'application/json'
                $context.Response.OutputStream.Write($model, 0, $model.Length)
                $context.Response.Close()
                continue
            }
            $count++
            [IO.File]::WriteAllText((Join-Path $State "request-$count.json"), $body)
            $hook = Join-Path $State 'on-request.ps1'
            if (Test-Path $hook) {
                & $hook
                Remove-Item $hook
            }
            $route = @{ path = $context.Request.Url.AbsolutePath; apiKey = $context.Request.Headers['x-api-key']; version = $context.Request.Headers['anthropic-version']; authorization = $context.Request.Headers['Authorization'] }
            [IO.File]::WriteAllText((Join-Path $State "route-$count.json"), ($route | ConvertTo-Json -Compress))
            $anthropic = $context.Request.Url.AbsolutePath -eq '/v1/messages'

            $statusFile = Join-Path $State 'status'
            $status = if (Test-Path $statusFile) { [int](Get-Content -Raw $statusFile) } else { 200 }
            $failOnFile = Join-Path $State 'fail-on'
            if ((Test-Path $failOnFile) -and $body.Contains((Get-Content -Raw $failOnFile))) { $status = 503 }
            $retryAfter = '0'
            $throttleFile = Join-Path $State 'throttle'
            $throttled = if (Test-Path $throttleFile) { [int](Get-Content -Raw $throttleFile) } else { 0 }
            if ($throttled -gt 0) {
                [IO.File]::WriteAllText($throttleFile, "$($throttled - 1)")
                $status = 429
                $retryAfter = '1'
            }
            $hangOnFile = Join-Path $State 'hang-on'
            if ((Test-Path $hangOnFile) -and $body.Contains((Get-Content -Raw $hangOnFile))) { continue }
            $request = $body | ConvertFrom-Json
            $payload = '{}'
            if ((Test-Path (Join-Path $State 'reject-seed')) -and $null -ne $request.seed) {
                $status = 400
                $payload = '{"error":{"message":"Unsupported parameter: ''seed''"}}'
            }
            elseif ($status -eq 200) {
                $rulesFile = Join-Path $State 'rules.json'
                $rules = if (Test-Path $rulesFile) { @(Get-Content -Raw $rulesFile | ConvertFrom-Json) } else { @() }
                $content = New-Verdict $request $rules | ConvertTo-Json -Depth 10 -Compress
                $payload = if ($anthropic) {
                    @{ content = @(@{ type = 'thinking'; thinking = ''; signature = 'firma' }, @{ type = 'text'; text = $content }); stop_reason = 'end_turn'; usage = @{ input_tokens = 100; output_tokens = 10 } } | ConvertTo-Json -Depth 6 -Compress
                }
                else { @{ choices = @(@{ message = @{ role = 'assistant'; content = $content } }); usage = @{ prompt_tokens = 100; completion_tokens = 10 } } | ConvertTo-Json -Depth 6 -Compress }
            }
            $bytes = [Text.Encoding]::UTF8.GetBytes($payload)
            $context.Response.StatusCode = $status
            if ($status -ne 200) { $context.Response.AddHeader('Retry-After', $retryAfter) }
            $context.Response.ContentType = 'application/json'
            $context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
            $context.Response.Close()
        }
        $listener.Stop()
    }

    $Guide = @'
# Guida di stile

## Per chi si scrive

La documentazione serve a chi lavora sulla piattaforma.

## Regole

### Niente riempitivi

Un'espressione che non aggiunge informazione si toglie.

~~~markdown
### Un titolo dentro un esempio non e' una regola
~~~

### Il testo parla della piattaforma, non di se stesso

Niente frasi che annunciano cosa dira' il testo.
'@

    $PartedGuide = @'
# Guida di stile

## Regole

### Niente riempitivi

Un'espressione che non aggiunge informazione si toglie.

## Regole delle sezioni

### Ogni sezione dice a chi serve

La sezione si apre con una citazione che nomina i lettori.

~~~markdown
### Un titolo dentro un esempio delle sezioni
~~~

## Regole delle decisioni

### Il titolo dice la decisione presa

Il titolo di una decisione nomina la scelta, senza sigle.
'@

    $SectionRule = 'Ogni sezione dice a chi serve'
    $DecisionRule = 'Il titolo dice la decisione presa'
    $Filler = 'Niente riempitivi'
    $SelfReference = 'Il testo parla della piattaforma, non di se stesso'
    $FixEnvironment = @{ TARGET_BRANCH = 'refs/heads/main'; SOURCE_BRANCH = 'refs/heads/feature'; STYLE_FIX = 'true'; READABILITY_MAX_WORDS = '25' }
    $ExistingDecision = "---`nstatus: accepted`n---`n`n# Copie dei dati`n`n## Contesto e problema`n`nServono copie dei dati.`n`n## Opzioni considerate`n`n- Copie in Italia.`n`n## Esito della decisione`n`nLe copie restano in Italia.`n"
    $NewDecision = "---`nstatus: accepted`n---`n`n# Copie cifrate`n`n## Contesto e problema`n`nServono copie dei dati.`n`n## Opzioni considerate`n`n- Copie in Italia.`n`n## Esito della decisione`n`nLe copie restano in Italia.`n"

    function Get-FixEnvironment([hashtable]$Overrides) {
        $environment = $FixEnvironment.Clone()
        foreach ($name in $Overrides.Keys) { $environment[$name] = $Overrides[$name] }
        return $environment
    }

    function New-Docs {
        $docs = [ordered]@{}
        $docs['docs/STYLE.md'] = $Guide
        $docs['docs/architecture/01-introduzione-e-obiettivi.md'] = "# Introduzione e obiettivi`n`nLa piattaforma aiuta il utente a parlare con l'assistenza.`n"
        $docs['docs/architecture/02-vincoli.md'] = "# Vincoli`n`nLa piattaforma gira su Azure.`n"
        $docs['docs/architecture/03-glossario.md'] = "# Glossario`n`n**Azure**: il cloud di Microsoft.`n"
        return $docs
    }

    function Edit-Docs([System.Collections.IDictionary]$Docs, [string]$Path, [string]$Old, [string]$New) {
        if (-not $Docs[$Path].Contains($Old)) { throw "Fixture: '$Old' assente da $Path" }
        $Docs[$Path] = $Docs[$Path].Replace($Old, $New)
    }

    function Set-StubRules([object[]]$Rules) {
        ConvertTo-Json -InputObject @($Rules) -Depth 4 | Set-Content (Join-Path $StubState 'rules.json')
    }

    function Reset-Stub {
        Get-ChildItem $StubState -File | Where-Object Name -NE 'stop' | Remove-Item -Force
    }

    function Get-StubRequests {
        return @(Get-ChildItem $StubState -Filter 'request-*.json' | Sort-Object { [int]($_.BaseName -replace '\D') } | ForEach-Object { Get-Content -Raw $_.FullName | ConvertFrom-Json })
    }

    function Get-UserMessage($Request) {
        return ($Request.messages | Where-Object role -EQ 'user').content
    }

    function Get-StubRoutes {
        return @(Get-ChildItem $StubState -Filter 'route-*.json' | Sort-Object { [int]($_.BaseName -replace '\D') } | ForEach-Object { Get-Content -Raw $_.FullName | ConvertFrom-Json })
    }

    function Write-Docs([System.Collections.IDictionary]$Docs, [string]$Root) {
        foreach ($path in $Docs.Keys) {
            $file = Join-Path $Root $path
            if ($null -eq $Docs[$path]) { Remove-Item $file -ErrorAction SilentlyContinue; continue }
            New-Item -ItemType Directory -Force -Path (Split-Path $file) | Out-Null
            [IO.File]::WriteAllText($file, $Docs[$path])
        }
    }

    function Invoke-StyleCheck([System.Collections.IDictionary]$Docs, [string]$Mode = '', [hashtable]$Environment = @{}, [string]$Root) {
        $ownRoot = -not $Root
        if ($ownRoot) {
            $Root = Join-Path ([IO.Path]::GetTempPath()) "pester-style-$(New-Guid)"
            Write-Docs $Docs $Root
        }
        $variables = @{ GATE_MODE = $Mode; STYLE_JUDGE_PROVIDER = ''; STYLE_JUDGE_ENDPOINT = $StubEndpoint; STYLE_JUDGE_MODEL = 'giudice'; STYLE_JUDGE_TOKEN = 'token-di-prova'; ANTHROPIC_API_KEY = ''; TARGET_BRANCH = ''; SOURCE_BRANCH = ''; STYLE_GUIDE = ''; DOCS_GLOSSARY = '03-glossario.md'; STYLE_FIX = ''; STYLE_MAX_ROUNDS = ''; STYLE_MAX_FINDINGS = ''; STYLE_JUDGE_SEED = ''; READABILITY_MAX_WORDS = ''; READABILITY_GULPEASE = ''; SYSTEM_ACCESSTOKEN = ''; STYLE_REFERENCE = '' }
        foreach ($name in $Environment.Keys) { $variables[$name] = $Environment[$name] }

        Push-Location $Root
        $previousEncoding = [Console]::OutputEncoding
        [Console]::OutputEncoding = [Text.UTF8Encoding]::new()
        $previous = @{}
        try {
            foreach ($name in $variables.Keys) {
                $previous[$name] = [Environment]::GetEnvironmentVariable($name)
                [Environment]::SetEnvironmentVariable($name, $variables[$name])
            }
            $output = & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File $ScriptPath 2>&1
            return @{ ExitCode = $LASTEXITCODE; Output = ($output -join "`n") }
        }
        finally {
            foreach ($name in $previous.Keys) { [Environment]::SetEnvironmentVariable($name, $previous[$name]) }
            [Console]::OutputEncoding = $previousEncoding
            Pop-Location
            if ($ownRoot) { Remove-Item -Recurse -Force $Root -ErrorAction SilentlyContinue }
        }
    }

    function Get-Issues([string]$Output, [string]$Level = 'error') {
        return @([regex]::Matches($Output, "##vso\[task\.logissue type=$Level\]([^\r\n]*)") | ForEach-Object { $_.Groups[1].Value })
    }

    function Get-JudgedFiles {
        return @(Get-StubRequests | ForEach-Object { [regex]::Match((Get-UserMessage $_), '(?:SEZIONE|DECISIONE) DA GIUDICARE \(([^)]+)\)').Groups[1].Value })
    }

    function Invoke-Git {
        $output = git -c user.name=t -c user.email=t@t -c core.autocrlf=false @args 2>&1
        if ($LASTEXITCODE -ne 0) { throw "git ${args}: $output" }
        return $output
    }

    function New-PullRequestRepository([scriptblock]$Change, [scriptblock]$Base = {}) {
        $root = Join-Path ([IO.Path]::GetTempPath()) "pester-style-pr-$(New-Guid)"
        $docs = New-Docs
        & $Base $docs
        Write-Docs $docs $root
        Push-Location $root
        try {
            Invoke-Git init -q -b main | Out-Null
            Invoke-Git config core.autocrlf false | Out-Null
            Invoke-Git commit -q --allow-empty -m init | Out-Null
            Invoke-Git add -A | Out-Null
            Invoke-Git commit -q -m base | Out-Null
            Invoke-Git update-ref refs/remotes/origin/main HEAD | Out-Null
            Invoke-Git checkout -q -b feature | Out-Null
            & $Change $docs
            Write-Docs $docs $root
            Invoke-Git add -A | Out-Null
            Invoke-Git commit -q -m change | Out-Null
        }
        finally { Pop-Location }
        return $root
    }

    # Come la build di una PR su Azure DevOps: il ramo della PR e' su un origin, e la copia di
    # lavoro e' il commit di merge del ramo nella destinazione.
    function New-OriginRepository([scriptblock]$Change, [scriptblock]$Base = {}) {
        $bare = Join-Path ([IO.Path]::GetTempPath()) "pester-style-origin-$(New-Guid)"
        $root = Join-Path ([IO.Path]::GetTempPath()) "pester-style-build-$(New-Guid)"
        Invoke-Git init -q --bare -b main $bare | Out-Null
        $docs = New-Docs
        & $Base $docs
        Write-Docs $docs $root
        Push-Location $root
        try {
            Invoke-Git init -q -b main | Out-Null
            Invoke-Git config core.autocrlf false | Out-Null
            Invoke-Git add -A | Out-Null
            Invoke-Git commit -q -m base | Out-Null
            Invoke-Git remote add origin $bare | Out-Null
            Invoke-Git push -q origin main | Out-Null
            Invoke-Git checkout -q -b feature | Out-Null
            & $Change $docs
            Write-Docs $docs $root
            Invoke-Git add -A | Out-Null
            Invoke-Git commit -q -m change | Out-Null
            Invoke-Git push -q origin feature | Out-Null
            Invoke-Git fetch -q origin | Out-Null
            Invoke-Git checkout -q --detach origin/main | Out-Null
            Invoke-Git merge -q --no-ff --no-edit origin/feature | Out-Null
            $feature = Invoke-Git rev-parse origin/feature
        }
        finally { Pop-Location }
        return @{ Root = $root; Bare = $bare; Feature = $feature }
    }

    # Come un job che va in timeout: lo script si ferma a meta' giudizio e il processo si chiude da fuori.
    function Invoke-InterruptedStyleCheck($Repository, [hashtable]$Environment, [string]$Side) {
        $variables = @{ GATE_MODE = 'enforce'; STYLE_JUDGE_PROVIDER = ''; STYLE_JUDGE_ENDPOINT = $StubEndpoint; STYLE_JUDGE_MODEL = 'giudice'; STYLE_JUDGE_TOKEN = 'token-di-prova'; ANTHROPIC_API_KEY = ''; STYLE_GUIDE = ''; DOCS_GLOSSARY = '03-glossario.md'; STYLE_MAX_ROUNDS = ''; STYLE_MAX_FINDINGS = ''; STYLE_JUDGE_SEED = ''; READABILITY_GULPEASE = ''; SYSTEM_ACCESSTOKEN = '' }
        foreach ($name in $Environment.Keys) { $variables[$name] = $Environment[$name] }
        $previous = @{}
        foreach ($name in $variables.Keys) {
            $previous[$name] = [Environment]::GetEnvironmentVariable($name)
            [Environment]::SetEnvironmentVariable($name, $variables[$name])
        }
        $window = if ($IsWindows) { @{ WindowStyle = 'Hidden' } } else { @{} }
        try { $process = Start-Process (Get-Process -Id $PID).Path -ArgumentList @('-NoProfile', '-NonInteractive', '-File', $ScriptPath) -WorkingDirectory $Repository.Root -PassThru @window }
        finally { foreach ($name in $previous.Keys) { [Environment]::SetEnvironmentVariable($name, $previous[$name]) } }
        $deadline = (Get-Date).AddMinutes(2)
        while ((Get-Date) -lt $deadline -and -not (git -C $Repository.Bare branch --list $Side)) { Start-Sleep -Milliseconds 200 }
        Start-Sleep -Seconds 1
        Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
        $process.WaitForExit()
    }

    function Update-BuildToFeature($Repository) {
        Push-Location $Repository.Root
        try {
            Invoke-Git reset -q --hard | Out-Null
            Invoke-Git fetch -q origin | Out-Null
            Invoke-Git checkout -q --detach origin/main | Out-Null
            Invoke-Git merge -q --no-ff --no-edit origin/feature | Out-Null
        }
        finally { Pop-Location }
    }

    function Get-FeatureTip($Repository) {
        return Invoke-Git -C $Repository.Bare rev-parse feature
    }

    function Get-FeatureFile($Repository, [string]$Path) {
        return (Invoke-Git -C $Repository.Bare show "feature:$Path") -join "`n"
    }

    function Remove-Repository($Repository) {
        Remove-Item -Recurse -Force $Repository.Root, $Repository.Bare -ErrorAction SilentlyContinue
    }
}

AfterAll {
    Set-Content (Join-Path $StubState 'stop') ''
    Wait-Job $Stub -Timeout 10 | Out-Null
    Remove-Job $Stub -Force -ErrorAction SilentlyContinue
    Remove-Item -Recurse -Force $StubState -ErrorAction SilentlyContinue
}

Describe "Funzionalità: Verifica della documentazione architetturale — giudizio dello stile" {

    Context "Scenario: documento completo e chiaro" {
        It "Allora la verifica passa" {
            Reset-Stub
            $res = Invoke-StyleCheck (New-Docs)
            Get-Issues $res.Output | Should -BeNullOrEmpty -Because ($res.Output)
            $res.ExitCode | Should -Be 0
        }
    }

    Context "Schema dello scenario: testo che viola la guida di stile — <sezione>, <regola>" -ForEach @(
        @{ sezione = 'Introduzione e obiettivi'; file = '01-introduzione-e-obiettivi.md'; originale = 'La piattaforma aiuta'; frase = 'È importante sottolineare che la piattaforma aiuta'; regola = 'Niente riempitivi' }
        @{ sezione = 'Vincoli'; file = '02-vincoli.md'; originale = 'La piattaforma gira'; frase = 'In questa sezione vedremo che la piattaforma gira'; regola = 'Il testo parla della piattaforma, non di se stesso' }
    ) {
        BeforeAll {
            Reset-Stub
            Set-StubRules @(@{ match = $frase; rule = $regola })
            $docs = New-Docs
            Edit-Docs $docs "docs/architecture/$file" $originale $frase
            $res = Invoke-StyleCheck $docs
        }

        It "Quando il modello giudica la sezione con la guida di stile del repository come istruzioni" {
            $requests = Get-StubRequests
            $requests | Should -Not -BeNullOrEmpty
            $requests | ForEach-Object { ($_.messages | Where-Object role -EQ 'system').content | Should -BeLike "*$Guide*" }
        }

        It "Allora la verifica fallisce" {
            $res.ExitCode | Should -Be 1
        }

        It "E nomina la sezione e la regola della guida" {
            Get-Issues $res.Output | Where-Object { $_.StartsWith("${sezione}: $regola («$frase»") } | Should -Not -BeNullOrEmpty -Because ($res.Output)
        }
    }

    Context "Scenario: lo stile appartiene al repository della documentazione" {
        BeforeAll {
            Reset-Stub
            $newRule = 'Niente punti esclamativi'
            Set-StubRules @(@{ match = 'gira su Azure!'; rule = $newRule })
            $docs = New-Docs
            Edit-Docs $docs 'docs/STYLE.md' '### Niente riempitivi' "### $newRule`n`nUna frase si chiude con un punto.`n`n### Niente riempitivi"
            Edit-Docs $docs 'docs/architecture/02-vincoli.md' 'gira su Azure.' 'gira su Azure!'
            $pipelineFiles = Get-ChildItem "$PSScriptRoot/../../../../../V3" -Recurse -File | Get-FileHash | ForEach-Object Hash
            $res = Invoke-StyleCheck $docs
        }

        It "Dato una regola nuova aggiunta alla guida di stile del repository" {
            (Get-StubRequests)[0].messages[0].content | Should -BeLike "*### $newRule*"
        }

        It "Allora la verifica fallisce nominando la sezione e la regola nuova" {
            $res.ExitCode | Should -Be 1
            Get-Issues $res.Output | Where-Object { $_.StartsWith("Vincoli: $newRule (") } | Should -Not -BeNullOrEmpty -Because ($res.Output)
        }

        It "E la pipeline non è cambiata" {
            Get-ChildItem "$PSScriptRoot/../../../../../V3" -Recurse -File | Get-FileHash | ForEach-Object Hash | Should -Be $pipelineFiles
        }
    }

    Context "Scenario: il giudizio non è disponibile" {
        BeforeAll {
            Reset-Stub
            Set-Content (Join-Path $StubState 'status') '503'
            $res = Invoke-StyleCheck (New-Docs)
        }

        It "Allora la verifica fallisce nominando il giudizio dello stile e il motivo" {
            $res.ExitCode | Should -Be 1
            Get-Issues $res.Output | Where-Object { $_ -match '^giudizio dello stile: verifica non eseguita \(01-introduzione-e-obiettivi\.md: .*503' } | Should -Not -BeNullOrEmpty -Because ($res.Output)
        }

        It "E riprova prima di arrendersi" {
            @(Get-StubRequests).Count | Should -Be 10
        }
    }

    Context "Scenario: il limite di token al minuto rifiuta le prime richieste" {
        BeforeAll {
            Reset-Stub
            Set-Content (Join-Path $StubState 'throttle') '4'
            $started = Get-Date
            $res = Invoke-StyleCheck (New-Docs)
            $elapsed = (Get-Date) - $started
        }

        It "Allora la verifica passa" {
            $res.ExitCode | Should -Be 0 -Because ($res.Output)
        }

        It "E aspetta quanto chiede Retry-After, non il raddoppio" {
            $elapsed.TotalSeconds | Should -BeLessThan 25
        }
    }

    Context "Scenario: il giudizio copre tutte le regole in un solo passaggio" {
        BeforeAll {
            Reset-Stub
            Set-StubRules @(
                @{ match = 'È importante sottolineare che'; rule = $Filler }
                @{ match = 'Va detto che'; rule = $Filler }
                @{ match = 'In questa sezione vedremo che'; rule = $SelfReference })
            $docs = New-Docs
            $docs['docs/architecture/02-vincoli.md'] = "# Vincoli`n`nIn questa sezione vedremo che la piattaforma gira su Azure.`n`nÈ importante sottolineare che i dati restano in Italia.`n`n- Va detto che le reti sono separate.`n"
            $res = Invoke-StyleCheck $docs
            $request = Get-StubRequests | Where-Object { (Get-UserMessage $_) -like '*SEZIONE DA GIUDICARE (02-vincoli.md)*' }
        }

        It "Dato una sezione modificata che viola tre regole diverse della guida di stile" {
            @($request).Count | Should -Be 1
        }

        It "Allora il modello riceve in una sola richiesta tutte le unità modificate della sezione" {
            $user = Get-UserMessage $request
            $user | Should -BeLike '*`[2`*`] In questa sezione vedremo*'
            $user | Should -BeLike '*`[3`*`] È importante sottolineare*'
            $user | Should -BeLike '*`[4`*`] - Va detto che*'
        }

        It "E la risposta è l'elenco delle violazioni, ognuna con il titolo di una regola della guida" {
            $schema = $request.response_format.json_schema.schema
            $schema.required | Should -Be @('violations')
            $schema.properties.violations.items.required | Should -Be @('rule', 'unit', 'excerpt', 'explanation', 'edits')
            $schema.properties.violations.items.properties.rule.enum | Should -Be @($Filler, $SelfReference)
        }

        It "E la verifica nomina le tre violazioni" {
            $issues = Get-Issues $res.Output
            $issues | Where-Object { $_.StartsWith("Vincoli: $Filler («È importante sottolineare che»") } | Should -Not -BeNullOrEmpty -Because ($res.Output)
            $issues | Where-Object { $_.StartsWith("Vincoli: $Filler («Va detto che»") } | Should -Not -BeNullOrEmpty -Because ($res.Output)
            $issues | Where-Object { $_.StartsWith("Vincoli: $SelfReference («In questa sezione vedremo che»") } | Should -Not -BeNullOrEmpty -Because ($res.Output)
        }
    }

    Context "Scenario: si giudicano solo le righe cambiate" {
        BeforeAll {
            Reset-Stub
            Set-StubRules @(
                @{ match = 'gira su Azure'; rule = $Filler; everywhere = $true }
                @{ match = 'Inoltre'; rule = $Filler; everywhere = $true })
            $root = New-PullRequestRepository -Base { param($d) Edit-Docs $d 'docs/architecture/02-vincoli.md' 'gira su Azure.' "gira su Azure.`n`nI dati restano in Italia." } `
                -Change { param($d) Edit-Docs $d 'docs/architecture/02-vincoli.md' 'I dati restano' 'Inoltre i dati restano' }
            $res = Invoke-StyleCheck -Root $root -Environment @{ TARGET_BRANCH = 'refs/heads/main' }
            Remove-Item -Recurse -Force $root
        }

        It "Dato una sezione già giudicata in cui cambia un solo paragrafo" {
            $user = Get-UserMessage (Get-StubRequests)[0]
            $user | Should -BeLike '*`[2`] La piattaforma gira su Azure.*'
            $user | Should -BeLike '*`[3`*`] Inoltre i dati restano in Italia.*'
        }

        It "Allora la verifica nomina solo violazioni del paragrafo cambiato" {
            $issues = Get-Issues $res.Output
            $issues | Where-Object { $_ -like '*«Inoltre»*' } | Should -Not -BeNullOrEmpty -Because ($res.Output)
            $issues | Where-Object { $_ -like '*«gira su Azure»*' } | Should -BeNullOrEmpty
        }
    }

    Context "Scenario: la pipeline corregge e verifica il risultato" {
        BeforeAll {
            Reset-Stub
            Set-StubRules @(@{ match = 'È importante sottolineare che i dati'; rule = $Filler; replacement = 'I dati' })
            $repository = New-OriginRepository { param($d) Edit-Docs $d 'docs/architecture/02-vincoli.md' 'gira su Azure.' "gira su Azure.`n`nÈ importante sottolineare che i dati restano in Italia." }
            $res = Invoke-StyleCheck -Root $repository.Root -Mode 'enforce' -Environment $FixEnvironment
            $requests = Get-StubRequests
        }

        AfterAll { Remove-Repository $repository }

        It "Allora la pipeline applica la correzione proposta dal modello" {
            $vincoli = Get-FeatureFile $repository 'docs/architecture/02-vincoli.md'
            $vincoli | Should -BeLike '*I dati restano in Italia.*' -Because ($res.Output)
            $vincoli | Should -Not -BeLike '*È importante*'
        }

        It "E il modello giudica di nuovo le righe corrette" {
            $requests.Count | Should -Be 2
            Get-UserMessage $requests[1] | Should -BeLike '*`[3`*`] I dati restano in Italia.*'
        }

        It "E i controlli oggettivi passano sul testo corretto" {
            $res.Output | Should -Match 'Documento in docs/architecture valido'
        }

        It "E il ramo della PR riceve un commit con le correzioni e il segno del file giudicato" {
            Invoke-Git -C $repository.Bare log -1 --format=%B feature | Should -Contain 'Style-Judge-Done: docs/architecture/02-vincoli.md'
            Invoke-Git -C $repository.Bare rev-parse 'feature^' | Should -Be $repository.Feature
        }

        It "E il registro della pipeline mostra il diff delle correzioni" {
            $res.Output | Should -Match '##\[group\]Correzioni del giudizio dello stile'
            $res.Output | Should -Match '(?m)^-È importante sottolineare che i dati restano in Italia\.'
            $res.Output | Should -Match '(?m)^\+I dati restano in Italia\.'
        }

        It "E la verifica passa" {
            $res.ExitCode | Should -Be 0 -Because ($res.Output)
        }

        Context "Scenario: lo stesso testo non si giudica due volte" {
            BeforeAll {
                $tip = Get-FeatureTip $repository
                Update-BuildToFeature $repository
                Reset-Stub
                $again = Invoke-StyleCheck -Root $repository.Root -Mode 'enforce' -Environment $FixEnvironment
            }

            It "Allora il modello non riceve richieste" {
                @(Get-StubRequests).Count | Should -Be 0
            }

            It "E la verifica passa" {
                $again.ExitCode | Should -Be 0 -Because ($again.Output)
                Get-FeatureTip $repository | Should -Be $tip
            }
        }
    }

    Context "Schema dello scenario: una correzione non accettabile si scarta — <difetto>" -ForEach @(
        @{ difetto = 'rende una frase più lunga del massimo della configurazione'; sezione = 'Vincoli'; vecchio = 'gira su Azure.'; nuovo = 'gira su Azure in Italia.'; regola = @{ match = 'gira su Azure in Italia'; replacement = 'gira su Azure in Italia, con una rete per ogni ambiente e una regola per ogni passaggio fra due parti che si parlano solo quando serve davvero e mai altrimenti' } }
        @{ difetto = 'modifica un diagramma'; sezione = 'Vincoli'; vecchio = 'gira su Azure.'; nuovo = "gira su Azure.`n`n``````mermaid`nflowchart LR`n  A --> B`n```````n"; regola = @{ match = 'A --> B'; replacement = 'A --> C' } }
        @{ difetto = 'modifica un titolo imposto dal modello del documento'; sezione = 'Vincoli della piattaforma'; vecchio = '# Vincoli'; nuovo = '# Vincoli della piattaforma'; regola = @{ match = 'Vincoli della piattaforma'; replacement = 'Vincoli' } }
        @{ difetto = 'cerca un testo che la sezione non contiene'; sezione = 'Vincoli'; vecchio = 'gira su Azure.'; nuovo = 'gira su Azure in Italia.'; regola = @{ match = 'gira su Azure in Italia'; find = 'testo assente'; replacement = 'gira in Italia' } }
    ) {
        BeforeAll {
            Reset-Stub
            $regola.rule = $Filler
            Set-StubRules @($regola)
            $repository = New-OriginRepository { param($d) Edit-Docs $d 'docs/architecture/02-vincoli.md' $vecchio $nuovo }
            $res = Invoke-StyleCheck -Root $repository.Root -Mode 'enforce' -Environment $FixEnvironment
        }

        AfterAll { Remove-Repository $repository }

        It "Allora la correzione è scartata" {
            Get-Issues $res.Output | Where-Object { $_ -like '*correzione scartata*' } | Should -Not -BeNullOrEmpty -Because ($res.Output)
        }

        It "E la verifica fallisce nominando la sezione e la regola" {
            $res.ExitCode | Should -Be 1
            Get-Issues $res.Output | Where-Object { $_.StartsWith("${sezione}: $Filler («$($regola.match)»") } | Should -Not -BeNullOrEmpty -Because ($res.Output)
        }

        It "E il ramo della PR riceve il segno del giudizio con l'unità in sospeso" {
            $message = Invoke-Git -C $repository.Bare log -1 --format=%B feature
            $message | Should -Contain 'Style-Judge-Done: docs/architecture/02-vincoli.md'
            $message | Where-Object { $_ -like "Style-Judge-Pending: docs/architecture/02-vincoli.md`t*" } | Should -Not -BeNullOrEmpty -Because ($res.Output)
            Invoke-Git -C $repository.Bare rev-parse 'feature^' | Should -Be $repository.Feature
        }
    }

    Context "Scenario: una correzione scartata torna al modello con il motivo" {
        BeforeAll {
            Reset-Stub
            Set-StubRules @(@{
                    match            = 'È importante sottolineare che i dati'
                    rule             = $Filler
                    replacement      = 'I dati, che sono quelli dei cittadini, degli enti, degli operatori e dei servizi collegati alla piattaforma in ogni ambiente di sviluppo, di collaudo e di produzione'
                    retryReplacement = 'I dati' })
            $repository = New-OriginRepository { param($d) Edit-Docs $d 'docs/architecture/02-vincoli.md' 'gira su Azure.' "gira su Azure.`n`nÈ importante sottolineare che i dati restano in Italia." }
            $res = Invoke-StyleCheck -Root $repository.Root -Mode 'enforce' -Environment $FixEnvironment
            $requests = Get-StubRequests
        }

        AfterAll { Remove-Repository $repository }

        It "Dato una correzione scartata perché porta una frase oltre il massimo" {
            $requests.Count | Should -Be 3
        }

        It "Quando il modello giudica di nuovo l'unità, riceve il motivo dello scarto" {
            $user = Get-UserMessage $requests[1]
            $user | Should -BeLike '*`[3`*`] È importante sottolineare*'
            $user | Should -BeLike "*RILIEVI E CORREZIONI SCARTATE NEI GIRI PRECEDENTI*``[3``] ${Filler}: la correzione porta una frase a * parole, massimo 25*"
        }

        It "Allora la seconda correzione si applica e la verifica passa" {
            $res.ExitCode | Should -Be 0 -Because ($res.Output)
            Get-FeatureFile $repository 'docs/architecture/02-vincoli.md' | Should -BeLike '*I dati restano in Italia.*'
        }
    }

    Context "Scenario: il tratto da correggere è un nome contenuto in un nome più lungo" {
        BeforeAll {
            Reset-Stub
            Set-StubRules @(@{ match = 'IGestore'; rule = $Filler; find = 'Gestore'; replacement = '`Gestore` (il gestore)'; until = '`Gestore` (il gestore)' })
            $repository = New-OriginRepository { param($d) Edit-Docs $d 'docs/architecture/02-vincoli.md' 'gira su Azure.' 'usa Gestore e IGestore.' }
            $res = Invoke-StyleCheck -Root $repository.Root -Mode 'enforce' -Environment $FixEnvironment
        }

        AfterAll { Remove-Repository $repository }

        It "Allora la correzione cambia il nome come parola intera, non quello più lungo" {
            Get-FeatureFile $repository 'docs/architecture/02-vincoli.md' | Should -BeLike '*usa ?Gestore? (il gestore) e IGestore.*'
        }

        It "E la verifica passa" {
            $res.ExitCode | Should -Be 0 -Because ($res.Output -join "`n")
        }
    }

    Context "Scenario: la correzione non gira all'infinito" {
        BeforeAll {
            Reset-Stub
            Set-StubRules @(@{ match = 'gira su Azure'; rule = $Filler; replacement = 'gira su Azure davvero' })
            $repository = New-OriginRepository { param($d) Edit-Docs $d 'docs/architecture/02-vincoli.md' 'gira su Azure.' 'gira su Azure in Italia.' }
            $res = Invoke-StyleCheck -Root $repository.Root -Mode 'enforce' -Environment (Get-FixEnvironment @{ STYLE_MAX_ROUNDS = '3' })
        }

        AfterAll { Remove-Repository $repository }

        It "Allora la pipeline si ferma dopo il numero massimo di giri della configurazione" {
            @(Get-StubRequests).Count | Should -Be 3
        }

        It "E la verifica fallisce nominando le violazioni rimaste" {
            $res.ExitCode | Should -Be 1
            Get-Issues $res.Output | Where-Object { $_.StartsWith("Vincoli: $Filler («gira su Azure»") -and $_ -like '*la correzione non toglie la violazione*' } | Should -Not -BeNullOrEmpty -Because ($res.Output)
        }

        It "E il ramo della PR riceve le correzioni valide con le unità rimaste in sospeso" {
            Get-FeatureFile $repository 'docs/architecture/02-vincoli.md' | Should -BeLike '*La piattaforma gira su Azure in Italia.*'
            $message = Invoke-Git -C $repository.Bare log -1 --format=%B feature
            $message | Should -Contain 'Style-Judge-Done: docs/architecture/02-vincoli.md'
            $message | Where-Object { $_ -like "Style-Judge-Pending: docs/architecture/02-vincoli.md`t*gira su Azure in Italia*" } | Should -Not -BeNullOrEmpty
        }
    }

    Context "Scenario: violazioni rimaste oltre la soglia" {
        BeforeAll {
            Reset-Stub
            Set-StubRules @(@{ match = 'gira su Azure in Italia'; rule = $Filler; find = 'testo assente'; replacement = 'gira in Italia' })
            $repository = New-OriginRepository { param($d) Edit-Docs $d 'docs/architecture/02-vincoli.md' 'gira su Azure.' 'gira su Azure in Italia.' }
            $res = Invoke-StyleCheck -Root $repository.Root -Mode 'enforce' -Environment $FixEnvironment
        }

        AfterAll { Remove-Repository $repository }

        It "Dato la soglia di default, zero violazioni tollerate" {
            @(Get-StubRequests).Count | Should -Be 4
        }

        It "Allora la verifica fallisce nominando la violazione rimasta" {
            $res.ExitCode | Should -Be 1
            Get-Issues $res.Output | Where-Object { $_.StartsWith("Vincoli: $Filler («gira su Azure in Italia»") } | Should -Not -BeNullOrEmpty -Because ($res.Output)
        }

        It "E il ramo della PR riceve il segno del giudizio con l'unità in sospeso" {
            $message = Invoke-Git -C $repository.Bare log -1 --format=%B feature
            $message | Should -Contain 'Style-Judge-Done: docs/architecture/02-vincoli.md'
            @($message | Where-Object { $_ -like "Style-Judge-Pending: docs/architecture/02-vincoli.md`t*gira su Azure in Italia*" }).Count | Should -Be 1
            Invoke-Git -C $repository.Bare rev-parse 'feature^' | Should -Be $repository.Feature
        }

        Context "Scenario: il giudizio dopo rilegge solo le unità in sospeso" {
            BeforeAll {
                Update-BuildToFeature $repository
                Reset-Stub
                $again = Invoke-StyleCheck -Root $repository.Root -Mode 'enforce' -Environment $FixEnvironment
                $requests = @(Get-StubRequests)
            }

            It "Allora il modello giudica solo la sezione con l'unità in sospeso" {
                Get-JudgedFiles | Select-Object -Unique | Should -Be @('02-vincoli.md')
            }

            It "E nella sezione è segnata solo quell'unità" {
                $marked = [regex]::Matches((Get-UserMessage $requests[0]), '\[\d+\*\] .*')
                @($marked).Count | Should -Be 1
                $marked[0].Value | Should -BeLike '*gira su Azure in Italia*'
            }

            It "E la verifica passa quando l'unità in sospeso non ha più violazioni" {
                $again.ExitCode | Should -Be 0 -Because ($again.Output -join "`n")
                $message = Invoke-Git -C $repository.Bare log -1 --format=%B feature
                $message | Should -Contain 'Style-Judge-Done: docs/architecture/02-vincoli.md'
                $message | Where-Object { $_ -like 'Style-Judge-Pending:*' } | Should -BeNullOrEmpty
            }
        }
    }

    Context "Scenario: rilanciato, il giudizio riprende a correggere l'unità in sospeso" {
        BeforeAll {
            Reset-Stub
            Set-StubRules @(@{ match = 'gira su Azure in Italia'; rule = $Filler; find = 'testo assente'; replacement = 'gira in Italia' })
            $repository = New-OriginRepository { param($d) Edit-Docs $d 'docs/architecture/02-vincoli.md' 'gira su Azure.' 'gira su Azure in Italia.' }
            Invoke-StyleCheck -Root $repository.Root -Mode 'enforce' -Environment $FixEnvironment | Out-Null
            Update-BuildToFeature $repository
            Reset-Stub
            Set-StubRules @(@{ match = 'gira su Azure in Italia'; rule = $Filler; replacement = 'gira in Italia' })
            $again = Invoke-StyleCheck -Root $repository.Root -Mode 'enforce' -Environment $FixEnvironment
            $requests = @(Get-StubRequests)
        }

        AfterAll { Remove-Repository $repository }

        It "Dato il ramo della PR con il rilievo rimasto nel commit del file" {
            $message = Invoke-Git -C $repository.Bare log -1 --format=%B 'feature^'
            $message | Where-Object { $_ -like "Style-Judge-Pending: docs/architecture/02-vincoli.md`t*gira su Azure in Italia*`t$Filler (*correzioni scartate:*" } | Should -Not -BeNullOrEmpty
        }

        It "Allora il modello giudica solo la sezione con l'unità in sospeso" {
            Get-JudgedFiles | Select-Object -Unique | Should -Be @('02-vincoli.md')
        }

        It "E al primo giro riceve il rilievo salvato, con le correzioni già scartate" {
            Get-UserMessage $requests[0] | Should -BeLike "*RILIEVI E CORREZIONI SCARTATE NEI GIRI PRECEDENTI*rilievo rimasto: $Filler (*correzioni scartate:*"
        }

        It "E la correzione si applica e il giro dopo la conferma" {
            @(Get-StubRequests).Count | Should -Be 2
            Get-FeatureFile $repository 'docs/architecture/02-vincoli.md' | Should -BeLike '*La piattaforma gira in Italia.*'
        }

        It "E il ramo della PR riceve il commit del file senza unità in sospeso" {
            $message = Invoke-Git -C $repository.Bare log -1 --format=%B feature
            $message | Should -Contain 'Style-Judge-Done: docs/architecture/02-vincoli.md'
            $message | Where-Object { $_ -like 'Style-Judge-Pending:*' } | Should -BeNullOrEmpty
        }

        It "E la verifica passa" {
            $again.ExitCode | Should -Be 0 -Because ($again.Output -join "`n")
        }
    }

    Context "Scenario: rilanciato, nessuna correzione toglie la violazione in sospeso" {
        BeforeAll {
            Reset-Stub
            Set-StubRules @(@{ match = 'gira su Azure in Italia'; rule = $Filler; find = 'testo assente'; replacement = 'gira in Italia' })
            $repository = New-OriginRepository { param($d) Edit-Docs $d 'docs/architecture/02-vincoli.md' 'gira su Azure.' 'gira su Azure in Italia.' }
            Invoke-StyleCheck -Root $repository.Root -Mode 'enforce' -Environment $FixEnvironment | Out-Null
            Update-BuildToFeature $repository
            $judged = Get-FeatureTip $repository
            Reset-Stub
            Set-StubRules @(@{ match = 'gira su Azure in Italia'; rule = $Filler; find = 'testo assente'; replacement = 'gira in Italia' })
            $again = Invoke-StyleCheck -Root $repository.Root -Mode 'enforce' -Environment $FixEnvironment
        }

        AfterAll { Remove-Repository $repository }

        It "Allora il modello prova a correggerla con tutti i giri" {
            @(Get-StubRequests).Count | Should -Be 4
        }

        It "E il ramo della PR non cambia, perché un push avvierebbe un'altra build sullo stesso rilievo" {
            Get-FeatureTip $repository | Should -Be $judged
        }

        It "E la verifica fallisce nominando la violazione rimasta" {
            $again.ExitCode | Should -Be 1
            Get-Issues $again.Output | Where-Object { $_.StartsWith("Vincoli: $Filler («gira su Azure in Italia»") } | Should -Not -BeNullOrEmpty -Because ($again.Output)
        }
    }

    Context "Scenario: violazioni rimaste entro la soglia" {
        BeforeAll {
            Reset-Stub
            Set-StubRules @(@{ match = 'gira su Azure in Italia'; rule = $Filler; find = 'testo assente'; replacement = 'gira in Italia' })
            $repository = New-OriginRepository { param($d) Edit-Docs $d 'docs/architecture/02-vincoli.md' 'gira su Azure.' 'gira su Azure in Italia.' }
            $res = Invoke-StyleCheck -Root $repository.Root -Mode 'enforce' -Environment (Get-FixEnvironment @{ STYLE_MAX_FINDINGS = '1' })
        }

        AfterAll { Remove-Repository $repository }

        It "Allora la violazione resta come avviso che nomina la sezione e la regola" {
            Get-Issues $res.Output 'warning' | Where-Object { $_.StartsWith("Vincoli: $Filler («gira su Azure in Italia»") } | Should -Not -BeNullOrEmpty -Because ($res.Output)
        }

        It "E la verifica passa con esito parziale" {
            Get-Issues $res.Output | Should -BeNullOrEmpty
            $res.Output | Should -Match 'task\.complete result=SucceededWithIssues'
            $res.ExitCode | Should -Be 0
        }

        It "E il ramo della PR riceve il segno del giudizio senza unità in sospeso" {
            $message = Invoke-Git -C $repository.Bare log -1 --format=%B feature
            $message | Should -Contain 'Style-Judge: clean'
            $message | Where-Object { $_ -like 'Style-Judge-Pending:*' } | Should -BeNullOrEmpty
        }

        Context "Scenario: il giudizio dopo non rifà il lavoro" {
            BeforeAll {
                Update-BuildToFeature $repository
                Reset-Stub
                $again = Invoke-StyleCheck -Root $repository.Root -Mode 'enforce' -Environment (Get-FixEnvironment @{ STYLE_MAX_FINDINGS = '1' })
            }

            It "Allora il modello non riceve richieste e la verifica passa" {
                @(Get-StubRequests).Count | Should -Be 0
                $again.ExitCode | Should -Be 0 -Because ($again.Output)
            }
        }
    }

    Context "Schema dello scenario: la soglia delle violazioni tollerate — <soglia>" -ForEach @(
        @{ soglia = '2'; uscita = 1; livello = 'error' }
        @{ soglia = '3'; uscita = 0; livello = 'warning' }
        @{ soglia = '-1'; uscita = 0; livello = 'warning' }
    ) {
        BeforeAll {
            Reset-Stub
            Set-StubRules @(
                @{ match = 'È importante sottolineare che'; rule = $Filler }
                @{ match = 'Va detto che'; rule = $Filler }
                @{ match = 'In questa sezione vedremo che'; rule = $SelfReference })
            $docs = New-Docs
            $docs['docs/architecture/02-vincoli.md'] = "# Vincoli`n`nIn questa sezione vedremo che la piattaforma gira su Azure.`n`nÈ importante sottolineare che i dati restano in Italia.`n`n- Va detto che le reti sono separate.`n"
            $res = Invoke-StyleCheck $docs -Environment @{ STYLE_MAX_FINDINGS = $soglia }
        }

        It "Dato tre violazioni, la verifica le nomina tutte e tre al livello della soglia" {
            @(Get-Issues $res.Output $livello).Count | Should -Be 3 -Because ($res.Output)
        }

        It "E l'esito dipende dalla soglia" {
            $res.ExitCode | Should -Be $uscita
        }
    }
}

Describe "Test-DocumentationStyle — cosa si manda al modello" {

    BeforeEach { Reset-Stub }

    It "Giudica ogni sezione una volta e non il glossario" {
        Invoke-StyleCheck (New-Docs) | Out-Null
        Get-JudgedFiles | Should -Be @('01-introduzione-e-obiettivi.md', '02-vincoli.md')
    }

    It "Manda il glossario come contesto di ogni sezione" {
        Invoke-StyleCheck (New-Docs) | Out-Null
        Get-StubRequests | ForEach-Object { Get-UserMessage $_ | Should -BeLike '*il cloud di Microsoft*' }
    }

    It "Chiede una risposta nel formato fissato, con il deployment configurato" {
        Invoke-StyleCheck (New-Docs) | Out-Null
        $request = (Get-StubRequests)[0]
        $request.model | Should -Be 'giudice'
        $request.response_format.type | Should -Be 'json_schema'
        $request.response_format.json_schema.strict | Should -BeTrue
        $request.response_format.json_schema.schema.properties.violations.items.required | Should -Be @('rule', 'unit', 'excerpt', 'explanation', 'edits')
    }

    It "Le regole sono i titoli della parte Regole, non quelli degli esempi" {
        Invoke-StyleCheck (New-Docs) | Out-Null
        @((Get-StubRequests)[0].response_format.json_schema.schema.properties.violations.items.properties.rule.enum).Count | Should -Be 2
    }

    It "Chiede il seme configurato" {
        Invoke-StyleCheck (New-Docs) -Environment @{ STYLE_JUDGE_SEED = '7' } | Out-Null
        Get-StubRequests | ForEach-Object { $_.seed | Should -Be 7 }
    }

    It "Riprova senza seme se il modello lo rifiuta" {
        Set-Content (Join-Path $StubState 'reject-seed') ''
        $res = Invoke-StyleCheck (New-Docs)
        $requests = Get-StubRequests
        $requests[0].seed | Should -Not -BeNullOrEmpty
        $requests | Select-Object -Skip 1 | ForEach-Object { $_.seed | Should -BeNullOrEmpty }
        $res.ExitCode | Should -Be 0 -Because ($res.Output)
    }

    It "Riporta le richieste e i token consumati" {
        $res = Invoke-StyleCheck (New-Docs)
        $res.Output | Should -Match 'Giudizio dello stile: 2 richieste, 200 token in ingresso, 20 in uscita'
    }

    Context "In una PR" {

        It "Giudica solo le sezioni cambiate" {
            $root = New-PullRequestRepository { param($d) Edit-Docs $d 'docs/architecture/02-vincoli.md' 'gira su Azure.' 'gira su Azure in Italia.' }
            Invoke-StyleCheck -Root $root -Environment @{ TARGET_BRANCH = 'refs/heads/main' } | Out-Null
            Remove-Item -Recurse -Force $root
            Get-JudgedFiles | Should -Be @('02-vincoli.md')
        }

        It "Non chiama il modello se nessuna sezione è cambiata" {
            $root = New-PullRequestRepository { param($d) $d['README.md'] = 'altro' }
            $res = Invoke-StyleCheck -Root $root -Environment @{ TARGET_BRANCH = 'refs/heads/main' }
            Remove-Item -Recurse -Force $root
            @(Get-StubRequests).Count | Should -Be 0
            $res.ExitCode | Should -Be 0
        }

        It "Giudica tutte le sezioni se cambia la guida" {
            $root = New-PullRequestRepository { param($d) Edit-Docs $d 'docs/STYLE.md' 'si toglie.' 'si toglie sempre.' }
            Invoke-StyleCheck -Root $root -Environment @{ TARGET_BRANCH = 'refs/heads/main' } | Out-Null
            Remove-Item -Recurse -Force $root
            Get-JudgedFiles | Should -Be @('01-introduzione-e-obiettivi.md', '02-vincoli.md')
        }

        It "Giudica tutte le sezioni se cambia un file di riferimento" {
            $root = New-PullRequestRepository -Base { param($d) $d['docs/architecture/model/context.dsl'] = "cliente = person `"Cliente`"`n" } `
                -Change { param($d) $d['docs/architecture/model/context.dsl'] = "cittadino = person `"Cittadino`"`n" }
            Invoke-StyleCheck -Root $root -Environment @{ TARGET_BRANCH = 'refs/heads/main'; STYLE_REFERENCE = 'docs/architecture/model' } | Out-Null
            Remove-Item -Recurse -Force $root
            Get-JudgedFiles | Should -Be @('01-introduzione-e-obiettivi.md', '02-vincoli.md')
        }

        It "Manda i file di riferimento con ogni sezione, come contesto prima della sezione" {
            $root = New-PullRequestRepository -Base { param($d) $d['docs/architecture/model/context.dsl'] = "cliente = person `"Cliente`"`n" } `
                -Change { param($d) Edit-Docs $d 'docs/architecture/02-vincoli.md' 'gira su Azure.' 'gira su Azure in Italia.' }
            Invoke-StyleCheck -Root $root -Environment @{ TARGET_BRANCH = 'refs/heads/main'; STYLE_REFERENCE = 'docs/architecture/model' } | Out-Null
            Remove-Item -Recurse -Force $root
            $message = (Get-UserMessage (Get-StubRequests)[0]) -replace "`r`n", "`n"
            $message | Should -BeLike "*MODELLO DI RIFERIMENTO`n`n=== docs/architecture/model/context.dsl ===`ncliente = person `"Cliente`"`n`nSEZIONE DA GIUDICARE (02-vincoli.md)*"
        }

        It "Non manda i file di riferimento con una decisione" {
            $root = New-PullRequestRepository -Base { param($d) $d['docs/architecture/model/context.dsl'] = "cliente = person `"Cliente`"`n" } `
                -Change { param($d) $d['docs/decisions/0002-nuova.md'] = $NewDecision }
            Invoke-StyleCheck -Root $root -Environment @{ TARGET_BRANCH = 'refs/heads/main'; STYLE_REFERENCE = 'docs/architecture/model' } | Out-Null
            Remove-Item -Recurse -Force $root
            Get-UserMessage (Get-StubRequests)[0] | Should -Not -Match 'MODELLO DI RIFERIMENTO'
        }

        It "Giudica una decisione nuova" {
            $root = New-PullRequestRepository { param($d) $d['docs/decisions/0002-nuova.md'] = $NewDecision }
            Invoke-StyleCheck -Root $root -Environment @{ TARGET_BRANCH = 'refs/heads/main' } | Out-Null
            Remove-Item -Recurse -Force $root
            Get-JudgedFiles | Should -Be @('0002-nuova.md')
        }

        It "Giudica le righe cambiate di una decisione esistente" {
            Set-StubRules @(
                @{ match = 'Le copie restano'; rule = $Filler; everywhere = $true }
                @{ match = 'Inoltre'; rule = $Filler; everywhere = $true })
            $root = New-PullRequestRepository -Base { param($d) $d['docs/decisions/0001-esistente.md'] = $ExistingDecision } `
                -Change { param($d) Edit-Docs $d 'docs/decisions/0001-esistente.md' 'Le copie restano in Italia.' "Le copie restano in Italia.`n`nInoltre si cifrano." }
            $res = Invoke-StyleCheck -Root $root -Environment @{ TARGET_BRANCH = 'refs/heads/main' }
            Remove-Item -Recurse -Force $root
            $issues = Get-Issues $res.Output
            $issues | Where-Object { $_ -like '*«Inoltre»*' } | Should -Not -BeNullOrEmpty -Because ($res.Output)
            $issues | Where-Object { $_ -like '*«Le copie restano»*' } | Should -BeNullOrEmpty
        }

        It "Non giudica le decisioni esistenti se cambia la guida" {
            $root = New-PullRequestRepository -Base { param($d) $d['docs/decisions/0001-esistente.md'] = $ExistingDecision } `
                -Change { param($d) Edit-Docs $d 'docs/STYLE.md' 'si toglie.' 'si toglie sempre.' }
            Invoke-StyleCheck -Root $root -Environment @{ TARGET_BRANCH = 'refs/heads/main' } | Out-Null
            Remove-Item -Recurse -Force $root
            Get-JudgedFiles | Should -Be @('01-introduzione-e-obiettivi.md', '02-vincoli.md')
        }

        It "Manda a una decisione le regole comuni e quelle delle decisioni, a una sezione le comuni e quelle delle sezioni" {
            $root = New-PullRequestRepository -Base { param($d) $d['docs/STYLE.md'] = $PartedGuide } -Change { param($d) $d['docs/decisions/0002-nuova.md'] = $NewDecision; Edit-Docs $d 'docs/architecture/02-vincoli.md' 'gira su Azure.' 'gira su Azure in Italia.' }
            Invoke-StyleCheck -Root $root -Environment @{ TARGET_BRANCH = 'refs/heads/main' } | Out-Null
            Remove-Item -Recurse -Force $root
            $requests = @(Get-StubRequests)
            $decision = $requests | Where-Object { (Get-UserMessage $_) -like '*DECISIONE DA GIUDICARE (0002-nuova.md)*' }
            $section = $requests | Where-Object { (Get-UserMessage $_) -like '*SEZIONE DA GIUDICARE (02-vincoli.md)*' }
            @($decision.response_format.json_schema.schema.properties.violations.items.properties.rule.enum) | Should -Be @($Filler, $DecisionRule)
            @($section.response_format.json_schema.schema.properties.violations.items.properties.rule.enum) | Should -Be @($Filler, $SectionRule)
            $decisionGuide = ($decision.messages | Where-Object role -EQ 'system').content
            $sectionGuide = ($section.messages | Where-Object role -EQ 'system').content
            $decisionGuide | Should -Not -BeLike "*$SectionRule*"
            $decisionGuide | Should -Not -BeLike '*Un titolo dentro un esempio delle sezioni*'
            $sectionGuide | Should -Not -BeLike "*$DecisionRule*"
        }

        It "Non rigiudica le sezioni se la guida cambia solo nelle regole delle decisioni o nell'ordine delle regole" {
            $root = New-PullRequestRepository -Base { param($d) $d['docs/STYLE.md'] = $PartedGuide } -Change {
                param($d)
                $d['docs/STYLE.md'] = $PartedGuide.Replace('senza sigle.', 'senza sigle né abbreviazioni.').Replace("## Regole delle sezioni`n", "## Regole delle sezioni`n`nLe regole che valgono solo per le sezioni.`n")
            }
            Invoke-StyleCheck -Root $root -Environment @{ TARGET_BRANCH = 'refs/heads/main' } | Out-Null
            Remove-Item -Recurse -Force $root
            @(Get-StubRequests).Count | Should -Be 0
        }

        It "Rigiudica tutte le sezioni se cambia una regola delle sezioni" {
            $root = New-PullRequestRepository -Base { param($d) $d['docs/STYLE.md'] = $PartedGuide } -Change { param($d) $d['docs/STYLE.md'] = $PartedGuide.Replace('nomina i lettori.', 'nomina i lettori e la domanda.') }
            Invoke-StyleCheck -Root $root -Environment @{ TARGET_BRANCH = 'refs/heads/main' } | Out-Null
            Remove-Item -Recurse -Force $root
            Get-JudgedFiles | Should -Be @('01-introduzione-e-obiettivi.md', '02-vincoli.md')
        }

        It "Non manda al modello l'intestazione di una decisione" {
            $root = New-PullRequestRepository { param($d) $d['docs/decisions/0002-nuova.md'] = $NewDecision }
            Invoke-StyleCheck -Root $root -Environment @{ TARGET_BRANCH = 'refs/heads/main' } | Out-Null
            Remove-Item -Recurse -Force $root
            Get-UserMessage (Get-StubRequests)[0] | Should -Not -BeLike '*status: accepted*'
        }

        It "Legge le decisioni dalla cartella dichiarata" {
            $root = New-PullRequestRepository { param($d) $d['adr/0002-nuova.md'] = $NewDecision }
            Invoke-StyleCheck -Root $root -Environment @{ TARGET_BRANCH = 'refs/heads/main'; DECISIONS_DIRECTORY = 'adr' } | Out-Null
            Remove-Item -Recurse -Force $root
            Get-JudgedFiles | Should -Be @('0002-nuova.md')
        }
    }

    It "Fuori da una PR non giudica le decisioni" {
        $docs = New-Docs
        $docs['docs/decisions/0001-esistente.md'] = $ExistingDecision
        Invoke-StyleCheck $docs | Out-Null
        Get-JudgedFiles | Should -Be @('01-introduzione-e-obiettivi.md', '02-vincoli.md')
    }
}

Describe "Funzionalità: il giudizio dello stile pubblica un file alla volta" {

    Context "Scenario: il job si interrompe a metà documento" {
        BeforeAll {
            Reset-Stub
            Set-StubRules @(
                @{ match = 'È importante sottolineare che la piattaforma'; rule = $Filler; replacement = 'La piattaforma' }
                @{ match = 'È importante sottolineare che i dati'; rule = $Filler; replacement = 'I dati' })
            [IO.File]::WriteAllText((Join-Path $StubState 'hang-on'), 'SEZIONE DA GIUDICARE (02-vincoli.md)')
            $repository = New-OriginRepository {
                param($d)
                Edit-Docs $d 'docs/architecture/01-introduzione-e-obiettivi.md' 'La piattaforma aiuta' 'È importante sottolineare che la piattaforma aiuta'
                Edit-Docs $d 'docs/architecture/02-vincoli.md' 'gira su Azure.' "gira su Azure.`n`nÈ importante sottolineare che i dati restano in Italia."
            }
            $side = "style-judge/$($repository.Feature)"
            Invoke-InterruptedStyleCheck $repository $FixEnvironment $side
        }

        AfterAll { Remove-Repository $repository }

        It "Allora il ramo della PR non cambia, perché un push avvierebbe una nuova build" {
            Get-FeatureTip $repository | Should -Be $repository.Feature
        }

        It "E il ramo di appoggio ha il commit della prima sezione con le sue correzioni" {
            Invoke-Git -C $repository.Bare log -1 --format=%B $side | Should -Contain 'Style-Judge-Done: docs/architecture/01-introduzione-e-obiettivi.md'
            Invoke-Git -C $repository.Bare rev-parse "$side^" | Should -Be $repository.Feature
            (Invoke-Git -C $repository.Bare show "${side}:docs/architecture/01-introduzione-e-obiettivi.md") -join "`n" | Should -Not -BeLike '*sottolineare*'
        }

        Context "Scenario: la build dopo riprende il lavoro interrotto" {
            BeforeAll {
                Update-BuildToFeature $repository
                Reset-Stub
                $resumed = Invoke-StyleCheck -Root $repository.Root -Mode 'enforce' -Environment $FixEnvironment
            }

            It "Allora il modello non riceve richieste" {
                @(Get-StubRequests).Count | Should -Be 0
            }

            It "E il ramo della PR riceve i commit del ramo di appoggio, che si cancella" {
                Invoke-Git -C $repository.Bare log -1 --format=%B feature | Should -Contain 'Style-Judge-Done: docs/architecture/01-introduzione-e-obiettivi.md'
                Invoke-Git -C $repository.Bare rev-parse 'feature^' | Should -Be $repository.Feature
                git -C $repository.Bare branch --list $side | Should -BeNullOrEmpty
            }

            It "E la verifica fallisce dicendo che riparte dal commit ripreso" {
                $resumed.ExitCode | Should -Be 1
                Get-Issues $resumed.Output | Where-Object { $_ -like 'giudizio dello stile: giudizio ripreso*' } | Should -Not -BeNullOrEmpty -Because ($resumed.Output)
            }

            Context "Scenario: la build avviata dal commit ripreso giudica il resto" {
                BeforeAll {
                    Update-BuildToFeature $repository
                    Reset-Stub
                    Set-StubRules @(@{ match = 'È importante sottolineare che i dati'; rule = $Filler; replacement = 'I dati' })
                    $rest = Invoke-StyleCheck -Root $repository.Root -Mode 'enforce' -Environment $FixEnvironment
                }

                It "Allora il modello giudica solo la seconda sezione" {
                    Get-JudgedFiles | Select-Object -Unique | Should -Be @('02-vincoli.md')
                }

                It "E la verifica passa con le correzioni di entrambe le sezioni sul ramo della PR" {
                    $rest.ExitCode | Should -Be 0 -Because ($rest.Output)
                    Get-FeatureFile $repository 'docs/architecture/02-vincoli.md' | Should -BeLike '*I dati restano in Italia.*'
                    Invoke-Git -C $repository.Bare rev-parse 'feature~2' | Should -Be $repository.Feature
                }
            }
        }
    }

    Context "Scenario: il giudizio si interrompe a metà documento" {
        BeforeAll {
            Reset-Stub
            Set-StubRules @(
                @{ match = 'È importante sottolineare che la piattaforma'; rule = $Filler; replacement = 'La piattaforma' }
                @{ match = 'È importante sottolineare che i dati'; rule = $Filler; replacement = 'I dati' })
            [IO.File]::WriteAllText((Join-Path $StubState 'fail-on'), 'SEZIONE DA GIUDICARE (02-vincoli.md)')
            $repository = New-OriginRepository {
                param($d)
                Edit-Docs $d 'docs/architecture/01-introduzione-e-obiettivi.md' 'La piattaforma aiuta' 'È importante sottolineare che la piattaforma aiuta'
                Edit-Docs $d 'docs/architecture/02-vincoli.md' 'gira su Azure.' "gira su Azure.`n`nÈ importante sottolineare che i dati restano in Italia."
            }
            $res = Invoke-StyleCheck -Root $repository.Root -Mode 'enforce' -Environment $FixEnvironment
        }

        AfterAll { Remove-Repository $repository }

        It "Dato il modello che non risponde sulla seconda sezione" {
            $res.ExitCode | Should -Be 1
            Get-Issues $res.Output | Where-Object { $_ -match '^giudizio dello stile: verifica non eseguita \(02-vincoli\.md: ' } | Should -Not -BeNullOrEmpty -Because ($res.Output)
        }

        It "Allora il ramo della PR ha già le correzioni della prima sezione, nel suo commit" {
            Get-FeatureFile $repository 'docs/architecture/01-introduzione-e-obiettivi.md' | Should -Not -BeLike '*sottolineare*' -Because ($res.Output)
            Invoke-Git -C $repository.Bare log -1 --format=%B feature | Should -Contain 'Style-Judge-Done: docs/architecture/01-introduzione-e-obiettivi.md'
            Invoke-Git -C $repository.Bare rev-parse 'feature^' | Should -Be $repository.Feature
        }

        It "E la seconda sezione resta come nella PR" {
            Get-FeatureFile $repository 'docs/architecture/02-vincoli.md' | Should -BeLike '*sottolineare che i dati*'
        }

        Context "Scenario: il giudizio dopo riparte dalle sezioni non pubblicate" {
            BeforeAll {
                Update-BuildToFeature $repository
                Reset-Stub
                Set-StubRules @(@{ match = 'È importante sottolineare che i dati'; rule = $Filler; replacement = 'I dati' })
                $again = Invoke-StyleCheck -Root $repository.Root -Mode 'enforce' -Environment $FixEnvironment
            }

            It "Allora il modello giudica solo la seconda sezione" {
                Get-JudgedFiles | Select-Object -Unique | Should -Be @('02-vincoli.md')
            }

            It "E il ramo della PR riceve un commit per la seconda sezione" {
                Get-FeatureFile $repository 'docs/architecture/02-vincoli.md' | Should -BeLike '*I dati restano in Italia.*' -Because ($again.Output)
                Invoke-Git -C $repository.Bare log -1 --format=%B feature | Should -Contain 'Style-Judge-Done: docs/architecture/02-vincoli.md'
                Invoke-Git -C $repository.Bare rev-parse 'feature~2' | Should -Be $repository.Feature
            }

            It "E la verifica passa" {
                $again.ExitCode | Should -Be 0 -Because ($again.Output)
            }
        }
    }

    Context "Scenario: violazioni entro la soglia in più sezioni" {
        BeforeAll {
            Reset-Stub
            Set-StubRules @(
                @{ match = 'gira su Azure in Italia'; rule = $Filler; find = 'testo assente'; replacement = 'gira in Italia' }
                @{ match = 'aiuta il utente'; rule = $Filler; find = 'testo assente'; replacement = "aiuta l'utente" })
            $repository = New-OriginRepository {
                param($d)
                Edit-Docs $d 'docs/architecture/01-introduzione-e-obiettivi.md' 'La piattaforma aiuta' 'Oggi la piattaforma aiuta'
                Edit-Docs $d 'docs/architecture/02-vincoli.md' 'gira su Azure.' 'gira su Azure in Italia.'
            }
            $res = Invoke-StyleCheck -Root $repository.Root -Mode 'enforce' -Environment (Get-FixEnvironment @{ STYLE_MAX_FINDINGS = '2' })
        }

        AfterAll { Remove-Repository $repository }

        It "Allora ogni sezione ha il suo commit con l'unità in sospeso, e un commit finale chiude il giudizio" {
            $res.ExitCode | Should -Be 0 -Because ($res.Output)
            Invoke-Git -C $repository.Bare log -1 --format=%B feature | Should -Contain 'Style-Judge: clean'
            Invoke-Git -C $repository.Bare log -1 --format=%B 'feature~1' | Should -Contain 'Style-Judge-Done: docs/architecture/02-vincoli.md'
            Invoke-Git -C $repository.Bare log -1 --format=%B 'feature~2' | Should -Contain 'Style-Judge-Done: docs/architecture/01-introduzione-e-obiettivi.md'
            Invoke-Git -C $repository.Bare rev-parse 'feature~3' | Should -Be $repository.Feature
        }
    }
}

Describe "Test-DocumentationStyle — correzioni in una decisione nuova" {

    BeforeAll {
        Reset-Stub
        Set-StubRules @(@{ match = 'È importante sottolineare che le copie'; rule = $Filler; replacement = 'Le copie' })
        $repository = New-OriginRepository { param($d) $d['docs/decisions/0002-nuova.md'] = $NewDecision.Replace('Le copie restano', 'È importante sottolineare che le copie restano') }
        $res = Invoke-StyleCheck -Root $repository.Root -Mode 'enforce' -Environment $FixEnvironment
    }

    AfterAll { Remove-Repository $repository }

    It "Allora il ramo della PR riceve la decisione corretta con il segno del file giudicato" {
        Get-FeatureFile $repository 'docs/decisions/0002-nuova.md' | Should -BeLike '*Le copie restano in Italia.*' -Because ($res.Output)
        Get-FeatureFile $repository 'docs/decisions/0002-nuova.md' | Should -Not -BeLike '*È importante*'
        Invoke-Git -C $repository.Bare log -1 --format=%B feature | Should -Contain 'Style-Judge-Done: docs/decisions/0002-nuova.md'
    }

    It "E la verifica passa" {
        $res.ExitCode | Should -Be 0 -Because ($res.Output)
    }
}

Describe "Test-DocumentationStyle — correzioni" {

    BeforeEach { Reset-Stub }

    It "Aggiunge al glossario la voce proposta, una volta sola" {
        $entry = '**Italia**: il paese in cui restano i dati.'
        Set-StubRules @(
            @{ match = 'restano in Italia'; rule = $Filler; glossaryInsert = $entry; until = '**Italia**' }
            @{ match = 'I dati'; rule = $SelfReference; glossaryInsert = $entry; until = '**Italia**' })
        $repository = New-OriginRepository { param($d) Edit-Docs $d 'docs/architecture/02-vincoli.md' 'gira su Azure.' "gira su Azure.`n`nI dati restano in Italia." }
        $res = Invoke-StyleCheck -Root $repository.Root -Mode 'enforce' -Environment $FixEnvironment
        $glossary = Get-FeatureFile $repository 'docs/architecture/03-glossario.md'
        Remove-Repository $repository
        $res.ExitCode | Should -Be 0 -Because ($res.Output)
        $glossary | Should -Be "# Glossario`n`n$entry`n`n**Azure**: il cloud di Microsoft."
    }

    It "Non pubblica se i controlli oggettivi falliscono sul testo corretto" {
        Set-StubRules @(@{ match = 'È importante sottolineare che i dati'; rule = $Filler; replacement = 'I dati' })
        $repository = New-OriginRepository { param($d) Edit-Docs $d 'docs/architecture/02-vincoli.md' 'gira su Azure.' "gira su Azure.`n`nÈ importante sottolineare che i dati restano in Italia." }
        $res = Invoke-StyleCheck -Root $repository.Root -Mode 'enforce' -Environment (Get-FixEnvironment @{ READABILITY_GULPEASE = '100' })
        $tip = Get-FeatureTip $repository
        Remove-Repository $repository
        $res.ExitCode | Should -Be 1
        Get-Issues $res.Output | Where-Object { $_ -like 'giudizio dello stile: correzioni non pubblicate (i controlli oggettivi*' } | Should -Not -BeNullOrEmpty -Because ($res.Output)
        $tip | Should -Be $repository.Feature
    }

    It "Fuori da una PR non corregge e verifica soltanto" {
        Set-StubRules @(@{ match = 'gira su Azure'; rule = $Filler; replacement = 'gira' })
        $root = Join-Path ([IO.Path]::GetTempPath()) "pester-style-$(New-Guid)"
        Write-Docs (New-Docs) $root
        $res = Invoke-StyleCheck -Root $root -Mode 'enforce' -Environment @{ STYLE_FIX = 'true' }
        $vincoli = [IO.File]::ReadAllText((Join-Path $root 'docs/architecture/02-vincoli.md'))
        Remove-Item -Recurse -Force $root
        $res.ExitCode | Should -Be 1
        $vincoli | Should -BeLike '*gira su Azure.*'
        @(Get-StubRequests).Count | Should -Be 2
    }

    It "Riavvolge al margine il paragrafo corretto, senza aprire un elenco a inizio riga" {
        $long = ('parola ' * 15).Trim()
        Set-StubRules @(@{ match = 'Breve.'; rule = $Filler; replacement = "Lungo $long 1. $long." })
        $repository = New-OriginRepository { param($d) Edit-Docs $d 'docs/architecture/02-vincoli.md' 'La piattaforma gira su Azure.' 'Breve.' }
        $res = Invoke-StyleCheck -Root $repository.Root -Mode 'enforce' -Environment (Get-FixEnvironment @{ READABILITY_MAX_WORDS = '' })
        $lines = @((Get-FeatureFile $repository 'docs/architecture/02-vincoli.md') -split "`n")
        Remove-Repository $repository
        $res.ExitCode | Should -Be 0 -Because ($res.Output)
        $lines.Count | Should -Be 4
        $lines[2] | Should -Be "Lungo $long 1."
        $lines[3] | Should -Be "$long."
    }
}

# Una regola sulle sigle chiede due modifiche in due unita': la spiegazione nell'unita' e la voce del glossario.
Describe "Funzionalità: La correzione dello stile porta insieme tutte le modifiche di una violazione" {

    BeforeAll {
        $script:SlaEntry = '**SLA**: l''accordo sul livello del servizio.'
        $script:SlaExplained = 'lo SLA (accordo sul livello del servizio)'
        $script:WithSla = { param($d) Edit-Docs $d 'docs/architecture/02-vincoli.md' 'gira su Azure.' "gira su Azure.`n`nIl servizio rispetta lo SLA concordato." }
    }

    Context "Scenario: il modello propone in una risposta la spiegazione nell'unità e la voce del glossario" {
        BeforeAll {
            Reset-Stub
            Set-StubRules @(@{ match = 'SLA'; find = 'lo SLA'; rule = $Filler; replacement = $SlaExplained; glossaryInsert = $SlaEntry; until = '**SLA**' })
            $repository = New-OriginRepository $WithSla
            $res = Invoke-StyleCheck -Root $repository.Root -Mode 'enforce' -Environment $FixEnvironment
            $vincoli = Get-FeatureFile $repository 'docs/architecture/02-vincoli.md'
            $glossary = Get-FeatureFile $repository 'docs/architecture/03-glossario.md'
        }

        AfterAll { Remove-Repository $repository }

        It "Allora l'unità resta con la spiegazione" {
            $vincoli | Should -BeLike "*Il servizio rispetta $SlaExplained concordato.*" -Because ($res.Output)
        }

        It "E il glossario resta con la voce" {
            $glossary | Should -Be "# Glossario`n`n$SlaEntry`n`n**Azure**: il cloud di Microsoft." -Because ($res.Output)
        }

        It "E la verifica passa" {
            $res.ExitCode | Should -Be 0 -Because ($res.Output)
        }
    }

    Context "Scenario: un'altra violazione della stessa regola nella stessa unità non annulla la voce del glossario" {
        BeforeAll {
            Reset-Stub
            Set-StubRules @(
                @{ match = 'SLA'; rule = $Filler; glossaryInsert = $SlaEntry; until = '**SLA**' }
                @{ match = 'l''RPO'; rule = $Filler })
            $repository = New-OriginRepository { param($d) Edit-Docs $d 'docs/architecture/02-vincoli.md' 'gira su Azure.' "gira su Azure.`n`nIl servizio rispetta lo SLA e l'RPO concordati." }
            $res = Invoke-StyleCheck -Root $repository.Root -Mode 'enforce' -Environment $FixEnvironment
            $glossary = Get-FeatureFile $repository 'docs/architecture/03-glossario.md'
        }

        AfterAll { Remove-Repository $repository }

        It "Allora il glossario resta con la voce aggiunta nel primo giro" {
            $glossary | Should -Be "# Glossario`n`n$SlaEntry`n`n**Azure**: il cloud di Microsoft." -Because ($res.Output)
        }

        It "E resta soltanto il rilievo che il modello non corregge" {
            $issues = @(Get-Issues $res.Output)
            $issues | Where-Object { $_ -like "*«l'RPO»*" } | Should -Not -BeNullOrEmpty -Because ($res.Output)
            $issues | Where-Object { $_ -like '*«SLA»*' } | Should -BeNullOrEmpty
        }
    }

    Context "Scenario: una modifica non valida scarta tutta la violazione" {
        BeforeAll {
            Reset-Stub
            Set-StubRules @(@{ match = 'SLA'; find = 'testo assente'; rule = $Filler; replacement = $SlaExplained; glossaryInsert = $SlaEntry })
            $repository = New-OriginRepository $WithSla
            $res = Invoke-StyleCheck -Root $repository.Root -Mode 'enforce' -Environment (Get-FixEnvironment @{ STYLE_MAX_ROUNDS = '2' })
            $vincoli = Get-FeatureFile $repository 'docs/architecture/02-vincoli.md'
            $glossary = Get-FeatureFile $repository 'docs/architecture/03-glossario.md'
        }

        AfterAll { Remove-Repository $repository }

        It "Allora il glossario non riceve la voce" {
            $glossary | Should -Be "# Glossario`n`n**Azure**: il cloud di Microsoft." -Because ($res.Output)
        }

        It "E l'unità resta com'era" {
            $vincoli | Should -BeLike '*Il servizio rispetta lo SLA concordato.*'
        }

        It "E il rilievo riporta il motivo della modifica scartata" {
            Get-Issues $res.Output | Where-Object { $_ -like "*«SLA»*correzione scartata: ${Filler}: il tratto da correggere non compare una volta sola nell'unità*" } | Should -Not -BeNullOrEmpty -Because ($res.Output)
        }
    }

    Context "Scenario: una correzione che non toglie la violazione si annulla tutta, glossario compreso" {
        BeforeAll {
            Reset-Stub
            Set-StubRules @(@{ match = 'SLA'; find = 'lo SLA'; rule = $Filler; replacement = $SlaExplained; glossaryInsert = $SlaEntry })
            $repository = New-OriginRepository $WithSla
            $res = Invoke-StyleCheck -Root $repository.Root -Mode 'enforce' -Environment (Get-FixEnvironment @{ STYLE_MAX_ROUNDS = '2' })
            $vincoli = Get-FeatureFile $repository 'docs/architecture/02-vincoli.md'
            $glossary = Get-FeatureFile $repository 'docs/architecture/03-glossario.md'
        }

        AfterAll { Remove-Repository $repository }

        It "Allora l'unità torna com'era" {
            $vincoli | Should -BeLike '*Il servizio rispetta lo SLA concordato.*' -Because ($res.Output)
        }

        It "E la voce del glossario si toglie" {
            $glossary | Should -Be "# Glossario`n`n**Azure**: il cloud di Microsoft." -Because ($res.Output)
        }

        It "E il motivo nomina le modifiche annullate" {
            Get-Issues $res.Output | Where-Object { $_ -like "*la correzione non toglie la violazione (annullate insieme: sostituzione nell'unità, voce del glossario)*" } | Should -Not -BeNullOrEmpty -Because ($res.Output)
        }
    }

    Context "Scenario: due violazioni aggiungono la stessa voce del glossario" {
        BeforeAll {
            Reset-Stub
            Set-StubRules @(
                @{ match = 'lo SLA'; rule = $Filler; replacement = $SlaExplained; glossaryInsert = $SlaEntry; until = '**SLA**' }
                @{ match = 'concordato'; rule = $SelfReference; replacement = 'stabilito'; glossaryInsert = $SlaEntry; until = '**SLA**' })
            $repository = New-OriginRepository $WithSla
            $res = Invoke-StyleCheck -Root $repository.Root -Mode 'enforce' -Environment $FixEnvironment
            $vincoli = Get-FeatureFile $repository 'docs/architecture/02-vincoli.md'
            $glossary = Get-FeatureFile $repository 'docs/architecture/03-glossario.md'
        }

        AfterAll { Remove-Repository $repository }

        It "Allora la voce entra una volta sola" {
            $glossary | Should -Be "# Glossario`n`n$SlaEntry`n`n**Azure**: il cloud di Microsoft." -Because ($res.Output)
        }

        It "E le modifiche nell'unità di entrambe le violazioni restano" {
            $vincoli | Should -BeLike "*Il servizio rispetta $SlaExplained stabilito.*" -Because ($res.Output)
        }
    }
}

Describe "Test-DocumentationStyle — configurazione e modalità" {

    BeforeEach { Reset-Stub }

    It "Manda al modello la guida indicata dal parametro" {
        $docs = New-Docs
        $docs['docs/guide/scrittura.md'] = "# Altra guida`n`n### Niente sigle`n"
        Invoke-StyleCheck $docs -Environment @{ STYLE_GUIDE = 'docs/guide/scrittura.md' } | Out-Null
        (Get-StubRequests)[0].messages[0].content | Should -BeLike '*### Niente sigle*'
    }

    It "Senza la guida fallisce nominando il file" {
        $docs = New-Docs
        $docs['docs/STYLE.md'] = $null
        $res = Invoke-StyleCheck $docs
        Get-Issues $res.Output | Where-Object { $_ -match '^giudizio dello stile: guida mancante \(.*STYLE\.md\)' } | Should -Not -BeNullOrEmpty -Because ($res.Output)
    }

    It "Con una guida senza regole fallisce nominando il file" {
        $docs = New-Docs
        $docs['docs/STYLE.md'] = "# Guida`n`nScrivi bene.`n"
        $res = Invoke-StyleCheck $docs
        Get-Issues $res.Output | Where-Object { $_ -match '^giudizio dello stile: guida senza regole \(.*STYLE\.md\)' } | Should -Not -BeNullOrEmpty -Because ($res.Output)
        @(Get-StubRequests).Count | Should -Be 0
    }

    It "Senza endpoint fallisce senza chiamare il modello" {
        $res = Invoke-StyleCheck (New-Docs) -Environment @{ STYLE_JUDGE_ENDPOINT = '' }
        Get-Issues $res.Output | Where-Object { $_ -match '^giudizio dello stile: verifica non eseguita \(endpoint o modello non configurati\)' } | Should -Not -BeNullOrEmpty
        @(Get-StubRequests).Count | Should -Be 0
    }

    It "In modalità warn segnala come warning e non blocca" {
        Set-StubRules @(@{ match = 'gira su Azure'; rule = 'Niente riempitivi' })
        $res = Invoke-StyleCheck (New-Docs) 'warn'
        $res.ExitCode | Should -Be 0
        Get-Issues $res.Output 'warning' | Should -Not -BeNullOrEmpty
        $res.Output | Should -Match 'task\.complete result=SucceededWithIssues'
    }

    It "In modalità off non chiama il modello" {
        $res = Invoke-StyleCheck (New-Docs) 'off'
        $res.ExitCode | Should -Be 0
        @(Get-StubRequests).Count | Should -Be 0
    }
}

Describe "Funzionalità: Giudizio delle decisioni architetturali" {

    BeforeEach { Reset-Stub }

    It "Scenario: decisione nuova che viola una regola delle decisioni: la verifica nomina la decisione e la regola" {
        Set-StubRules @(@{ match = 'Copie cifrate'; rule = $DecisionRule })
        $root = New-PullRequestRepository -Base { param($d) $d['docs/STYLE.md'] = $PartedGuide } -Change { param($d) $d['docs/decisions/0002-nuova.md'] = $NewDecision }
        $res = Invoke-StyleCheck -Root $root -Mode 'enforce' -Environment @{ TARGET_BRANCH = 'refs/heads/main' }
        Remove-Item -Recurse -Force $root
        $res.ExitCode | Should -Be 1
        Get-Issues $res.Output | Where-Object { $_.StartsWith("0002-nuova: $DecisionRule («Copie cifrate»") } | Should -Not -BeNullOrEmpty -Because ($res.Output)
    }

    It "Scenario: una regola delle sezioni non vale per le decisioni" {
        Set-StubRules @(@{ match = 'Servono copie'; rule = $SectionRule; everywhere = $true })
        $root = New-PullRequestRepository -Base { param($d) $d['docs/STYLE.md'] = $PartedGuide } -Change { param($d) $d['docs/decisions/0002-nuova.md'] = $NewDecision }
        $res = Invoke-StyleCheck -Root $root -Mode 'enforce' -Environment @{ TARGET_BRANCH = 'refs/heads/main' }
        Remove-Item -Recurse -Force $root
        $res.ExitCode | Should -Be 0 -Because ($res.Output)
    }

    It "Scenario: le decisioni chiuse non si giudicano" {
        $root = New-PullRequestRepository { param($d) $d['docs/decisions/0002-nuova.md'] = $NewDecision.Replace('status: accepted', 'status: rejected') }
        Invoke-StyleCheck -Root $root -Environment @{ TARGET_BRANCH = 'refs/heads/main' } | Out-Null
        Remove-Item -Recurse -Force $root
        @(Get-StubRequests).Count | Should -Be 0
    }

    Context "Scenario: la correzione non crea versioni" {
        BeforeAll {
            Reset-Stub
            Set-StubRules @(@{ match = 'È importante sottolineare che servono'; rule = $Filler; replacement = 'Servono' })
            $versioned = $ExistingDecision.Replace('status: accepted', "status: accepted`nversion: 2").Replace('Le copie restano in Italia.', "Le copie restano in Italia.`n`n## Versioni`n`n- 2: il contesto comprende i backup.")
            $versioned = $versioned.Replace('Servono copie dei dati.', 'È importante sottolineare che servono copie dei dati e dei backup.')
            $repository = New-OriginRepository -Base { param($d) $d['docs/decisions/0001-esistente.md'] = $ExistingDecision } -Change { param($d) $d['docs/decisions/0001-esistente.md'] = $versioned }
            $res = Invoke-StyleCheck -Root $repository.Root -Mode 'enforce' -Environment $FixEnvironment
            $decision = Get-FeatureFile $repository 'docs/decisions/0001-esistente.md'
            $judged = Get-JudgedFiles | Select-Object -Unique
        }

        AfterAll { Remove-Repository $repository }

        It "Dato la decisione accettata portata dalla PR alla versione 2 con un riempitivo nel paragrafo cambiato" {
            $judged | Should -Be @('0001-esistente.md')
        }

        It "Allora il paragrafo si corregge" {
            $decision | Should -BeLike '*Servono copie dei dati e dei backup.*' -Because ($res.Output)
            $decision | Should -Not -BeLike '*È importante*'
        }

        It "E la decisione resta alla versione 2" {
            $decision | Should -BeLike "*version: 2`n*"
        }

        It "E la verifica del corpus passa" {
            $res.ExitCode | Should -Be 0 -Because ($res.Output)
        }
    }

    Context "Scenario: il titolo di una decisione nuova si corregge con il suo indice" {
        BeforeAll {
            Reset-Stub
            Set-StubRules @(@{ match = 'Copie cifrate C4'; rule = $DecisionRule; replacement = 'Copie cifrate in Italia' })
            $repository = New-OriginRepository -Base { param($d) $d['docs/STYLE.md'] = $PartedGuide } -Change {
                param($d)
                $d['docs/decisions/0002-nuova.md'] = $NewDecision.Replace('# Copie cifrate', '# Copie cifrate C4')
                Edit-Docs $d 'docs/architecture/02-vincoli.md' 'gira su Azure.' "gira su Azure.`n`n| Decisione | Titolo |`n|---|---|`n| [0002](../decisions/0002-nuova.md) | Copie cifrate C4 |"
            }
            $res = Invoke-StyleCheck -Root $repository.Root -Mode 'enforce' -Environment $FixEnvironment
        }

        AfterAll { Remove-Repository $repository }

        It "Allora il titolo si corregge" {
            Get-FeatureFile $repository 'docs/decisions/0002-nuova.md' | Should -BeLike "*# Copie cifrate in Italia`n*" -Because ($res.Output)
        }

        It "E la riga dell'indice riporta il titolo corretto" {
            Get-FeatureFile $repository 'docs/architecture/02-vincoli.md' | Should -BeLike '*| `[0002`](../decisions/0002-nuova.md) | Copie cifrate in Italia |*'
        }

        It "E i controlli oggettivi passano" {
            $res.ExitCode | Should -Be 0 -Because ($res.Output)
        }

        It "E il commit della decisione conta come giudicato anche l'indice" {
            $message = Invoke-Git -C $repository.Bare log -1 --format=%B feature
            $message | Should -Contain 'Style-Judge-Done: docs/decisions/0002-nuova.md'
            $message | Should -Contain 'Style-Judge-Done: docs/architecture/02-vincoli.md'
        }
    }
}

Describe "Funzionalità: Verifica della documentazione architetturale — titoli e correzioni verificate" {

    BeforeEach { Reset-Stub }

    Context "Scenario: un titolo libero si corregge con i suoi rimandi" {
        BeforeAll {
            Reset-Stub
            Set-StubRules @(@{ match = 'Regione C4'; rule = $Filler; replacement = 'Regione' })
            $repository = New-OriginRepository {
                param($d)
                Edit-Docs $d 'docs/architecture/02-vincoli.md' 'gira su Azure.' "gira su Azure.`n`n## Regione C4`n`nI dati restano in Italia."
                Edit-Docs $d 'docs/architecture/01-introduzione-e-obiettivi.md' 'La piattaforma aiuta' 'La piattaforma, ospitata nella [regione scelta](02-vincoli.md#regione-c4), aiuta'
            }
            $res = Invoke-StyleCheck -Root $repository.Root -Mode 'enforce' -Environment $FixEnvironment
        }

        AfterAll { Remove-Repository $repository }

        It "Allora il titolo e il rimando si correggono insieme" {
            Get-FeatureFile $repository 'docs/architecture/02-vincoli.md' | Should -BeLike "*## Regione`n*" -Because ($res.Output)
            Get-FeatureFile $repository 'docs/architecture/01-introduzione-e-obiettivi.md' | Should -BeLike '*(02-vincoli.md#regione)*'
        }

        It "E i controlli oggettivi passano" {
            $res.ExitCode | Should -Be 0 -Because ($res.Output)
        }
    }

    Context "Scenario: una correzione che non toglie la violazione si annulla" {
        BeforeAll {
            Reset-Stub
            Set-StubRules @(@{ match = 'Regione C4'; rule = $Filler; insert = 'La regione è quella di Milano.' })
            $repository = New-OriginRepository { param($d) Edit-Docs $d 'docs/architecture/02-vincoli.md' 'gira su Azure.' "gira su Azure.`n`n## Regione C4`n`nI dati restano in Italia." }
            $res = Invoke-StyleCheck -Root $repository.Root -Mode 'enforce' -Environment $FixEnvironment
        }

        AfterAll { Remove-Repository $repository }

        It "Allora il paragrafo aggiunto si toglie" {
            Get-FeatureFile $repository 'docs/architecture/02-vincoli.md' | Should -Not -BeLike '*Milano*'
        }

        It "E la correzione è scartata con il motivo «non toglie la violazione»" {
            $res.ExitCode | Should -Be 1
            Get-Issues $res.Output | Where-Object { $_.StartsWith("Vincoli: $Filler («Regione C4»") -and $_ -like '*la correzione non toglie la violazione*' } | Should -Not -BeNullOrEmpty -Because ($res.Output)
        }
    }
}

Describe "Funzionalità: Verifica della documentazione architetturale — unità da togliere e violazioni in più punti" {

    Context "Schema dello scenario: un'unità che non deve esserci si toglie — <unità>" -ForEach @(
        @{ unità = 'una riga che ripete la riga precedente'; vecchio = 'gira su Azure.'; nuovo = "gira su Azure.`n`n| Sistema | Ruolo |`n|---|---|`n| Graph | Dati |`n| Graph | Dati ripetuti |"; regola = @{ match = '| Graph | Dati ripetuti |' }; atteso = "La piattaforma gira su Azure.`n`n| Sistema | Ruolo |`n|---|---|`n| Graph | Dati |`n" }
        @{ unità = 'un paragrafo'; vecchio = 'gira su Azure.'; nuovo = "gira su Azure.`n`nQuesto paragrafo non serve."; regola = @{ match = 'Questo paragrafo non serve' }; atteso = "La piattaforma gira su Azure.`n" }
        @{ unità = 'una voce di elenco'; vecchio = 'gira su Azure.'; nuovo = "gira su Azure.`n`n- In Italia.`n- Questa voce non serve."; regola = @{ match = 'Questa voce non serve' }; atteso = "La piattaforma gira su Azure.`n`n- In Italia.`n" }
    ) {
        BeforeAll {
            Reset-Stub
            $regola.rule = $Filler
            $regola.remove = $true
            Set-StubRules @($regola)
            $repository = New-OriginRepository { param($d) Edit-Docs $d 'docs/architecture/02-vincoli.md' $vecchio $nuovo }
            $res = Invoke-StyleCheck -Root $repository.Root -Mode 'enforce' -Environment $FixEnvironment
        }

        AfterAll { Remove-Repository $repository }

        It "Allora l'unità si toglie e il resto del documento resta com'era" {
            Get-FeatureFile $repository 'docs/architecture/02-vincoli.md' | Should -BeExactly "# Vincoli`n`n$($atteso.TrimEnd("`n"))" -Because ($res.Output)
        }

        It "E la verifica passa" {
            $res.ExitCode | Should -Be 0 -Because ($res.Output)
        }
    }

    Context "Schema dello scenario: un'unità che regge il documento non si toglie — <unità>" -ForEach @(
        @{ unità = 'l''intestazione di una tabella'; nuovo = "gira su Azure.`n`n| Sistema | Ruolo |`n|---|---|`n| Graph | Dati |`n| Entra | Accesso |"; match = '| Sistema | Ruolo |'; motivo = 'la correzione toglie l''intestazione della tabella' }
        @{ unità = 'l''unica riga di una tabella'; nuovo = "gira su Azure.`n`n| Sistema | Ruolo |`n|---|---|`n| Graph | Dati |"; match = '| Graph | Dati |'; motivo = 'la correzione toglie l''unica riga della tabella' }
        @{ unità = 'un titolo'; nuovo = "gira su Azure.`n`n## Regione C4`n`nI dati restano in Italia."; match = 'Regione C4'; motivo = 'la correzione toglie un elemento che si corregge solo cambiandone il testo' }
    ) {
        BeforeAll {
            Reset-Stub
            Set-StubRules @(@{ match = $match; rule = $Filler; remove = $true })
            $repository = New-OriginRepository { param($d) Edit-Docs $d 'docs/architecture/02-vincoli.md' 'gira su Azure.' $nuovo }
            $res = Invoke-StyleCheck -Root $repository.Root -Mode 'enforce' -Environment $FixEnvironment
        }

        AfterAll { Remove-Repository $repository }

        It "Allora la correzione è scartata con il motivo" {
            $res.ExitCode | Should -Be 1
            Get-Issues $res.Output | Where-Object { $_ -like "*correzione scartata: ${Filler}: $motivo*" } | Should -Not -BeNullOrEmpty -Because ($res.Output)
        }

        It "E il documento resta com'era" {
            Get-FeatureFile $repository 'docs/architecture/02-vincoli.md' | Should -BeLike "*$($nuovo.Substring(15))*"
        }
    }

    Context "Scenario: il giro dopo trova la stessa regola in un altro punto dell'unità corretta" {
        BeforeAll {
            Reset-Stub
            Set-StubRules @(
                @{ match = 'Lo strato uno legge'; rule = $Filler; replacement = 'Il lettore legge' }
                @{ match = 'Lo strato due scrive'; rule = $Filler; replacement = 'Lo scrittore scrive'; after = 'Il lettore legge' })
            $repository = New-OriginRepository { param($d) Edit-Docs $d 'docs/architecture/02-vincoli.md' 'gira su Azure.' "gira su Azure.`n`nLo strato uno legge. Lo strato due scrive." }
            $res = Invoke-StyleCheck -Root $repository.Root -Mode 'enforce' -Environment $FixEnvironment
        }

        AfterAll { Remove-Repository $repository }

        It "Allora la prima correzione resta e la seconda si aggiunge" {
            Get-FeatureFile $repository 'docs/architecture/02-vincoli.md' | Should -BeLike '*Il lettore legge. Lo scrittore scrive.*' -Because ($res.Output)
        }

        It "E la verifica passa" {
            $res.ExitCode | Should -Be 0 -Because ($res.Output)
        }
    }
}

Describe "Funzionalità: Modello linguistico delle pipeline di documentazione" {

    Context "Schema dello scenario: Un passo di documentazione usa Claude — giudizio dello stile" {
        BeforeAll {
            Reset-Stub
            $probe = New-AzureCliProbe
            $res = Invoke-StyleCheck (New-Docs) 'enforce' @{
                STYLE_JUDGE_PROVIDER = 'anthropic'; STYLE_JUDGE_MODEL = 'claude-sonnet-5-5'; STYLE_JUDGE_TOKEN = ''
                ANTHROPIC_API_KEY = 'chiave-anthropic-di-prova'; PATH = $probe.Path
            }
            $requests = Get-StubRequests
            $routes = Get-StubRoutes
        }
        AfterAll { Remove-AzureCliProbe $probe }

        It "Allora il passo chiede la risposta a Claude Sonnet 5.5 sull'API Anthropic" {
            $res.ExitCode | Should -Be 0 -Because $res.Output
            $requests.Count | Should -Be 2
            $routes | ForEach-Object { $_.path | Should -Be '/v1/messages' }
            $requests | ForEach-Object { $_.model | Should -Be 'claude-sonnet-5-5' }
        }

        It "E la chiamata è addebitata all'account Anthropic dell'organizzazione" {
            $routes.Count | Should -BeGreaterThan 0
            $routes | ForEach-Object {
                $_.apiKey | Should -Be 'chiave-anthropic-di-prova'
                $_.version | Should -Be '2026-10-21'
            }
        }

        It "E il passo non usa il credito Azure" {
            $routes | ForEach-Object { $_.authorization | Should -BeNullOrEmpty }
            Test-Path $probe.Called | Should -BeFalse
        }
    }

    Context "Scenario: lo schema della risposta non cresce con le regole della guida" {
        BeforeAll {
            Reset-Stub
            $rules = 1..30 | ForEach-Object { "### Regola numero $_`n`nUna regola della guida.`n" }
            $docs = New-Docs
            $docs['docs/STYLE.md'] = "# Guida di stile`n`n## Regole`n`n" + ($rules -join "`n")
            $res = Invoke-StyleCheck $docs 'enforce' @{ STYLE_JUDGE_PROVIDER = 'anthropic'; STYLE_JUDGE_MODEL = 'claude-sonnet-5-5'; ANTHROPIC_API_KEY = 'chiave-anthropic-di-prova' }
            $schema = (Get-StubRequests)[0].output_config.format.schema
        }

        It "Dato una guida con trenta regole, allora la richiesta a Claude ha una sola definizione della violazione" {
            $res.ExitCode | Should -Be 0 -Because $res.Output
            ([regex]::Matches(($schema | ConvertTo-Json -Depth 30 -Compress), '"excerpt":')).Count | Should -Be 1
        }

        It "E le trenta regole sono i valori ammessi della voce" {
            @($schema.properties.violations.items.properties.rule.enum) | Should -Be @(1..30 | ForEach-Object { "Regola numero $_" })
        }
    }

    Context "Scenario: Foundry resta un'alternativa" {
        BeforeAll {
            Reset-Stub
            $res = Invoke-StyleCheck (New-Docs) 'enforce' @{ STYLE_JUDGE_PROVIDER = 'foundry'; STYLE_JUDGE_MODEL = 'giudice-foundry' }
            $requests = Get-StubRequests
            $routes = Get-StubRoutes
        }

        It "Allora il passo chiede la risposta al modello Foundry dichiarato dal repository" {
            $res.ExitCode | Should -Be 0 -Because $res.Output
            $requests.Count | Should -Be 2
            $routes | ForEach-Object {
                $_.path | Should -Be '/openai/v1/chat/completions'
                $_.authorization | Should -Be 'Bearer token-di-prova'
            }
            $requests | ForEach-Object { $_.model | Should -Be 'giudice-foundry' }
        }
    }

    Context "Scenario: Chiave Anthropic mancante" {
        BeforeAll {
            Reset-Stub
            $res = Invoke-StyleCheck (New-Docs) 'enforce' @{ STYLE_JUDGE_PROVIDER = 'anthropic'; STYLE_JUDGE_MODEL = 'claude-sonnet-5-5'; ANTHROPIC_API_KEY = '' }
        }

        It "Allora il passo fallisce" {
            $res.ExitCode | Should -Be 1 -Because $res.Output
            @(Get-StubRequests).Count | Should -Be 0
        }

        It "E il messaggio nomina la chiave Anthropic mancante" {
            Get-Issues $res.Output | Where-Object { $_ -match '^giudizio dello stile: verifica non eseguita \(chiave Anthropic non configurata \(ANTHROPIC_API_KEY\)\)' } | Should -Not -BeNullOrEmpty -Because $res.Output
        }
    }
}

# La run che scrive il documento giudica lo stile nel checkout, rispetto al ramo di base: i passi precedenti hanno
# scritto le sezioni senza salvarle, e la PR della run la apre il consumer dopo l'ultimo passo.
Describe "Giudizio dello stile nella run del documento (ADR-2234)" {
    BeforeAll {
        function New-RunRepository([scriptblock]$Change) {
            $bare = Join-Path ([IO.Path]::GetTempPath()) "pester-style-run-origin-$(New-Guid)"
            $root = Join-Path ([IO.Path]::GetTempPath()) "pester-style-run-$(New-Guid)"
            Invoke-Git init -q --bare -b main $bare | Out-Null
            Write-Docs (New-Docs) $root
            Push-Location $root
            try {
                Invoke-Git init -q -b main | Out-Null
                Invoke-Git config core.autocrlf false | Out-Null
                Invoke-Git add -A | Out-Null
                Invoke-Git commit -q -m base | Out-Null
                Invoke-Git remote add origin $bare | Out-Null
                Invoke-Git push -q origin main | Out-Null
            }
            finally { Pop-Location }
            $repository = @{ Root = $root; Bare = $bare; Findings = Join-Path ([IO.Path]::GetTempPath()) "pester-style-findings-$(New-Guid).md" }
            Write-RunChange $repository $Change
            return $repository
        }

        function Write-RunChange($Repository, [scriptblock]$Change) {
            $docs = New-Docs
            & $Change $docs
            Write-Docs $docs $Repository.Root
        }

        # Una run dopo una run fallita: un checkout nuovo del ramo di base con lo stesso lavoro dei passi precedenti.
        function New-RunCheckout($Repository, [scriptblock]$Change) {
            Remove-Item -Recurse -Force $Repository.Root
            git -c core.autocrlf=false clone -q $Repository.Bare $Repository.Root 2>&1 | Out-Null
            Invoke-Git -C $Repository.Root config core.autocrlf false | Out-Null
            Write-RunChange $Repository $Change
        }

        function Get-RunEnvironment($Repository, [hashtable]$Overrides = @{}) {
            $environment = Get-FixEnvironment @{ TARGET_BRANCH = ''; SOURCE_BRANCH = ''; STYLE_BASE_BRANCH = 'main'; STYLE_RUN_TARGET_BRANCH = 'staging'; STYLE_FINDINGS_FILE = $Repository.Findings; STYLE_CACHE_FILE = '' }
            foreach ($name in $Overrides.Keys) { $environment[$name] = $Overrides[$name] }
            return $environment
        }

        function Invoke-RunStyleCheck($Repository, [hashtable]$Overrides = @{}) {
            return Invoke-StyleCheck -Root $Repository.Root -Mode 'enforce' -Environment (Get-RunEnvironment $Repository $Overrides)
        }

        function Get-OriginBranches($Repository) {
            return @(Invoke-Git -C $Repository.Bare for-each-ref --format='%(refname)')
        }

        function Remove-RunRepository($Repository) {
            Remove-Item -Recurse -Force $Repository.Root, $Repository.Bare, $Repository.Findings -ErrorAction SilentlyContinue
        }

        $script:Filled = { param($d) Edit-Docs $d 'docs/architecture/02-vincoli.md' 'gira su Azure.' "gira su Azure.`n`nÈ importante sottolineare che i dati restano in Italia." }
    }

    Context "Le correzioni restano nel checkout" {
        BeforeAll {
            Reset-Stub
            Set-StubRules @(@{ match = 'È importante sottolineare che i dati'; rule = $Filler; replacement = 'I dati' })
            $repository = New-RunRepository $Filled
            $res = Invoke-RunStyleCheck $repository
            $judged = @(Get-JudgedFiles)
            $vincoli = [IO.File]::ReadAllText((Join-Path $repository.Root 'docs/architecture/02-vincoli.md'))
        }

        AfterAll { Remove-RunRepository $repository }

        It "Si giudicano solo i file che differiscono dal ramo di base" {
            $judged | Select-Object -Unique | Should -Be @('02-vincoli.md')
        }

        It "La correzione validata entra nel checkout, senza commit" {
            $vincoli | Should -BeLike '*I dati restano in Italia.*' -Because $res.Output
            $vincoli | Should -Not -BeLike '*È importante*'
            "$(Invoke-Git -C $repository.Root log -1 --format=%s)".Trim() | Should -Be 'base'
        }

        It "Nessun ramo di PR si pubblica: solo il ramo dei giudizi di tutti i rami, una voce per file e ramo di destinazione" {
            Get-OriginBranches $repository | Should -Be @('refs/heads/main', 'refs/heads/style-judgements')
            $entry = ([IO.File]::ReadAllText((Join-Path $repository.Root '.style-judgements')) | ConvertFrom-Json -AsHashtable)['docs/architecture/02-vincoli.md']
            $entry.output | Should -Match '^[0-9a-f]{64}$'
            $stored = (Invoke-Git -C $repository.Bare show 'style-judgements:staging/docs/architecture/02-vincoli.md.json') -join "`n" | ConvertFrom-Json
            "$($stored.input) $($stored.output)" | Should -Be "$($entry.input) $($entry.output)"
            (Invoke-Git -C $repository.Bare show 'style-judgements:staging/docs/architecture/02-vincoli.md') -join "`n" | Should -BeLike '*I dati restano in Italia.*'
            Invoke-Git -C $repository.Bare log -1 --format=%B style-judgements | Should -Contain '[skip ci]'
        }

        It "Il registro dei giudizi resta nel checkout per la PR della run" {
            $cache = [IO.File]::ReadAllText((Join-Path $repository.Root '.style-judgements')) | ConvertFrom-Json -AsHashtable
            @($cache.Keys) | Should -Be @('docs/architecture/02-vincoli.md')
            @($cache['docs/architecture/02-vincoli.md'].findings) | Should -BeNullOrEmpty
        }

        It "Senza rilievi residui il file dei rilievi non esiste e il passo riesce" {
            $res.ExitCode | Should -Be 0 -Because $res.Output
            Test-Path $repository.Findings | Should -BeFalse
        }

        Context "La run dopo una run fallita" {
            BeforeAll {
                New-RunCheckout $repository $Filled
                Reset-Stub
                $again = Invoke-RunStyleCheck $repository
                $resumed = [IO.File]::ReadAllText((Join-Path $repository.Root 'docs/architecture/02-vincoli.md'))
            }

            It "Riprende correzioni e rilievi salvati senza chiamare il modello" {
                @(Get-StubRequests).Count | Should -Be 0
                $again.Output | Should -Match 'docs/architecture/02-vincoli\.md: giudizio ripreso senza modello'
                $resumed | Should -BeLike '*I dati restano in Italia.*'
                $again.ExitCode | Should -Be 0 -Because $again.Output
            }
        }

        Context "La run di un altro ramo con lo stesso testo" {
            BeforeAll {
                New-RunCheckout $repository $Filled
                Reset-Stub
                $main = Invoke-RunStyleCheck $repository @{ STYLE_RUN_TARGET_BRANCH = 'main' }
            }

            It "Riprende i giudizi pagati dalla run di staging senza chiamare il modello" {
                @(Get-StubRequests).Count | Should -Be 0
                [IO.File]::ReadAllText((Join-Path $repository.Root 'docs/architecture/02-vincoli.md')) | Should -BeLike '*I dati restano in Italia.*'
                $main.ExitCode | Should -Be 0 -Because $main.Output
                Get-OriginBranches $repository | Should -Be @('refs/heads/main', 'refs/heads/style-judgements')
            }
        }

        Context "Una run che non cambia il testo giudicato" {
            BeforeAll {
                Reset-Stub
                $unchanged = Invoke-RunStyleCheck $repository
            }

            It "Non paga giudizi" {
                @(Get-StubRequests).Count | Should -Be 0
                $unchanged.ExitCode | Should -Be 0 -Because $unchanged.Output
            }
        }
    }

    It "Una ripresa dal ramo di destinazione usa il giudizio gia' integrato" {
        Reset-Stub
        Set-StubRules @(@{ match = 'È importante sottolineare che i dati'; rule = $Filler; replacement = 'I dati' })
        $repository = New-RunRepository $Filled
        try {
            Invoke-RunStyleCheck $repository | Out-Null
            Push-Location $repository.Root
            try {
                Invoke-Git checkout -q -b staging | Out-Null
                Invoke-Git add -A | Out-Null
                Invoke-Git commit -q -m 'docs: document of staging' | Out-Null
                Invoke-Git push -q origin staging | Out-Null
                Invoke-Git push -q origin --delete style-judgements | Out-Null
            }
            finally { Pop-Location }
            New-RunCheckout $repository $Filled
            Reset-Stub
            $again = Invoke-RunStyleCheck $repository
            @(Get-StubRequests).Count | Should -Be 0
            [IO.File]::ReadAllText((Join-Path $repository.Root 'docs/architecture/02-vincoli.md')) | Should -BeLike '*I dati restano in Italia.*'
            $again.ExitCode | Should -Be 0 -Because $again.Output
        }
        finally { Remove-RunRepository $repository }
    }

    It "Due run che scrivono insieme sul ramo dei giudizi non perdono voci" {
        Reset-Stub
        Set-StubRules @(@{ match = 'È importante sottolineare che i dati'; rule = $Filler; replacement = 'I dati' })
        $repository = New-RunRepository $Filled
        $other = Join-Path ([IO.Path]::GetTempPath()) "pester-style-run-other-$(New-Guid)"
        try {
            $hook = @"
`$ErrorActionPreference = 'Stop'
git init -q -b giudizi '$other'
Set-Content -NoNewline -Path '$other/altra-run.json' -Value '{}'
git -C '$other' add -A
git -C '$other' -c user.name=altra -c user.email=altra@run commit -q -m 'altra run'
git -C '$other' push -q '$($repository.Bare)' HEAD:refs/heads/style-judgements
"@
            [IO.File]::WriteAllText((Join-Path $StubState 'on-request.ps1'), $hook)
            $res = Invoke-RunStyleCheck $repository
            $res.ExitCode | Should -Be 0 -Because $res.Output
            Test-Path (Join-Path $StubState 'on-request.ps1') | Should -BeFalse -Because 'la seconda run ha scritto mentre il modello giudicava'
            $files = @(Invoke-Git -C $repository.Bare ls-tree -r --name-only style-judgements)
            $files | Should -Contain 'altra-run.json'
            $entry = ([IO.File]::ReadAllText((Join-Path $repository.Root '.style-judgements')) | ConvertFrom-Json -AsHashtable)['docs/architecture/02-vincoli.md']
            $files | Should -Contain 'staging/docs/architecture/02-vincoli.md.json'
            $files | Should -Contain 'staging/docs/architecture/02-vincoli.md'
        }
        finally {
            Remove-RunRepository $repository
            Remove-Item -Recurse -Force $other -ErrorAction SilentlyContinue
        }
    }

    It "Un file giudicato senza rilievi ne' correzioni si salva una volta sola, con l'impronta che non cambia" {
        Reset-Stub
        $repository = New-RunRepository $Filled
        try {
            $res = Invoke-RunStyleCheck $repository
            $res.ExitCode | Should -Be 0 -Because $res.Output
            $entry = ([IO.File]::ReadAllText((Join-Path $repository.Root '.style-judgements')) | ConvertFrom-Json -AsHashtable)['docs/architecture/02-vincoli.md']
            $entry.output | Should -Be $entry.input
            @(Invoke-Git -C $repository.Bare ls-tree -r --name-only style-judgements) | Should -Be @('staging/docs/architecture/02-vincoli.md.json')
        }
        finally { Remove-RunRepository $repository }
    }

    It "Il ramo dei giudizi e' quello che il consumer indica, e un push respinto resta un avviso nel riepilogo" {
        Reset-Stub
        Set-StubRules @(@{ match = 'È importante sottolineare che i dati'; rule = $Filler; replacement = 'I dati' })
        $repository = New-RunRepository $Filled
        try {
            $named = Invoke-RunStyleCheck $repository @{ STYLE_JUDGEMENTS_BRANCH = 'docs-bot/judgements' }
            $named.ExitCode | Should -Be 0 -Because $named.Output
            Get-OriginBranches $repository | Should -Be @('refs/heads/docs-bot/judgements', 'refs/heads/main')
        }
        finally { Remove-RunRepository $repository }
        $repository = New-RunRepository $Filled
        # Un origin che respinge il push, come Azure Repos senza il permesso di creare il ramo: un hook non basta,
        # perche' git lo esegue solo se il file e' eseguibile e i permessi non si portano fra sistemi.
        Invoke-Git -C $repository.Root config remote.origin.pushurl "$($repository.Bare)-senza-permesso" | Out-Null
        try {
            $refused = Invoke-RunStyleCheck $repository
            $refused.ExitCode | Should -Be 0 -Because $refused.Output
            Get-Issues $refused.Output 'warning' | Where-Object { $_ -match 'non salvato sul ramo style-judgements' } | Should -Not -BeNullOrEmpty
            $refused.Output | Should -Match 'Giudizio dello stile: .*giudizi non salvati sul ramo style-judgements: 1'
        }
        finally { Remove-RunRepository $repository }
    }

    It "Un ramo di base assente dall'origin ferma il passo nominandolo" {
        Reset-Stub
        $repository = New-RunRepository $Filled
        try {
            $res = Invoke-RunStyleCheck $repository @{ STYLE_BASE_BRANCH = 'assente' }
            $res.ExitCode | Should -Be 1
            Get-Issues $res.Output | Where-Object { $_ -match 'ramo di base assente' } | Should -Not -BeNullOrEmpty -Because $res.Output
        }
        finally { Remove-RunRepository $repository }
    }

    It "Le correzioni che rompono i controlli oggettivi si scartano e restano come rilievo" {
        Reset-Stub
        Set-StubRules @(@{ match = 'È importante sottolineare che i dati'; rule = $Filler; replacement = 'I dati, che restano in Italia in ogni ambiente e in ogni regione scelta per la piattaforma e per tutte le sue parti, restano' })
        $repository = New-RunRepository $Filled
        try {
            $res = Invoke-RunStyleCheck $repository @{ STYLE_MAX_ROUNDS = '1' }
            $res.ExitCode | Should -Be 0 -Because $res.Output
            [IO.File]::ReadAllText((Join-Path $repository.Root 'docs/architecture/02-vincoli.md')) | Should -BeLike '*È importante sottolineare che i dati*'
            [IO.File]::ReadAllText($repository.Findings) | Should -Match '`docs/architecture/02-vincoli\.md`'
        }
        finally { Remove-RunRepository $repository }
    }

    It "Senza ramo di base il passo resta quello della PR del controllo di qualita'" {
        Reset-Stub
        Set-StubRules @(@{ match = 'È importante sottolineare che i dati'; rule = $Filler; replacement = 'I dati' })
        $repository = New-OriginRepository $Filled
        try {
            $res = Invoke-StyleCheck -Root $repository.Root -Mode 'enforce' -Environment (Get-FixEnvironment @{ STYLE_BASE_BRANCH = ''; STYLE_RUN_TARGET_BRANCH = '' })
            $res.ExitCode | Should -Be 0 -Because $res.Output
            Invoke-Git -C $repository.Bare log -1 --format=%B feature | Should -Contain 'Style-Judge-Done: docs/architecture/02-vincoli.md'
            Test-Path (Join-Path $repository.Root '.style-judgements') | Should -BeFalse
        }
        finally { Remove-Repository $repository }
    }

    It "documentation-style.yaml riceve baseBranch, findingsFile e cacheFile e non gira dopo la promozione della bozza" {
        $template = [IO.File]::ReadAllText((Resolve-Path "$PSScriptRoot/../../../../../V3/CI/Common/Steps/documentation-style.yaml")) -replace "`r`n", "`n"
        foreach ($name in 'baseBranch', 'targetBranch', 'findingsFile', 'cacheFile', 'judgementsBranch') { $template | Should -Match "(?m)^  - name: $name$" }
        $template | Should -Match "(?m)^  - name: judgementsBranch\n    type: string\n    default: 'style-judgements'$"
        ([regex]::Matches($template, '(?m)^        STYLE_JUDGEMENTS_BRANCH: \$\{\{ parameters\.judgementsBranch \}\}$')).Count | Should -Be 2
        ([regex]::Matches($template, '(?m)^        STYLE_BASE_BRANCH: \$\{\{ parameters\.baseBranch \}\}$')).Count | Should -Be 2
        ([regex]::Matches($template, '(?m)^        STYLE_FINDINGS_FILE: \$\{\{ parameters\.findingsFile \}\}$')).Count | Should -Be 2
        ([regex]::Matches($template, "(?m)^      condition: and\(succeeded\(\), ne\(variables\['documentationPromoted'\], 'True'\)\)$")).Count | Should -Be 2
    }

    It "Le voci salvate sotto l'impronta prima della voce per file si cancellano al primo salvataggio, le voci degli altri rami restano" {
        Reset-Stub
        $repository = New-RunRepository $Filled
        $legacy = 'b' * 64
        $store = "$($repository.Root)-store"
        try {
            New-Item -ItemType Directory -Force -Path "$store/$legacy/docs/architecture", "$store/staging/docs/architecture" | Out-Null
            Set-Content -NoNewline -Path "$store/$legacy.json" -Value '{}'
            Set-Content -NoNewline -Path "$store/$legacy/docs/architecture/02-vincoli.md" -Value 'vecchio'
            Set-Content -NoNewline -Path "$store/staging/docs/architecture/02-vincoli.md.json" -Value 'non e'' json'
            Invoke-Git init -q -b giudizi $store | Out-Null
            Invoke-Git -C $store add -A | Out-Null
            Invoke-Git -C $store -c user.name=t -c user.email=t@t commit -q -m 'voci precedenti' | Out-Null
            Invoke-Git -C $store push -q $repository.Bare 'giudizi:refs/heads/style-judgements' | Out-Null
            $res = Invoke-RunStyleCheck $repository @{ STYLE_RUN_TARGET_BRANCH = 'main' }
            $res.ExitCode | Should -Be 0 -Because $res.Output
            @(Get-StubRequests).Count | Should -BeGreaterThan 0
            @(Invoke-Git -C $repository.Bare ls-tree -r --name-only style-judgements) | Should -Be @('main/docs/architecture/02-vincoli.md.json', 'staging/docs/architecture/02-vincoli.md.json')
        }
        finally {
            Remove-RunRepository $repository
            Remove-Item -Recurse -Force $store -ErrorAction SilentlyContinue
        }
    }

    Context "Scenario: la ripresa senza modello tiene la voce aggiunta al glossario" {
        BeforeAll {
            Reset-Stub
            $entry = '**SLA**: l''accordo sul livello del servizio.'
            $withSla = { param($d) Edit-Docs $d 'docs/architecture/02-vincoli.md' 'gira su Azure.' "gira su Azure.`n`nIl servizio rispetta lo SLA concordato." }
            Set-StubRules @(@{ match = 'SLA'; rule = $Filler; glossaryInsert = $entry; until = '**SLA**' })
            $repository = New-RunRepository $withSla
            $first = Invoke-RunStyleCheck $repository
            New-RunCheckout $repository $withSla
            Reset-Stub
            $again = Invoke-RunStyleCheck $repository
            $glossary = [IO.File]::ReadAllText((Join-Path $repository.Root 'docs/architecture/03-glossario.md'))
        }

        AfterAll { Remove-RunRepository $repository }

        It "Dato il giudizio pagato che ha aggiunto la voce al glossario" {
            $first.ExitCode | Should -Be 0 -Because $first.Output
            (Invoke-Git -C $repository.Bare show 'style-judgements:staging/docs/architecture/02-vincoli.md.glossary/docs/architecture/03-glossario.md') -join "`n" | Should -BeLike "*$entry*"
        }

        It "Allora la run dopo non chiama il modello" {
            @(Get-StubRequests).Count | Should -Be 0
            $again.Output | Should -Match 'docs/architecture/02-vincoli\.md: giudizio ripreso senza modello'
        }

        It "E il glossario del checkout ha la voce" {
            $glossary | Should -Be "# Glossario`n`n$entry`n`n**Azure**: il cloud di Microsoft.`n" -Because $again.Output
        }
    }

    # Gli scenari del requisito «Le verifiche della documentazione stanno sulla PR» che riguardano il ramo dei giudizi,
    # con il testo dei criteri di accettazione.
    Describe "Funzionalità: Le verifiche della documentazione stanno sulla PR" {

        Context "Scenario: Il ramo dei giudizi tiene una sola voce per file e ramo di destinazione" {
            BeforeAll {
                Reset-Stub
                Set-StubRules @(@{ match = 'È importante sottolineare che i dati'; rule = $Filler; replacement = 'I dati' })
                $repository = New-RunRepository $Filled
                $previous = Invoke-RunStyleCheck $repository @{ STYLE_RUN_TARGET_BRANCH = 'main' }
                New-RunCheckout $repository { param($d) Edit-Docs $d 'docs/architecture/02-vincoli.md' 'gira su Azure.' "gira su Azure.`n`nI dati restano in Europa." }
                Reset-Stub
                $current = Invoke-RunStyleCheck $repository @{ STYLE_RUN_TARGET_BRANCH = 'main' }
                $entry = ([IO.File]::ReadAllText((Join-Path $repository.Root '.style-judgements')) | ConvertFrom-Json -AsHashtable)['docs/architecture/02-vincoli.md']
            }

            AfterAll { Remove-RunRepository $repository }

            It "Allora il ramo dei giudizi ha per quel file e per main solo il nuovo giudizio" {
                $previous.ExitCode | Should -Be 0 -Because $previous.Output
                $current.ExitCode | Should -Be 0 -Because $current.Output
                @(Get-StubRequests).Count | Should -BeGreaterThan 0
                @(Invoke-Git -C $repository.Bare ls-tree -r --name-only style-judgements) | Should -Be @('main/docs/architecture/02-vincoli.md.json')
                ((Invoke-Git -C $repository.Bare show 'style-judgements:main/docs/architecture/02-vincoli.md.json') -join "`n" | ConvertFrom-Json).output | Should -Be $entry.output
            }
        }

        Context "Scenario: Un giudizio della bozza vale per main dopo la promozione" {
            BeforeAll {
                Reset-Stub
                Set-StubRules @(@{ match = 'È importante sottolineare che i dati'; rule = $Filler; replacement = 'I dati' })
                $repository = New-RunRepository $Filled
                $draft = Invoke-RunStyleCheck $repository @{ STYLE_RUN_TARGET_BRANCH = 'staging' }
                New-RunCheckout $repository { param($d) Edit-Docs $d 'docs/architecture/02-vincoli.md' 'gira su Azure.' "gira su Azure.`n`nI dati restano in Italia." }
                Reset-Stub
                $main = Invoke-RunStyleCheck $repository @{ STYLE_RUN_TARGET_BRANCH = 'main' }
            }

            AfterAll { Remove-RunRepository $repository }

            It "Allora il giudizio si riprende senza chiamare il modello" {
                $draft.ExitCode | Should -Be 0 -Because $draft.Output
                @(Get-StubRequests).Count | Should -Be 0
                $main.Output | Should -Match 'docs/architecture/02-vincoli\.md: giudizio ripreso senza modello'
                $main.ExitCode | Should -Be 0 -Because $main.Output
            }
        }
    }

    Describe "Funzionalità: Il giudizio dello stile riporta solo le violazioni (ADR-2699)" {

        Context "Scenario: nella run del documento il modello non cita nessuna regola" {
            BeforeAll {
                Reset-Stub
                $repository = New-RunRepository $Filled
                $res = Invoke-RunStyleCheck $repository
                $requests = @(Get-StubRequests | Where-Object { (Get-UserMessage $_) -like '*SEZIONE DA GIUDICARE (02-vincoli.md)*' })
                $cache = [IO.File]::ReadAllText((Join-Path $repository.Root '.style-judgements')) | ConvertFrom-Json -AsHashtable
                $findingsWritten = Test-Path $repository.Findings
            }
            AfterAll { Remove-RunRepository $repository }

            It "Allora una regola che il modello non cita è rispettata e il documento non ha rilievi" {
                $res.ExitCode | Should -Be 0 -Because $res.Output
                $findingsWritten | Should -BeFalse
            }

            It "E la run non segnala regole non giudicate" {
                Get-Issues $res.Output 'warning' | Where-Object { $_ -match 'regole non giudicate' } | Should -BeNullOrEmpty -Because $res.Output
                $res.Output | Should -Not -Match 'regole attese'
            }

            It "E il modello riceve una sola richiesta, senza una seconda chiamata per le regole mancanti" {
                $requests.Count | Should -Be 1
            }

            It "E il giudizio si registra, così la run dopo non paga di nuovo" {
                $cache.Keys | Should -Contain 'docs/architecture/02-vincoli.md'
            }
        }

        Context "Scenario: nella run del documento restano tutte le violazioni restituite" {
            BeforeAll {
                Reset-Stub
                Set-StubRules @(
                    @{ match = 'È importante sottolineare che'; rule = $Filler }
                    @{ match = 'restano in Italia'; rule = $SelfReference })
                $repository = New-RunRepository $Filled
                $res = Invoke-RunStyleCheck $repository @{ STYLE_MAX_ROUNDS = '1' }
                $lines = @(Get-Content $repository.Findings | Where-Object { $_ -like '- *' })
            }
            AfterAll { Remove-RunRepository $repository }

            It "Allora il file dei rilievi riporta entrambe le violazioni, ognuna con la sua regola" {
                $res.ExitCode | Should -Be 0 -Because $res.Output
                $lines | Where-Object { $_ -like "*02-vincoli.md?: Vincoli: $Filler («È importante sottolineare che»*" } | Should -Not -BeNullOrEmpty -Because ($lines -join "`n")
                $lines | Where-Object { $_ -like "*02-vincoli.md?: Vincoli: $SelfReference («restano in Italia»*" } | Should -Not -BeNullOrEmpty -Because ($lines -join "`n")
            }

            It "E nessun rilievo nomina regole non giudicate" {
                $lines | Where-Object { $_ -match 'regole non giudicate' } | Should -BeNullOrEmpty
            }
        }

        Context "Scenario: nel controllo di qualità il modello cita una sola regola" {
            BeforeAll {
                Reset-Stub
                Set-StubRules @(@{ match = 'gira su Azure'; rule = $Filler })
                $res = Invoke-StyleCheck (New-Docs) 'enforce'
                $requests = @(Get-StubRequests | Where-Object { (Get-UserMessage $_) -like '*SEZIONE DA GIUDICARE (02-vincoli.md)*' })
            }

            It "Allora la verifica nomina la violazione restituita" {
                $res.ExitCode | Should -Be 1 -Because $res.Output
                Get-Issues $res.Output | Where-Object { $_ -like "Vincoli: $Filler («gira su Azure»*" } | Should -Not -BeNullOrEmpty -Because $res.Output
            }

            It "E la verifica non dà l'errore delle regole non giudicate" {
                Get-Issues $res.Output | Where-Object { $_ -match 'non ha giudicato|verifica non eseguita' } | Should -BeNullOrEmpty -Because $res.Output
            }

            It "E il modello riceve una sola richiesta per la sezione, senza chiedere le regole mancanti" {
                $requests.Count | Should -Be 1
                Get-UserMessage $requests[0] | Should -Not -BeLike '*NON HA GIUDICATO*'
            }
        }
    }
}

# Lo scenario del requisito «Un documento, una run, una PR» sui rilievi di stile che la correzione non risolve, con il
# testo dei criteri di accettazione: la PR della run riceve il file dei rilievi come descrizione.
Describe "Funzionalità: Un documento, una run, una PR" {

    Context "Scenario: Difetti di stile che restano" {
        BeforeAll {
            Reset-Stub
            Set-StubRules @(@{ match = 'gira su Azure in Italia'; rule = $Filler; find = 'testo assente'; replacement = 'gira in Italia' })
            $bare = Join-Path ([IO.Path]::GetTempPath()) "pester-style-run-origin-$(New-Guid)"
            $root = Join-Path ([IO.Path]::GetTempPath()) "pester-style-run-$(New-Guid)"
            $findings = Join-Path ([IO.Path]::GetTempPath()) "pester-style-findings-$(New-Guid).md"
            Invoke-Git init -q --bare -b main $bare | Out-Null
            Write-Docs (New-Docs) $root
            Push-Location $root
            try {
                Invoke-Git init -q -b main | Out-Null
                Invoke-Git config core.autocrlf false | Out-Null
                Invoke-Git add -A | Out-Null
                Invoke-Git commit -q -m base | Out-Null
                Invoke-Git remote add origin $bare | Out-Null
                Invoke-Git push -q origin main | Out-Null
            }
            finally { Pop-Location }
            $docs = New-Docs
            Edit-Docs $docs 'docs/architecture/02-vincoli.md' 'gira su Azure.' 'gira su Azure in Italia.'
            Write-Docs $docs $root
            $res = Invoke-StyleCheck -Root $root -Mode 'enforce' -Environment (Get-FixEnvironment @{ TARGET_BRANCH = ''; SOURCE_BRANCH = ''; STYLE_BASE_BRANCH = 'main'; STYLE_RUN_TARGET_BRANCH = 'main'; STYLE_FINDINGS_FILE = $findings; STYLE_CACHE_FILE = '' })
            $text = if (Test-Path $findings) { [IO.File]::ReadAllText($findings) } else { '' }
            $template = [IO.File]::ReadAllText((Resolve-Path "$PSScriptRoot/../../../../../V3/CI/Common/Steps/azureRepos-pull-request.yaml"))
        }

        AfterAll { Remove-Item -Recurse -Force $root, $bare, $findings -ErrorAction SilentlyContinue }

        It "Allora la descrizione della PR elenca i rilievi residui con il documento" {
            $text | Should -Match '^Rilievi di stile che restano nel documento:' -Because $res.Output
            $text | Should -Match "(?m)^- ``docs/architecture/02-vincoli\.md``: .*$([regex]::Escape($Filler)).*gira su Azure in Italia"
            $template | Should -Match 'descriptionFile'
            $res.ExitCode | Should -Be 0 -Because 'i rilievi residui non fermano la run'
            Get-Issues $res.Output 'warning' | Where-Object { $_ -match 'gira su Azure in Italia' } | Should -Not -BeNullOrEmpty
        }
    }
}

Describe "Test-DocumentationStyle.ps1 — le modifiche di una violazione" {
    BeforeAll {
        . (Resolve-Path "$PSScriptRoot/../../../../../V3/CI/Scripts/Common/VerificationGate.ps1")
        # Il mock e' un alias, che vince sulla funzione ridefinita dallo script: lo script si legge senza eseguirsi.
        Mock Invoke-Verification { }
        . $ScriptPath

        $script:UnitRoot = Join-Path ([IO.Path]::GetTempPath()) "pester-style-unit-$(New-Guid)"
        New-Item -ItemType Directory -Path $UnitRoot | Out-Null
        $script:Section = "# Vincoli`n`nIl servizio rispetta lo SLA concordato.`n"
        $script:GlossaryText = "# Glossario`n`n**Azure**: il cloud di Microsoft.`n"
        $script:Entry = '**SLA**: l''accordo sul livello del servizio.'

        function New-UnitDocument([string]$Path, [string]$Text) {
            $file = Join-Path $UnitRoot $Path
            New-Item -ItemType Directory -Force -Path (Split-Path $file) | Out-Null
            [IO.File]::WriteAllText($file, $Text)
            return Read-Document $file
        }

        # Il glossario continua la numerazione del documento, come nel messaggio al modello.
        function New-UnitPair([string]$Text = $Section) {
            $folder = "$(New-Guid)"
            $document = New-UnitDocument "$folder/02-vincoli.md" $Text
            $glossary = New-UnitDocument "$folder/03-glossario.md" $GlossaryText
            [void](Update-Numbering $glossary (Update-Numbering $document 1))
            return @{ Document = $document; Glossary = $glossary }
        }

        function New-UnitFinding([int]$Unit, [string]$Excerpt, [object[]]$Edits, [string]$Rule = 'Niente sigle') {
            return [pscustomobject]@{ Rule = $Rule; Unit = $Unit; Excerpt = $Excerpt; Explanation = 'viola la regola'; Edits = @($Edits) }
        }

        function New-UnitEdit([string]$Kind, [int]$Unit, [string]$Find = '', [string]$Text = '') {
            return [pscustomobject]@{ kind = $Kind; unit = $Unit; find = $Find; text = $Text }
        }

        function Get-DocumentText($Document) {
            return @($Document.Segments | ForEach-Object { $_.Lines }) -join "`n"
        }
    }

    AfterAll { Remove-Item -Recurse -Force $UnitRoot -ErrorAction SilentlyContinue }

    Context "New-FindingsSchema" {
        It "la correzione di una violazione e' un elenco di modifiche, e lo schema non cresce con il numero delle regole" {
            $one = New-FindingsSchema @('A')
            $many = New-FindingsSchema @('A', 'B', 'C', 'D')
            $violation = $one.properties.violations.items
            $violation.properties.edits.type | Should -Be 'array'
            $violation.properties.edits.items.required | Should -Be @('kind', 'unit', 'find', 'text')
            $violation.properties.edits.items.properties.kind.enum | Should -Be @('replace', 'insert', 'remove', 'none')
            $one.properties.violations.items.properties.rule.enum = @()
            $many.properties.violations.items.properties.rule.enum = @()
            (ConvertTo-Json $one -Depth 20 -Compress) | Should -Be (ConvertTo-Json $many -Depth 20 -Compress)
        }

        # ADR-2699: la risposta del giudice porta solo le violazioni; una regola che non compare e' rispettata.
        It "ADR-2699: la risposta porta solo le violazioni, e una regola si nomina soltanto nella sua violazione" {
            $schema = New-FindingsSchema @('A', 'B')
            @($schema.properties.Keys) | Should -Be @('violations')
            $schema.required | Should -Be @('violations')
            $schema.properties.violations.type | Should -Be 'array'
            $schema.properties.violations.items.required | Should -Be @('rule', 'unit', 'excerpt', 'explanation', 'edits')
            $schema.properties.violations.items.properties.rule.enum | Should -Be @('A', 'B')
            Get-Command Get-MissingRules -ErrorAction SilentlyContinue | Should -BeNullOrEmpty -Because 'una regola non citata non si chiede di nuovo al modello'
        }
    }

    Context "Invoke-Judge" {
        BeforeEach {
            $script:JudgeResponse = '{"violations":[]}'
            Mock Invoke-LanguageModel { @{ Response = ($script:JudgeResponse | ConvertFrom-Json); Usage = @{ Input = 3; Output = 2 } } }
        }

        It "ogni rilievo porta tutte le modifiche della sua violazione" {
            $script:JudgeResponse = '{"violations":[{"rule":"Niente sigle","unit":2,"excerpt":"SLA","explanation":"sigla","edits":[{"kind":"replace","unit":2,"find":"lo SLA","text":"lo SLA (accordo)"},{"kind":"insert","unit":3,"find":"","text":"**SLA**: accordo."}]}]}'
            $findings = @(Invoke-Judge @{ Rules = @('Niente sigle'); System = ''; Schema = @{} } 'messaggio')
            $findings.Count | Should -Be 1
            $findings[0].Rule | Should -Be 'Niente sigle'
            $findings[0].Unit | Should -Be 2
            @($findings[0].Edits | ForEach-Object kind) | Should -Be @('replace', 'insert')
        }

        It "una risposta che non cita una regola la lascia rispettata, con una sola richiesta al modello" {
            $script:JudgeResponse = '{"violations":[{"rule":"Niente sigle","unit":2,"excerpt":"SLA","explanation":"sigla","edits":[]},{"rule":"Niente sigle","unit":4,"excerpt":"API","explanation":"sigla","edits":[]}]}'
            $findings = @(Invoke-Judge @{ Rules = @('Niente sigle', 'Niente riempitivi'); System = ''; Schema = @{} } 'messaggio')
            @($findings | ForEach-Object Unit) | Should -Be @(2, 4)
            Should -Invoke Invoke-LanguageModel -Times 1 -Exactly
        }

        It "una risposta senza violazioni non da' rilievi e conta la richiesta e i token" {
            $script:Usage = @{ Requests = 0; Input = 0; Output = 0 }
            @(Invoke-Judge @{ Rules = @('Niente sigle'); System = ''; Schema = @{} } 'messaggio').Count | Should -Be 0
            $script:Usage.Requests | Should -Be 1
            $script:Usage.Input | Should -Be 3
            $script:Usage.Output | Should -Be 2
        }

        It "una violazione di una regola che non vale per il documento si scarta" {
            $script:JudgeResponse = '{"violations":[{"rule":"Regola di un altro profilo","unit":2,"excerpt":"SLA","explanation":"sigla","edits":[]}]}'
            @(Invoke-Judge @{ Rules = @('Niente sigle'); System = ''; Schema = @{} } 'messaggio').Count | Should -Be 0
        }

        It "una risposta troncata resta un errore del fornitore" {
            Mock Invoke-LanguageModel { throw 'risposta di giudice interrotta: stop_reason max_tokens' }
            { Invoke-Judge @{ Rules = @('Niente sigle'); System = ''; Schema = @{} } 'messaggio' } | Should -Throw '*stop_reason max_tokens*'
        }
    }

    Context "Invoke-Corrections" {
        It "applica insieme la sostituzione nell'unità e la voce del glossario, in una sola correzione" {
            $pair = New-UnitPair
            $finding = New-UnitFinding 2 'SLA' @((New-UnitEdit 'replace' 2 'lo SLA' 'lo SLA (accordo)'), (New-UnitEdit 'insert' 3 '' $Entry))
            $result = Invoke-Corrections $pair.Document $pair.Glossary @($finding)
            @($result.Applied).Count | Should -Be 1
            @($result.Rejected).Count | Should -Be 0
            Get-DocumentText $pair.Document | Should -Be "# Vincoli`n`nIl servizio rispetta lo SLA (accordo) concordato."
            Get-DocumentText $pair.Glossary | Should -Be "# Glossario`n`n$Entry`n`n**Azure**: il cloud di Microsoft."
            $result.Applied[0].Unit.Marked | Should -BeTrue
        }

        It "una modifica non valida scarta tutta la violazione" {
            $pair = New-UnitPair
            $finding = New-UnitFinding 2 'SLA' @((New-UnitEdit 'replace' 2 'lo SLA' 'lo SLA (accordo)'), (New-UnitEdit 'insert' 3 '' "**SLA**: accordo`nsu due righe."))
            $result = Invoke-Corrections $pair.Document $pair.Glossary @($finding)
            @($result.Applied).Count | Should -Be 0
            $result.Rejected[0].Reason | Should -Be 'la correzione cambia la struttura del testo'
            Get-DocumentText $pair.Document | Should -Be $Section.TrimEnd("`n")
            Get-DocumentText $pair.Glossary | Should -Be $GlossaryText.TrimEnd("`n")
        }

        It "una violazione scartata libera la voce del glossario che aveva aggiunto" {
            $pair = New-UnitPair
            $broken = New-UnitFinding 2 'SLA' @((New-UnitEdit 'insert' 3 '' $Entry), (New-UnitEdit 'replace' 2 'testo assente' 'altro'))
            $other = New-UnitFinding 2 'concordato' @(New-UnitEdit 'insert' 3 '' $Entry) 'Altra regola'
            $result = Invoke-Corrections $pair.Document $pair.Glossary @($broken, $other)
            $result.Rejected[0].Reason | Should -Be 'il tratto da correggere non compare una volta sola nell''unità'
            @($result.Applied).Count | Should -Be 1
            Get-DocumentText $pair.Glossary | Should -Be "# Glossario`n`n$Entry`n`n**Azure**: il cloud di Microsoft."
        }

        It "la stessa voce del glossario entra una volta sola, e le altre modifiche di ogni violazione restano" {
            $pair = New-UnitPair
            $first = New-UnitFinding 2 'lo SLA' @((New-UnitEdit 'replace' 2 'lo SLA' 'lo SLA (accordo)'), (New-UnitEdit 'insert' 3 '' $Entry))
            $second = New-UnitFinding 2 'concordato' @((New-UnitEdit 'replace' 2 'concordato' 'stabilito'), (New-UnitEdit 'insert' 3 '' $Entry)) 'Altra regola'
            $result = Invoke-Corrections $pair.Document $pair.Glossary @($first, $second)
            @($result.Applied).Count | Should -Be 2
            Get-DocumentText $pair.Document | Should -Be "# Vincoli`n`nIl servizio rispetta lo SLA (accordo) stabilito."
            Get-DocumentText $pair.Glossary | Should -Be "# Glossario`n`n$Entry`n`n**Azure**: il cloud di Microsoft."
        }

        It "una violazione senza modifiche, o con modifiche di un tipo che non esiste, non propone una correzione" {
            $pair = New-UnitPair
            $none = New-UnitFinding 2 'SLA' @(New-UnitEdit 'none' 2)
            $empty = New-UnitFinding 2 'SLA' @()
            $unknown = New-UnitFinding 2 'SLA' @(New-UnitEdit 'rewrite' 2 'SLA' 'accordo')
            $result = Invoke-Corrections $pair.Document $pair.Glossary @($none, $empty, $unknown)
            @($result.Rejected | ForEach-Object Reason) | Should -Be @('il modello non propone una correzione', 'il modello non propone una correzione', 'il modello non propone una correzione')
        }

        It "una modifica che indica un'unità che non c'è scarta la violazione" {
            $pair = New-UnitPair
            $result = Invoke-Corrections $pair.Document $pair.Glossary @(New-UnitFinding 2 'SLA' @(New-UnitEdit 'insert' 99 '' $Entry))
            $result.Rejected[0].Reason | Should -Be 'la correzione indica un''unità che il documento non ha'
        }

        It "un'unità che non si può togliere scarta anche la voce del glossario della stessa violazione" {
            $pair = New-UnitPair "# Vincoli`n`n| Sistema | Ruolo |`n|---|---|`n| SLA | Dati |`n"
            $finding = New-UnitFinding 4 'SLA' @((New-UnitEdit 'remove' 4), (New-UnitEdit 'insert' 5 '' $Entry))
            $result = Invoke-Corrections $pair.Document $pair.Glossary @($finding)
            $result.Rejected[0].Reason | Should -Be 'la correzione toglie l''unica riga della tabella'
            Get-DocumentText $pair.Glossary | Should -Be $GlossaryText.TrimEnd("`n")
        }

        It "un'unità tolta porta con sé le altre modifiche della violazione, che non si verificano" {
            $pair = New-UnitPair "# Vincoli`n`nIl servizio rispetta lo SLA concordato.`n`nQuesto paragrafo non serve.`n"
            $finding = New-UnitFinding 3 'non serve' @((New-UnitEdit 'remove' 3), (New-UnitEdit 'insert' 4 '' $Entry))
            $result = Invoke-Corrections $pair.Document $pair.Glossary @($finding)
            @($result.Applied).Count | Should -Be 0
            Get-DocumentText $pair.Document | Should -Be $Section.TrimEnd("`n")
            Get-DocumentText $pair.Glossary | Should -Be "# Glossario`n`n$Entry`n`n**Azure**: il cloud di Microsoft."
        }

        It "una violazione il cui tratto e' gia' cambiato da un'altra torna tutta al giudizio del giro dopo" {
            $pair = New-UnitPair
            $earlier = New-UnitFinding 2 'lo SLA concordato' @(New-UnitEdit 'replace' 2 'lo SLA concordato' 'il livello concordato') 'Altra regola'
            $later = New-UnitFinding 2 'SLA' @((New-UnitEdit 'replace' 2 'lo SLA' 'lo SLA (accordo)'), (New-UnitEdit 'insert' 3 '' $Entry))
            $result = Invoke-Corrections $pair.Document $pair.Glossary @($earlier, $later)
            @($result.Applied).Count | Should -Be 1
            @($result.Rejected).Count | Should -Be 0
            Get-DocumentText $pair.Glossary | Should -Be $GlossaryText.TrimEnd("`n")
            (Get-Units $pair.Document)[1].Marked | Should -BeTrue
        }
    }

    Context "Undo-Correction" {
        BeforeAll {
            $script:TitleRoot = Join-Path $UnitRoot "titoli-$(New-Guid)"
            Push-Location (New-Item -ItemType Directory -Force -Path $TitleRoot)
            try {
                $script:TitleDocument = New-UnitDocument "$(Split-Path $TitleRoot -Leaf)/docs/architecture/01-regione.md" "# Regione`n`n## Regione C4`n`nI dati restano in Italia.`n"
                $script:TitleGlossary = New-UnitDocument "$(Split-Path $TitleRoot -Leaf)/docs/architecture/03-glossario.md" $GlossaryText
                $script:Referring = Join-Path $TitleRoot 'docs/architecture/02-vincoli.md'
                [IO.File]::WriteAllText($Referring, "# Vincoli`n`nVedi la [regione](01-regione.md#regione-c4).`n")
                [void](Update-Numbering $TitleGlossary (Update-Numbering $TitleDocument 1))
                $finding = New-UnitFinding 2 'C4' @((New-UnitEdit 'replace' 2 'Regione C4' 'Regione del servizio'), (New-UnitEdit 'insert' 4 '' '**Regione**: la zona dei dati.'))
                $script:TitleResult = Invoke-Corrections $TitleDocument $TitleGlossary @($finding)
                $script:Corrected = @{ Document = Get-DocumentText $TitleDocument; Glossary = Get-DocumentText $TitleGlossary; Referring = [IO.File]::ReadAllText($Referring) }
                Undo-Correction $TitleResult.Applied[0]
            }
            finally { Pop-Location }
        }

        It "la correzione applicata cambia il titolo, i suoi rimandi e il glossario, e ne nomina le modifiche" {
            $Corrected.Document | Should -BeLike "*## Regione del servizio`n*"
            $Corrected.Referring | Should -BeLike '*(01-regione.md#regione-del-servizio)*'
            $Corrected.Glossary | Should -BeLike '*`*`*Regione`*`*: la zona dei dati.*'
            @($TitleResult.Applied[0].Kinds) | Should -Be @('sostituzione nell''unità', 'rimandi al titolo', 'voce del glossario')
        }

        It "si annulla tutta: titolo, rimandi in un altro file e voce del glossario" {
            Get-DocumentText $TitleDocument | Should -Be "# Regione`n`n## Regione C4`n`nI dati restano in Italia."
            [IO.File]::ReadAllText($Referring) | Should -Be "# Vincoli`n`nVedi la [regione](01-regione.md#regione-c4).`n"
            Get-DocumentText $TitleGlossary | Should -Be $GlossaryText.TrimEnd("`n")
        }
    }

    Context "Test-StillViolated" {
        It "una correzione che non scrive nell'unità si confronta con il tratto della violazione, non con la sola regola" {
            $pair = New-UnitPair "# Vincoli`n`nIl servizio rispetta lo SLA e l'RPO concordati.`n"
            $correction = (Invoke-Corrections $pair.Document $pair.Glossary @(New-UnitFinding 2 'SLA' @(New-UnitEdit 'insert' 3 '' $Entry))).Applied[0]
            [void](Update-Numbering $pair.Document 1)
            Test-StillViolated $correction @(New-UnitFinding 2 "l'RPO" @()) | Should -BeFalse
            Test-StillViolated $correction @(New-UnitFinding 2 'lo SLA' @()) | Should -BeTrue
            Test-StillViolated $correction @(New-UnitFinding 2 'SLA' @() 'Altra regola') | Should -BeFalse
        }

        It "una correzione che scrive nell'unità si confronta con il tratto scritto" {
            $pair = New-UnitPair
            $correction = (Invoke-Corrections $pair.Document $pair.Glossary @(New-UnitFinding 2 'SLA' @((New-UnitEdit 'replace' 2 'lo SLA' 'lo SLA (accordo)'), (New-UnitEdit 'insert' 3 '' $Entry)))).Applied[0]
            [void](Update-Numbering $pair.Document 1)
            Test-StillViolated $correction @(New-UnitFinding 2 'SLA (accordo)' @()) | Should -BeTrue
            Test-StillViolated $correction @(New-UnitFinding 2 'concordato' @()) | Should -BeFalse
        }

        It "un tratto della violazione che l'unità non contiene si confronta per testo" {
            $pair = New-UnitPair
            $correction = (Invoke-Corrections $pair.Document $pair.Glossary @(New-UnitFinding 2 'S.L.A.' @(New-UnitEdit 'insert' 3 '' $Entry))).Applied[0]
            Test-StillViolated $correction @(New-UnitFinding 2 'S.L.A.' @()) | Should -BeTrue
            Test-StillViolated $correction @(New-UnitFinding 2 'concordato' @()) | Should -BeFalse
        }
    }

    Context "Undo-IneffectiveCorrections" {
        It "annulla tutte le modifiche della correzione e il motivo le nomina" {
            $pair = New-UnitPair
            $applied = @((Invoke-Corrections $pair.Document $pair.Glossary @(New-UnitFinding 2 'SLA' @((New-UnitEdit 'replace' 2 'lo SLA' 'lo SLA (accordo)'), (New-UnitEdit 'insert' 3 '' $Entry)))).Applied)
            [void](Update-Numbering $pair.Document 1)
            $rejections = @{}
            Undo-IneffectiveCorrections $applied @(New-UnitFinding 2 'SLA' @()) $rejections
            Get-DocumentText $pair.Document | Should -Be $Section.TrimEnd("`n")
            Get-DocumentText $pair.Glossary | Should -Be $GlossaryText.TrimEnd("`n")
            $rejections[$applied[0].Unit] | Should -Be @('Niente sigle: la correzione non toglie la violazione (annullate insieme: sostituzione nell''unità, voce del glossario)')
        }
    }

    Context "Undo-Corrections" {
        It "riporta al checkout anche il glossario in memoria" {
            $root = Join-Path $UnitRoot "checkout-$(New-Guid)"
            New-Item -ItemType Directory -Force -Path "$root/docs/architecture", "$root/docs/decisions" | Out-Null
            [IO.File]::WriteAllText("$root/docs/architecture/03-glossario.md", $GlossaryText)
            [IO.File]::WriteAllText("$root/docs/decisions/0001-decisione.md", "# Decisione`n")
            Push-Location $root
            try {
                Invoke-Git init -q -b main | Out-Null
                Invoke-Git config core.autocrlf false | Out-Null
                Invoke-Git add -A | Out-Null
                Invoke-Git commit -q -m base | Out-Null
                $glossary = Read-Document "$root/docs/architecture/03-glossario.md"
                [void](Update-Numbering $glossary 1)
                [void](Add-Paragraph $glossary (Get-Units $glossary)[0] $Entry $false)
                Save-Document $glossary
                Undo-Corrections $glossary
                [IO.File]::ReadAllText("$root/docs/architecture/03-glossario.md") | Should -Be $GlossaryText
                Get-DocumentText $glossary | Should -Be $GlossaryText.TrimEnd("`n")
                $glossary.Changed | Should -BeFalse
            }
            finally { Pop-Location }
        }
    }

    Context "Save-RunProgress" {
        BeforeAll {
            $script:ProgressRoot = Join-Path $UnitRoot "progress-$(New-Guid)"
            New-Item -ItemType Directory -Force -Path "$ProgressRoot/docs/architecture" | Out-Null
            [IO.File]::WriteAllText("$ProgressRoot/docs/architecture/02-vincoli.md", $Section)
            [IO.File]::WriteAllText("$ProgressRoot/docs/architecture/03-glossario.md", "# Glossario`n`n$Entry`n")
        }

        BeforeEach {
            Mock Save-SideStoreFiles { $script:Saved = @{ Files = $Files; Removed = $Removed } }
            $runTargetBranch = 'staging'
            Push-Location $ProgressRoot
            $previousDirectory = [Environment]::CurrentDirectory
            [Environment]::CurrentDirectory = $ProgressRoot
        }

        AfterEach {
            [Environment]::CurrentDirectory = $previousDirectory
            Pop-Location
        }

        It "salva il glossario cambiato insieme al file giudicato, e la voce dopo lo sostituisce" {
            Save-RunProgress @{ input = 'a'; output = 'b'; findings = @() } 'docs/architecture/02-vincoli.md' 'docs/architecture/03-glossario.md' $GlossaryText
            @($Saved.Files.Keys) | Should -Be @('staging/docs/architecture/02-vincoli.md.json', 'staging/docs/architecture/02-vincoli.md', 'staging/docs/architecture/02-vincoli.md.glossary/docs/architecture/03-glossario.md')
            $Saved.Files['staging/docs/architecture/02-vincoli.md.glossary/docs/architecture/03-glossario.md'].FullName | Should -Be (Get-Item 'docs/architecture/03-glossario.md').FullName
            foreach ($path in $Saved.Files.Keys) { $path | Should -Match $Saved.Removed[0] }
            'staging/docs/architecture/02-vincoli.md.bak' | Should -Not -Match $Saved.Removed[0]
        }

        It "non salva il glossario che il giudizio non ha cambiato" {
            Save-RunProgress @{ input = 'a'; output = 'b'; findings = @() } 'docs/architecture/02-vincoli.md' 'docs/architecture/03-glossario.md' "# Glossario`n`n$Entry`n"
            @($Saved.Files.Keys) | Should -Be @('staging/docs/architecture/02-vincoli.md.json', 'staging/docs/architecture/02-vincoli.md')
        }
    }

    Context "Find-SharedJudgement" {
        BeforeAll {
            $script:SharedRoot = Join-Path $UnitRoot "shared-$(New-Guid)"
            $script:Corrected = @{ Section = "# Vincoli`n`nIl servizio rispetta lo SLA (accordo) concordato.`n"; Glossary = "# Glossario`n`n$Entry`n`n**Azure**: il cloud di Microsoft.`n" }
            $script:SharedProfile = @{ RulesKey = 'regole'; Reference = '' }
        }

        BeforeEach {
            New-Item -ItemType Directory -Force -Path "$SharedRoot/docs/architecture" | Out-Null
            [IO.File]::WriteAllText("$SharedRoot/docs/architecture/02-vincoli.md", $Section)
            [IO.File]::WriteAllText("$SharedRoot/docs/architecture/03-glossario.md", $GlossaryText)
            Push-Location $SharedRoot
            # Lo script legge i file con percorsi relativi alla cartella del processo, come nella pipeline.
            $previousDirectory = [Environment]::CurrentDirectory
            [Environment]::CurrentDirectory = $SharedRoot
            $stored = @{ 'staging/docs/architecture/02-vincoli.md' = $Corrected.Section; 'staging/docs/architecture/02-vincoli.md.glossary/docs/architecture/03-glossario.md' = $Corrected.Glossary }
            Mock Get-SharedJudgementBranches { @('staging') }
            Mock Test-SideStoreFile { $stored.ContainsKey($Path) }
            Mock Restore-SideStoreFile { [IO.File]::WriteAllText($Path, $stored["$Folder/$Path"]) }
        }

        AfterEach {
            [Environment]::CurrentDirectory = $previousDirectory
            Pop-Location
        }

        It "riprende dal ramo dei giudizi il file corretto e il glossario cambiato insieme" {
            $output = Get-TextFingerprint ((@($Corrected.Section, 'regole', '', $Corrected.Glossary) -join "`n`0`n"))
            Mock Read-SharedJudgement { @{ input = 'ricevuto'; output = $output; findings = @() } }
            $entry = Find-SharedJudgement @{ Reference = 'ref' } 'docs/architecture/02-vincoli.md' 'ricevuto' $SharedProfile 'docs/architecture/03-glossario.md'
            $entry.output | Should -Be $output
            [IO.File]::ReadAllText('docs/architecture/02-vincoli.md') | Should -Be $Corrected.Section
            [IO.File]::ReadAllText('docs/architecture/03-glossario.md') | Should -Be $Corrected.Glossary
        }

        It "rimette file e glossario come erano se l'impronta ripresa non e' quella del giudizio" {
            Mock Read-SharedJudgement { @{ input = 'ricevuto'; output = 'altra'; findings = @() } }
            Find-SharedJudgement @{ Reference = 'ref' } 'docs/architecture/02-vincoli.md' 'ricevuto' $SharedProfile 'docs/architecture/03-glossario.md' | Should -BeNullOrEmpty
            [IO.File]::ReadAllText('docs/architecture/02-vincoli.md') | Should -Be $Section
            [IO.File]::ReadAllText('docs/architecture/03-glossario.md') | Should -Be $GlossaryText
        }

        It "senza un glossario salvato riprende il solo file" {
            $stored.Remove('staging/docs/architecture/02-vincoli.md.glossary/docs/architecture/03-glossario.md')
            $output = Get-TextFingerprint ((@($Corrected.Section, 'regole', '', $GlossaryText) -join "`n`0`n"))
            Mock Read-SharedJudgement { @{ input = 'ricevuto'; output = $output; findings = @() } }
            (Find-SharedJudgement @{ Reference = 'ref' } 'docs/architecture/02-vincoli.md' 'ricevuto' $SharedProfile 'docs/architecture/03-glossario.md').output | Should -Be $output
            [IO.File]::ReadAllText('docs/architecture/03-glossario.md') | Should -Be $GlossaryText
        }
    }

    Context "Invoke-Insertion e Test-StillViolated, casi di contorno" {
        It "un paragrafo aggiunto al documento si nomina come tale e resta da giudicare" {
            $pair = New-UnitPair
            $result = Invoke-Corrections $pair.Document $pair.Glossary @(New-UnitFinding 2 'SLA' @(New-UnitEdit 'insert' 2 '' 'Lo SLA si misura ogni mese.'))
            @($result.Applied[0].Kinds) | Should -Be @('paragrafo aggiunto')
            (Get-Units $pair.Document)[2].Marked | Should -BeTrue
        }

        It "un tratto scritto che il giro dopo non ritrova, o un rilievo con un tratto che l'unità non ha, lasciano la correzione in violazione" {
            $pair = New-UnitPair
            $correction = (Invoke-Corrections $pair.Document $pair.Glossary @(New-UnitFinding 2 'SLA' @(New-UnitEdit 'replace' 2 'lo SLA' 'lo SLA (accordo)'))).Applied[0]
            [void](Update-Numbering $pair.Document 1)
            Test-StillViolated $correction @(New-UnitFinding 2 'tratto assente' @()) | Should -BeTrue
            Set-UnitText $correction.Unit 'Il servizio rispetta un altro accordo.'
            Test-StillViolated $correction @(New-UnitFinding 2 'accordo' @()) | Should -BeTrue
        }
    }

    Context "Read-GlossaryText" {
        It "senza glossario il testo e' vuoto" {
            Read-GlossaryText '' | Should -Be ''
            Read-GlossaryText (Join-Path $UnitRoot 'assente.md') | Should -Be ''
        }
    }

    Context "Invoke-RunFileReview" {
        BeforeAll {
            $script:ReviewRoot = Join-Path $UnitRoot "review-$(New-Guid)"
            New-Item -ItemType Directory -Force -Path "$ReviewRoot/docs/architecture" | Out-Null
        }

        BeforeEach {
            [IO.File]::WriteAllText("$ReviewRoot/docs/architecture/02-vincoli.md", $Section)
            [IO.File]::WriteAllText("$ReviewRoot/docs/architecture/03-glossario.md", $GlossaryText)
            Push-Location $ReviewRoot
            $previousDirectory = [Environment]::CurrentDirectory
            [Environment]::CurrentDirectory = $ReviewRoot
            Mock Invoke-SectionReview { [IO.File]::WriteAllText('docs/architecture/03-glossario.md', "# Glossario`n`n**SLA**: accordo.`n") }
            Mock Save-RunCheckout { }
            Mock Undo-Corrections { }
            $review = @{ File = Get-Item 'docs/architecture/02-vincoli.md'; Profile = @{ RulesKey = 'regole'; Reference = '' } }
            $fileContext = @{ Remaining = [Collections.Generic.List[object]]::new(); Glossary = 'glossario in memoria' }
        }

        AfterEach {
            [Environment]::CurrentDirectory = $previousDirectory
            Pop-Location
        }

        It "l'impronta dopo il giudizio comprende il glossario che il giudizio ha cambiato" {
            Mock Test-Corrected { $false }
            $entry = Invoke-RunFileReview $review @{} $fileContext 'docs/architecture/02-vincoli.md' 'docs/architecture/03-glossario.md'
            $entry.input | Should -Be (Get-TextFingerprint ((@($Section, 'regole', '', $GlossaryText) -join "`n`0`n")))
            $entry.output | Should -Be (Get-TextFingerprint ((@($Section, 'regole', '', "# Glossario`n`n**SLA**: accordo.`n") -join "`n`0`n")))
        }

        It "le correzioni che rompono i controlli oggettivi si scartano con il glossario in memoria" {
            Mock Test-Corrected { $true }
            Mock Test-ObjectiveChecks { 'controlli falliti' }
            $entry = Invoke-RunFileReview $review @{} $fileContext 'docs/architecture/02-vincoli.md' 'docs/architecture/03-glossario.md'
            Should -Invoke Undo-Corrections -Times 1 -ParameterFilter { $Glossary -eq 'glossario in memoria' }
            $entry.findings | Should -Contain 'correzioni dello stile scartate: i controlli oggettivi falliscono sul testo corretto'
        }
    }

    Context "Get-RunStyleIssues" {
        BeforeEach {
            $script:RunRoot = Join-Path $UnitRoot "run-$(New-Guid)"
            New-Item -ItemType Directory -Force -Path "$RunRoot/docs/architecture" | Out-Null
            [IO.File]::WriteAllText("$RunRoot/docs/architecture/02-vincoli.md", $Section)
            Push-Location $RunRoot
            $previousDirectory = [Environment]::CurrentDirectory
            [Environment]::CurrentDirectory = $RunRoot
            $section = Get-Item 'docs/architecture/02-vincoli.md'
            Mock Read-JudgeSetup { @{ Guide = ''; Rules = @(); Reference = '' } }
            Mock Get-SectionFiles { if ($Directory -eq $docsDirectory) { $section } }
            Mock Get-RunScope { @{} }
            Mock New-DocumentProfile { @{ Rules = @('Niente sigle'); RulesKey = 'regole'; Reference = '' } }
            Mock Update-SideStore { $null }
            Mock Read-SharedJudgementStore { @{} }
            Mock Read-JudgementStores { @(@{ Entries = @{} }) }
            Mock Save-RunCheckout { }
            Mock Get-FileScope { @{ All = $true } }
            Mock Find-SharedJudgement { $null }
            Mock Find-CachedJudgement { $null }
            Mock Invoke-RunFileReview { @{ input = 'prima'; output = 'dopo'; findings = @() } }
            Mock Save-RunProgress { }
            Mock Get-CheckoutJudgements { $Current }
            Mock Write-JudgementCache { }
            Mock Write-RunFindings { }
        }

        AfterEach {
            [Environment]::CurrentDirectory = $previousDirectory
            Pop-Location
        }

        It "un file giudicato dal modello si registra sempre, senza un giudizio incompleto lasciato fuori dalla cache" {
            @(Get-RunStyleIssues).Count | Should -Be 0
            Should -Invoke Invoke-RunFileReview -Times 1 -Exactly
            Should -Invoke Save-RunProgress -Times 1 -Exactly -ParameterFilter { $RelativePath -eq 'docs/architecture/02-vincoli.md' -and $Entry.output -eq 'dopo' }
            Should -Invoke Write-JudgementCache -Times 1 -Exactly -ParameterFilter { $Entries.ContainsKey('docs/architecture/02-vincoli.md') -and -not $Entries['docs/architecture/02-vincoli.md'].ContainsKey('complete') }
        }
    }

    Context "Publish-FileJudgement" {
        It "le correzioni che rompono i controlli oggettivi si scartano con il glossario in memoria" {
            Mock Show-Corrections { $true }
            Mock Test-ObjectiveChecks { 'controlli falliti' }
            Mock Undo-Corrections { }
            $published = Publish-FileJudgement $null 'docs/architecture/02-vincoli.md' @() @() 'glossario in memoria'
            Should -Invoke Undo-Corrections -Times 1 -ParameterFilter { $Glossary -eq 'glossario in memoria' }
            $published.Issue | Should -Be 'controlli falliti'
        }
    }
}
