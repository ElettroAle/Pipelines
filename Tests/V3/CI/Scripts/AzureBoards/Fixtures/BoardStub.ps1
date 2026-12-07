# SPDX-License-Identifier: Apache-2.0

# Board locale con stato per i test dei work item per causa. I work item vivono in workitems.json: la creazione
# (POST .../wit/workitems/$<tipo>) ne aggiunge uno con id da 5001, la modifica (PATCH .../wit/workitems/<id>) cambia
# stato e accoda i commenti di System.History, la query WIQL (POST .../wit/wiql) restituisce quelli del tipo, con il
# tag della query o con il titolo che contiene il testo della query, e con uno stato diverso da quelli esclusi; la
# lettura di piu' work item (GET .../wit/workitems?ids=) ne restituisce id e titolo, e la modifica ne cambia anche il
# titolo. La timeline di una build (GET .../build/builds/<id>/timeline) e' timeline.json. failing forza un errore 500 a ogni richiesta. Ogni richiesta
# resta in request-<n>.json con metodo, percorso e corpo.

function Start-BoardStub {
    $state = Join-Path ([IO.Path]::GetTempPath()) "pester-board-$(New-Guid)"
    New-Item -ItemType Directory -Path $state | Out-Null
    $probe = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $probe.Start(); $port = $probe.LocalEndpoint.Port; $probe.Stop()
    $endpoint = "http://127.0.0.1:$port"
    $job = Start-ThreadJob -ArgumentList $endpoint, $state -ScriptBlock {
        param($Endpoint, $State)
        function Read-State([string]$Name, $Default) {
            $path = Join-Path $State $Name
            if (-not (Test-Path $path)) { return $Default }
            return Get-Content -Raw $path | ConvertFrom-Json -AsHashtable
        }
        function Save-State([string]$Name, $Value) {
            [IO.File]::WriteAllText((Join-Path $State $Name), (ConvertTo-Json -InputObject $Value -Depth 10))
        }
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
            $method = $context.Request.HttpMethod
            $count = @(Get-ChildItem $State -Filter 'request-*.json').Count + 1
            [IO.File]::WriteAllText((Join-Path $State "request-$count.json"), ([ordered]@{ method = $method; path = $path; body = $body } | ConvertTo-Json -Depth 5))
            $items = @(Read-State 'workitems.json' @())
            $status = 200
            $payload = @{}
            if (Test-Path (Join-Path $State 'failing')) { $status = 500; $payload = @{ message = 'board non disponibile' } }
            elseif ($method -eq 'POST' -and $path -match '/_apis/wit/wiql$') {
                $query = ($body | ConvertFrom-Json).query
                $type = [regex]::Match($query, "\[System\.WorkItemType\] = '([^']*)'").Groups[1].Value
                $tag = [regex]::Match($query, "\[System\.Tags\] CONTAINS '([^']*)'").Groups[1].Value
                $excluded = @([regex]::Matches($query, "\[System\.State\] <> '([^']*)'") | ForEach-Object { $_.Groups[1].Value })
                $title = [regex]::Match($query, "\[System\.Title\] CONTAINS '([^']*)'").Groups[1].Value.Replace("''", "'")
                $found = @($items | Where-Object { $_.type -eq $type -and (@($_.tags) -contains $tag -or ($title -and "$($_.title)".Contains($title))) -and $excluded -notcontains $_.state })
                $payload = @{ workItems = @($found | ForEach-Object { @{ id = $_.id } }) }
            }
            elseif ($method -eq 'POST' -and $path -match '/_apis/wit/workitems/\$(.+)$') {
                $type = $Matches[1]
                $operations = @($body | ConvertFrom-Json)
                $field = { param($name) ($operations | Where-Object path -EQ "/fields/$name").value }
                $id = 5001 + $items.Count
                $items += @{
                    id = $id; type = $type; state = 'New'; title = (& $field 'System.Title'); repro = (& $field 'Microsoft.VSTS.TCM.ReproSteps')
                    area = (& $field 'System.AreaPath'); tags = @("$(& $field 'System.Tags')" -split ';\s*' | Where-Object { $_ }); comments = @()
                }
                Save-State 'workitems.json' @($items)
                $payload = @{ id = $id }
            }
            elseif ($method -eq 'PATCH' -and $path -match '/_apis/wit/workitems/(\d+)$') {
                $id = [int]$Matches[1]
                $item = $items | Where-Object id -EQ $id
                foreach ($operation in @($body | ConvertFrom-Json)) {
                    if ($operation.path -eq '/fields/System.State') { $item.state = $operation.value }
                    if ($operation.path -eq '/fields/System.Title') { $item.title = $operation.value }
                    if ($operation.path -eq '/fields/System.History') { $item.comments = @($item.comments) + $operation.value }
                }
                Save-State 'workitems.json' @($items)
                $payload = @{ id = $id }
            }
            elseif ($method -eq 'GET' -and $path -match '/_apis/wit/workitems$') {
                $ids = @([regex]::Match($context.Request.Url.Query, '[?&]ids=([^&]*)').Groups[1].Value -split ',' | Where-Object { $_ } | ForEach-Object { [int]$_ })
                $payload = @{ value = @($items | Where-Object { $ids -contains $_.id } | ForEach-Object { @{ id = $_.id; fields = @{ 'System.Title' = "$($_.title)" } } }) }
            }
            elseif ($method -eq 'GET' -and $path -match '/_apis/build/builds/\d+/timeline$') { $payload = Read-State 'timeline.json' @{ records = @() } }
            else { $status = 404; $payload = @{ message = "no route for $method $path" } }
            $bytes = [Text.Encoding]::UTF8.GetBytes(($payload | ConvertTo-Json -Depth 10 -Compress))
            $context.Response.StatusCode = $status
            $context.Response.ContentType = 'application/json'
            $context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
            $context.Response.Close()
        }
        $listener.Stop()
    }
    $ready = Join-Path $state 'ready'
    $deadline = [DateTime]::UtcNow.AddSeconds(30)
    while (-not (Test-Path $ready)) {
        if ($job.State -eq 'Failed' -or [DateTime]::UtcNow -gt $deadline) { throw "board locale non avviata: $($job | Receive-Job -ErrorAction SilentlyContinue)" }
        Start-Sleep -Milliseconds 50
    }
    return @{ Endpoint = $endpoint; State = $state; Job = $job }
}

