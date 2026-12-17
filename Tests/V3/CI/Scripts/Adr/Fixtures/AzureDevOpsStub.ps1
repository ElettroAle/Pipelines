# SPDX-License-Identifier: Apache-2.0

# Endpoint locale dell'API di Azure DevOps per i test della registrazione delle decisioni. Le risposte
# stanno in routes.json, una voce "METODO /percorso" (percorso decodificato, senza query) con status e
# body; una richiesta senza voce riceve 404. Ogni richiesta resta in request-<n>.json con metodo,
# percorso, query e corpo. Set-AzureDevOpsRoutes sostituisce le voci e azzera le richieste. La voce "board"
# tiene lo stato dei work item dei rifiuti per le richieste che nessuna voce copre: la query WIQL li ritrova per
# tipo, tag o testo del titolo e stato, la lettura di piu' work item ne restituisce i titoli, la creazione ne
# aggiunge uno con l'id successivo e la modifica ne cambia stato, titolo e commenti.

function Start-AzureDevOpsStub {
    $state = Join-Path ([IO.Path]::GetTempPath()) "pester-azure-devops-$(New-Guid)"
    New-Item -ItemType Directory -Path $state | Out-Null
    [IO.File]::WriteAllText((Join-Path $state 'routes.json'), '{}')
    $probe = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $probe.Start(); $port = $probe.LocalEndpoint.Port; $probe.Stop()
    $endpoint = "http://127.0.0.1:$port"
    $job = Start-ThreadJob -ArgumentList $endpoint, $state -ScriptBlock {
        param($Endpoint, $State)
        $listener = [Net.HttpListener]::new()
        $listener.Prefixes.Add("$Endpoint/")
        $listener.Start()
        New-Item -ItemType File -Path (Join-Path $State 'ready') | Out-Null
        $stopFile = Join-Path $State 'stop'
        while (-not (Test-Path $stopFile)) {
            $pending = $listener.GetContextAsync()
            while (-not $pending.Wait(200)) { if (Test-Path $stopFile) { break } }
            if (-not $pending.IsCompleted) { break }
            $context = $pending.Result
            $reader = [IO.StreamReader]::new($context.Request.InputStream, [Text.Encoding]::UTF8)
            $body = $reader.ReadToEnd()
            $path = [uri]::UnescapeDataString($context.Request.Url.AbsolutePath)
            $count = @(Get-ChildItem $State -Filter 'request-*.json').Count + 1
            $request = [ordered]@{ method = $context.Request.HttpMethod; path = $path; query = $context.Request.Url.Query; body = $body }
            [IO.File]::WriteAllText((Join-Path $State "request-$count.json"), ($request | ConvertTo-Json -Depth 5))
            $routesFile = Join-Path $State 'routes.json'
            $routes = Get-Content -Raw $routesFile | ConvertFrom-Json -AsHashtable
            $method = $context.Request.HttpMethod
            $route = $routes["$method $path"]
            $board = $routes['board']
            if (-not $route -and $board) {
                $items = @($board.items | Where-Object { $_ })
                if ($method -eq 'POST' -and $path -match '/_apis/wit/wiql$') {
                    $query = ($body | ConvertFrom-Json).query
                    $type = [regex]::Match($query, "\[System\.WorkItemType\] = '([^']*)'").Groups[1].Value
                    $tag = [regex]::Match($query, "\[System\.Tags\] CONTAINS '([^']*)'").Groups[1].Value
                    $title = [regex]::Match($query, "\[System\.Title\] CONTAINS '([^']*)'").Groups[1].Value.Replace("''", "'")
                    $excluded = @([regex]::Matches($query, "\[System\.State\] <> '([^']*)'") | ForEach-Object { $_.Groups[1].Value })
                    $found = @($items | Where-Object { $_.type -eq $type -and (($tag -and @($_.tags) -contains $tag) -or ($title -and "$($_.title)".Contains($title))) -and $excluded -notcontains $_.state })
                    $route = @{ status = 200; body = @{ workItems = @($found | Sort-Object { $_.id } | ForEach-Object { @{ id = $_.id } }) } }
                }
                elseif ($method -eq 'GET' -and $path -match '/_apis/wit/workitems$') {
                    $ids = @([regex]::Match($context.Request.Url.Query, '[?&]ids=([^&]*)').Groups[1].Value -split ',' | Where-Object { $_ } | ForEach-Object { [int]$_ })
                    $route = @{ status = 200; body = @{ value = @($items | Where-Object { $ids -contains $_.id } | ForEach-Object { @{ id = $_.id; fields = @{ 'System.Title' = "$($_.title)" } } }) } }
                }
                elseif ($method -eq 'POST' -and $path -match '/_apis/wit/workitems/\$(.+)$') {
                    $operations = @($body | ConvertFrom-Json)
                    $field = { param($name) ($operations | Where-Object path -EQ "/fields/$name").value }
                    $id = [int]$board.next
                    $board.next = $id + 1
                    $board.items = @($items) + @(@{ id = $id; type = $Matches[1]; state = 'New'; title = (& $field 'System.Title'); tags = @("$(& $field 'System.Tags')" -split ';\s*' | Where-Object { $_ }); comments = @() })
                    [IO.File]::WriteAllText($routesFile, (ConvertTo-Json -InputObject $routes -Depth 20))
                    $route = @{ status = 200; body = @{ id = $id } }
                }
                elseif ($method -eq 'PATCH' -and $path -match '/_apis/wit/workitems/(\d+)$') {
                    $target = [int]$Matches[1]
                    $item = $items | Where-Object { $_.id -eq $target } | Select-Object -First 1
                    if ($item) {
                        foreach ($operation in @($body | ConvertFrom-Json)) {
                            if ($operation.path -eq '/fields/System.State') { $item.state = $operation.value }
                            if ($operation.path -eq '/fields/System.Title') { $item.title = $operation.value }
                            if ($operation.path -eq '/fields/System.History') { $item.comments = @($item.comments) + $operation.value }
                        }
                        [IO.File]::WriteAllText($routesFile, (ConvertTo-Json -InputObject $routes -Depth 20))
                        $route = @{ status = 200; body = @{ id = $target } }
                    }
                }
            }
            if (-not $route) { $route = @{ status = 404; body = @{ message = "no route for $method $path" } } }
            $payload = $route.body | ConvertTo-Json -Depth 20 -Compress
            $bytes = [Text.Encoding]::UTF8.GetBytes($payload)
            $context.Response.StatusCode = [int]$route.status
            $context.Response.ContentType = 'application/json'
            $context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
            $context.Response.Close()
        }
        $listener.Stop()
    }
    $ready = Join-Path $state 'ready'
    $deadline = [DateTime]::UtcNow.AddSeconds(30)
    while (-not (Test-Path $ready)) {
        if ($job.State -eq 'Failed' -or [DateTime]::UtcNow -gt $deadline) { throw "endpoint di Azure DevOps non avviato: $($job | Receive-Job -ErrorAction SilentlyContinue)" }
        Start-Sleep -Milliseconds 50
    }
    return @{ Endpoint = $endpoint; State = $state; Job = $job }
}

