# SPDX-License-Identifier: Apache-2.0

# Endpoint locale che risponde come l'API delle PR di Azure Repos. Le PR attive sono quelle di
# active.json nella cartella di stato; una PR creata ha id 101 e l'identita' build-identity come autore.
# La lettura di una PR ne restituisce lo stato dalla prima riga di statuses, consumata fino all'ultima che
# resta, e senza il file la PR e' active; le valutazioni delle policy sono quelle di evaluations.json.
# status forza un codice HTTP. Le richieste ricevute restano in request-<n>.json con metodo, URL e corpo.

param([string]$Endpoint, [string]$State)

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
    $count++
    $request = [ordered]@{ method = $context.Request.HttpMethod; url = $context.Request.RawUrl; body = if ($body) { $body | ConvertFrom-Json } else { $null } }
    [IO.File]::WriteAllText((Join-Path $State "request-$count.json"), ($request | ConvertTo-Json -Depth 10))

    $statusFile = Join-Path $State 'status'
    $status = if (Test-Path $statusFile) { [int](Get-Content -Raw $statusFile) } else { 200 }
    $path = $context.Request.Url.AbsolutePath
    $pullRequestId = [regex]::Match($path, '/pullrequests/(\d+)$').Groups[1].Value
    $payload = switch ($context.Request.HttpMethod) {
        { $_ -eq 'GET' -and $pullRequestId } {
            $statusesFile = Join-Path $State 'statuses'
            $statuses = @(if (Test-Path $statusesFile) { Get-Content $statusesFile } else { 'active' })
            if ($statuses.Count -gt 1) { [IO.File]::WriteAllLines($statusesFile, [string[]]@($statuses | Select-Object -Skip 1)) }
            @{ pullRequestId = [int]$pullRequestId; status = $statuses[0]; repository = @{ project = @{ id = 'project-id' } } } | ConvertTo-Json -Depth 4 -Compress
            break
        }
        { $_ -eq 'GET' -and $path.EndsWith('/policy/evaluations') } {
            $evaluationsFile = Join-Path $State 'evaluations.json'
            $evaluations = @(if (Test-Path $evaluationsFile) { Get-Content -Raw $evaluationsFile | ConvertFrom-Json })
            @{ value = $evaluations; count = $evaluations.Count } | ConvertTo-Json -Depth 8 -Compress
            break
        }
        'GET' {
            $activeFile = Join-Path $State 'active.json'
            $active = if (Test-Path $activeFile) { @(Get-Content -Raw $activeFile | ConvertFrom-Json) } else { @() }
            @{ value = $active; count = $active.Count } | ConvertTo-Json -Depth 6 -Compress
        }
        'POST' { @{ pullRequestId = 101; createdBy = @{ id = 'build-identity' } } | ConvertTo-Json -Compress }
        default { '{}' }
    }
    if ($status -ne 200) { $payload = '{"message":"errore di prova"}' }
    $bytes = [Text.Encoding]::UTF8.GetBytes($payload)
    $context.Response.StatusCode = $status
    $context.Response.ContentType = 'application/json'
    $context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $context.Response.Close()
}
$listener.Stop()