function Stop-BoardStub($Stub) {
    New-Item -ItemType File -Path (Join-Path $Stub.State 'stop') -Force | Out-Null
    $Stub.Job | Wait-Job -Timeout 10 | Out-Null
    $Stub.Job | Remove-Job -Force
    Remove-Item -Recurse -Force $Stub.State -ErrorAction SilentlyContinue
}

function Reset-BoardStub($Stub, [object[]]$WorkItems = @(), [switch]$Failing) {
    Get-ChildItem $Stub.State -File | Where-Object Name -NE 'ready' | Remove-Item -Force
    [IO.File]::WriteAllText((Join-Path $Stub.State 'workitems.json'), (ConvertTo-Json -InputObject @($WorkItems) -Depth 10))
    if ($Failing) { New-Item -ItemType File -Path (Join-Path $Stub.State 'failing') | Out-Null }
}

# La timeline di una build con i passi dati: @{ Name; Result; Finish; Errors = @('...') }.
function Set-BoardTimeline($Stub, [object[]]$Steps) {
    $order = 0
    $records = @($Steps | ForEach-Object {
            $order++
            @{
                type = 'Task'; name = $_.Name; result = $_.Result; order = $order; finishTime = $_.Finish
                issues = @(@($_.Errors) | Where-Object { $_ } | ForEach-Object { @{ type = 'error'; message = $_ } })
            }
        })
    [IO.File]::WriteAllText((Join-Path $Stub.State 'timeline.json'), (ConvertTo-Json -InputObject @{ records = $records } -Depth 10))
}

function Get-BoardWorkItems($Stub) {
    $path = Join-Path $Stub.State 'workitems.json'
    if (-not (Test-Path $path)) { return @() }
    return @(Get-Content -Raw $path | ConvertFrom-Json)
}

function Get-BoardRequests($Stub) {
    return @(Get-ChildItem $Stub.State -Filter 'request-*.json' | Sort-Object { [int]($_.BaseName -replace '\D', '') } | ForEach-Object {
            $request = Get-Content -Raw $_.FullName | ConvertFrom-Json
            [pscustomobject]@{ Method = $request.method; Path = $request.path; Body = $request.body }
        })
}