function Stop-AzureDevOpsStub($Stub) {
    New-Item -ItemType File -Path (Join-Path $Stub.State 'stop') -Force | Out-Null
    $Stub.Job | Wait-Job -Timeout 10 | Out-Null
    $Stub.Job | Remove-Job -Force
    Remove-Item -Recurse -Force $Stub.State -ErrorAction SilentlyContinue
}

function Set-AzureDevOpsRoutes($Stub, [hashtable]$Routes) {
    Get-ChildItem $Stub.State -Filter 'request-*.json' | Remove-Item -Force
    [IO.File]::WriteAllText((Join-Path $Stub.State 'routes.json'), (ConvertTo-Json -InputObject $Routes -Depth 20))
}

function Get-AzureDevOpsRequests($Stub) {
    return @(Get-ChildItem $Stub.State -Filter 'request-*.json' | Sort-Object { [int]($_.BaseName -replace '\D', '') } | ForEach-Object {
            $request = Get-Content -Raw $_.FullName | ConvertFrom-Json
            [pscustomobject]@{ Method = $request.method; Path = $request.path; Query = $request.query; Body = $request.body }
        })
}

# I work item dei rifiuti della board locale, come li ha la voce "board": id, tipo, stato, titolo, tag e commenti.
function Get-AzureDevOpsBoard($Stub) {
    $routes = Get-Content -Raw (Join-Path $Stub.State 'routes.json') | ConvertFrom-Json
    return @($routes.board.items)
}

# Le voci di una board e dei suoi repository sorgente, descritti per integrazione:
#   Integrations: @{ Repository; Id; Closed; Target; Source; DevelopmentBranch; Merged = @(@{ Id; WorkItems; Target; Source; Closed }) }
#     senza DevelopmentBranch la PR va nel ramo Target (main di default) e porta i suoi WorkItems; Source e' il ramo
#     sorgente, di default il ramo di sviluppo per una promozione e un ramo di lavoro per le altre PR
#   WorkItems: @{ <id> = @{ Type; Title; Description; Format; PullRequests } }, PullRequests le PR collegate al Task:
#     il numero di una PR delle integrazioni o di PullRequests, oppure @{ Id; Repository } per una PR di un altro repository
#   PullRequests: le PR lette per numero oltre a quelle delle integrazioni, @{ Id; Repository; Target; Source; Closed; Status }
#   Repositories: i repository sorgente senza integrazioni, con l'elenco delle PR vuoto
#   OpenWorkItems: i work item dei rifiuti gia' sulla board, @{ Id; Title; Tags; State } oppure il solo id
function New-AzureDevOpsRoutes([string]$Project, [object[]]$Integrations, [hashtable]$WorkItems, [string[]]$Repositories = @(), [int]$NextWorkItem = 9001, [object[]]$OpenWorkItems = @(), [object[]]$PullRequests = @()) {
    $routes = @{ "GET /$Project/_apis/git/repositories" = @{ status = 200; body = @{ value = @() } } }
    foreach ($repository in $Repositories) { $routes["GET /$Project/_apis/git/repositories/$repository/pullrequests"] = @{ status = 200; body = @{ value = @() } } }
    foreach ($group in ($Integrations | Group-Object { $_.Repository })) {
        $repository = $group.Name
        $routes["GET /$Project/_apis/git/repositories/$repository/pullrequests"] = @{ status = 200; body = @{ value = @($group.Group | ForEach-Object {
                        @{ pullRequestId = $_.Id; closedDate = $_.Closed; status = 'completed'; sourceRefName = "refs/heads/$(Get-IntegrationSource $_)"; targetRefName = "refs/heads/$(Get-IntegrationTarget $_)"; repository = @{ name = $repository } }
                    }) }
        }
        foreach ($integration in $group.Group) {
            $routes["GET /$Project/_apis/git/pullrequests/$($integration.Id)"] = @{ status = 200; body = @{ pullRequestId = $integration.Id; status = 'completed'; closedDate = $integration.Closed; sourceRefName = "refs/heads/$(Get-IntegrationSource $integration)"; targetRefName = "refs/heads/$(Get-IntegrationTarget $integration)"; repository = @{ name = $repository } } }
            if (-not $integration.DevelopmentBranch) {
                $routes["GET /$Project/_apis/git/repositories/$repository/pullRequests/$($integration.Id)/workitems"] = @{ status = 200; body = @{ value = @($integration.WorkItems | ForEach-Object { @{ id = "$_" } }) } }
                continue
            }
            $routes["GET /$Project/_apis/git/repositories/$repository/pullRequests/$($integration.Id)/commits"] = @{ status = 200; body = @{ value = @($integration.Merged | ForEach-Object {
                            @{ commitId = "$($_.Id)"; comment = "Merged PR $($_.Id): lavoro $($_.Id)" }
                        }) + @(@{ commitId = 'feature'; comment = 'feat: un commit del lavoro' })
                }
            }
            foreach ($merged in $integration.Merged) {
                $target = if ($merged.Target) { $merged.Target } else { $integration.DevelopmentBranch }
                $closed = if ($merged.Closed) { $merged.Closed } else { ([DateTimeOffset]$integration.Closed).AddDays(-1).ToString('o') }
                $routes["GET /$Project/_apis/git/pullrequests/$($merged.Id)"] = @{ status = 200; body = @{ pullRequestId = $merged.Id; status = 'completed'; closedDate = $closed; sourceRefName = "refs/heads/$(Get-IntegrationSource $merged)"; targetRefName = "refs/heads/$target"; repository = @{ name = $repository } } }
                $routes["GET /$Project/_apis/git/repositories/$repository/pullRequests/$($merged.Id)/workitems"] = @{ status = 200; body = @{ value = @($merged.WorkItems | ForEach-Object { @{ id = "$_" } }) } }
            }
        }
    }
    foreach ($pullRequest in $PullRequests) {
        $status = if ($pullRequest.Status) { $pullRequest.Status } else { 'completed' }
        $routes["GET /$Project/_apis/git/pullrequests/$($pullRequest.Id)"] = @{ status = 200; body = @{ pullRequestId = $pullRequest.Id; status = $status; closedDate = $pullRequest.Closed; sourceRefName = "refs/heads/$(Get-IntegrationSource $pullRequest)"; targetRefName = "refs/heads/$($pullRequest.Target)"; repository = @{ name = $pullRequest.Repository } } }
    }
    $repositoryOf = @{}
    foreach ($integration in $Integrations) {
        $repositoryOf[[int]$integration.Id] = $integration.Repository
        foreach ($merged in @($integration.Merged | Where-Object { $_ })) { $repositoryOf[[int]$merged.Id] = $integration.Repository }
    }
    foreach ($pullRequest in $PullRequests) { $repositoryOf[[int]$pullRequest.Id] = $pullRequest.Repository }
    $names = @(@($Repositories) + @($repositoryOf.Values) | Where-Object { $_ } | Sort-Object -Unique)
    $routes["GET /$Project/_apis/git/repositories"] = @{ status = 200; body = @{ value = @($names | ForEach-Object { @{ id = Get-RepositoryId $_; name = $_ } }) } }
    foreach ($id in $WorkItems.Keys) {
        $item = $WorkItems[$id]
        $type = if ($item.Type) { $item.Type } else { 'Task' }
        $format = if ($item.Format) { $item.Format } else { 'markdown' }
        $relations = @(@($item.PullRequests) | Where-Object { $_ } | ForEach-Object {
                $link = if ($_ -is [hashtable]) { $_ } else { @{ Id = [int]$_; Repository = $repositoryOf[[int]$_] } }
                @{ rel = 'ArtifactLink'; url = "vstfs:///Git/PullRequestId/progetto-guid%2F$(Get-RepositoryId $link.Repository)%2F$($link.Id)"; attributes = @{ name = 'Pull Request' } }
            }) + @(@{ rel = 'System.LinkTypes.Hierarchy-Reverse'; url = 'http://board/_apis/wit/workItems/1'; attributes = @{ name = 'Parent' } })
        $routes["GET /$Project/_apis/wit/workitems/$id"] = @{ status = 200; body = @{
                id = [int]$id; fields = @{ 'System.WorkItemType' = $type; 'System.Title' = "$($item.Title)"; 'System.Description' = "$($item.Description)" }
                multilineFieldsFormat = @{ 'System.Description' = $format }
                relations = $relations
            }
        }
    }
    $items = @($OpenWorkItems | ForEach-Object {
            $open = if ($_ -is [hashtable]) { $_ } else { @{ Id = [int]$_ } }
            $state = if ($open.State) { $open.State } else { 'Active' }
            @{ id = [int]$open.Id; type = 'Bug'; state = $state; title = "$($open.Title)"; tags = @(@($open.Tags) | Where-Object { $_ }); comments = @() }
        })
    $routes['board'] = @{ next = $NextWorkItem; items = $items }
    return $routes
}

# L'id di un repository, stabile per nome come un GUID di Azure Repos.
function Get-RepositoryId([string]$Name) {
    return [guid]::new([Security.Cryptography.MD5]::HashData([Text.Encoding]::UTF8.GetBytes("$Name"))).ToString()
}

function Get-IntegrationTarget($Integration) {
    if ($Integration.Target) { return $Integration.Target }
    return 'main'
}

function Get-IntegrationSource($PullRequest) {
    if ($PullRequest.Source) { return $PullRequest.Source }
    if ($PullRequest.DevelopmentBranch) { return $PullRequest.DevelopmentBranch }
    return "feature/$($PullRequest.Id)"
}
