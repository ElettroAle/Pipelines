# Test Suite — Azure DevOps Pipeline Templates

Suite di test a 2 livelli per verificare la correttezza dei template V3 prima di ogni PR.
I livelli 1 e 2 girano interamente su GitHub Actions senza bisogno di Azure DevOps.

---

## Struttura

```
Tests/
├── Static/                     # Livello 1: analisi statica YAML di V3 e V4
│   ├── .yamllint.yaml          # Config yamllint
│   ├── requirements.txt        # Dipendenze Python
│   ├── check-references.py     # Verifica che ogni template: esista su disco
│   ├── check-parameters.py     # Verifica contratti parametri (unknown + required)
│   └── check-spdx.py           # Verifica l'header SPDX di ogni file sorgente
└── V3/
    ├── CI/Scripts/             # Livello 2: unit test PowerShell (Pester), stesso albero di V3/CI/Scripts
    │   ├── Common/             # MarkdownText.Tests.ps1
    │   │   └── Fixtures/Documentation/  # Documento valido e template arc42 italiano ufficiale, usati dai test della documentazione
    │   ├── Adr/                # Test-AdrCorpus, Test-DecisionClasses, Repair-DecisionClasses, TaskDecision
    │   ├── Arc42/              # Test-Arc42Document, Publish-Arc42Wiki, PlantUml
    │   ├── AzureBoards/        # Test-PullRequestSources, PullRequestSourcesTemplates
    │   ├── AzureRepos/         # Publish-PullRequest
    │   │   └── Fixtures/       # Endpoint locale dell'API delle PR e delle valutazioni delle policy di Azure Repos
    │   │   └── Fixtures/       # Letture di un Word e di un PDF di Chrome: titoli numerati, indice, testo, link, immagini
    │   ├── Pandoc/             # Pandoc
    │   ├── Browser/            # Browser
    │   ├── C4/                 # Lettori, testo, scrittore e verifica del modello C4
    │   │   └── Fixtures/       # Repository sorgente finti, lettore del consumer, finto modello del testo
    │   ├── Mermaid/            # Test-MermaidDiagrams, Test-DiagramFlows, Sync-DiagramLabels, Repair-DiagramFlows
    │   ├── Documentation/      # Test-Documentation, Test-DocumentationStyle, Update-Documentation, DocumentSources
    │   ├── LanguageModel/      # LanguageModel, Foundry, Anthropic
    │   │   └── Fixtures/       # Endpoint finto di un fornitore, Azure CLI finta che segna se viene chiamata
    │   ├── Reference/          # Publish-Reference, ReferenceLinks, ReferenceSources, ReferenceTemplates, Test-ReferenceDescriptions
    │   │   └── Fixtures/       # Moduli Terraform, specifiche OpenAPI e Taskfile finti, wiki locale
    │   ├── Release/            # GitCliff, Set-Versioning, Verify-SemVer, New-ReleaseNotes, Test-PublishedArtifact
    │   │   └── Fixtures/       # valid-commits.txt, invalid-commits.txt, usati da Verify-SemVer.Tests
    │   └── ScenarioCoverage/   # ScenarioCoverage.Tests.ps1
    │       └── Fixtures/       # .feature + Cucumber Messages reali (Reqnroll 3.3.4), Green/ e Red/
    └── Preview/                # Livello 3: pipeline ADO per az pipelines run --preview
        ├── quality-dotNet.yaml
        └── publish-dotNet.yaml
```

---

## Livello 1 — Static Analysis

### Prerequisiti
- Python 3.12+
- `pip install -r Tests/Static/requirements.txt`

### Esecuzione locale

```bash
# Da root del repo

# 1. YAML Lint su tutta V3/
yamllint -c Tests/Static/.yamllint.yaml V3/ V4/

# 2. Verifica che ogni 'template: path/file.yaml' esista su disco
python Tests/Static/check-references.py

# 3. Verifica contratti parametri (nomi passati ⊆ nomi definiti)
python Tests/Static/check-parameters.py
```

### Cosa controlla

| Check | Cosa trova |
|---|---|
| `yamllint` | Sintassi YAML invalida, tab, trailing spaces, linee troppo lunghe |
| `check-references.py` | `template: path/che/non/esiste.yaml` |
| `check-parameters.py` | Parametri passati a un template che non li accetta (typo, rename) |

---

## Livello 2 — Script Unit Tests (Pester)

### Prerequisiti
- PowerShell 7+
- Pester 5+: `Install-Module -Name Pester -MinimumVersion 5.0.0 -Force -Scope CurrentUser`
- `git` installato e disponibile nel PATH
- .NET SDK 10+ (solo per `ScenarioCoverage.Tests.ps1`: lo script è una file-based app, `dotnet run` scarica il pacchetto `Gherkin` da nuget.org)

### Esecuzione locale

```powershell
# Da root del repo
Invoke-Pester Tests/V3/CI/Scripts/ -Output Detailed
```

Per eseguire solo un file:
```powershell
Invoke-Pester Tests/V3/CI/Scripts/Release/Verify-SemVer.Tests.ps1 -Output Detailed
```

### Cosa controlla

#### `Set-Versioning.Tests.ps1` (4 suite, ~15 test)

| Suite | Scenario testato |
|---|---|
| `REQUIRE_TAG=false` | Prerelease `{prossima versione}-dev.{BuildId}` senza tag, `PRERELEASE_LABEL`, patch successiva se HEAD è sul tag, `assemblyVersion` numerico |
| `REQUIRE_TAG=true, incremento` | `fix:`→patch, `feat:`→minor, `feat!:`→major; nessun tag→prima release `0.1.0` (`initial_tag`) |
| `REQUIRE_TAG=true, HEAD=tag` | Nessun incremento se il tree è identico all'ultimo tag |
| Scope e breaking | `fix(scope):`→patch, `feat(scope):`→minor, `feat(scope)!:`/`fix!:`/`BREAKING CHANGE:`→major, `chore(scope):` e messaggi liberi→patch |
| Incremento più alto | Tra i commit dall'ultimo tag vince il più alto: `feat:` poi `fix:` → minor, `feat!:` poi `fix:` → major |
| Versione nel run di publish | Build number uguale alla versione calcolata (rilascio, rilascio senza modifiche, prerelease); tag `release` solo sulle publish di rilascio |
| Prefisso ADO | `Merged PR <id>: <titolo convenzionale>` (messaggio di default di Azure DevOps, anche in squash) riconosciuto come il titolo senza prefisso |
| Sanitizzazione PROJECT_NAME | Punti→trattini, lowercase |

Ogni test crea un repository git reale con un **bare repo locale come fake remote** (`git init --bare`), così `git push origin <tag>` funziona senza rete.

#### `Verify-SemVer.Tests.ps1`

| Suite | Scenario testato |
|---|---|
| Branch protetti (main, staging) | Tipi ammessi da `cliff.toml` accettati, tipi ignoti e messaggi liberi rifiutati; merge commit (usa `--no-merges`) |
| Branch non protetti | Check skippato su `dev`, `feature/x`, ecc. |
| `ADDITIONAL_TAG_BRANCHES` | Branch extra protetti via env var |
| Titolo della PR | `PR_TITLE` validato come `Merged PR <id>: <titolo>` al posto dell'ultimo commit, HEAD invariato, `GATED_BRANCHES` |
| `GATE_MODE` | `warn` (warning + SucceededWithIssues), `off`, `enforce` di default |
| Avviso sui Conventional Commits di una PR | Sul merge ref della PR: nessun avviso se il titolo o almeno un commit è convenzionale (squash, promozione, back-merge), avviso con l'elenco dei messaggi valutati se nessuno lo è |
| Gate bloccante per default | Con i default letti dai tre template di quality GitFlow la PR senza messaggi convenzionali fallisce verso `dev`, `staging` e `main`, passa verso un ramo non gated; `warn` scelto dal consumer avvisa senza fallire; lo script senza `GATED_BRANCHES` protegge gli stessi rami |

#### `GitCliff.Tests.ps1`

Il binario scaricato risponde con la versione fissata e non dipende da runtime assenti sugli agent: su Windows nessun
`VCRUNTIME*.dll`/`MSVCP*.dll` importato (i runner GitHub hanno il Visual C++ Redistributable, un agent qualunque puo' non averlo), su Linux
nessun loader dinamico `ld-linux`. La cache è separata per archivio.

#### `New-ReleaseNotes.Tests.ps1`

| Suite | Scenario testato |
|---|---|
| Contenuto | Gruppi per tipo con scope e PR, messaggi liberi in "Altre modifiche", range dal tag del primo parent con salto dei merge |
| Pubblicazione | Upload nel summary, wiki non toccato fuori da main, errore di generazione che non ferma il publish |
| Collegamenti nelle note di rilascio | Ogni voce con link al commit e alla PR che lo ha integrato (merge o squash, mai la PR di promozione), work item della PR letti da un'API locale finta, note pubblicate anche se l'API non risponde, link GitHub |
| Note di rilascio del repository AI | Su un wiki locale finto: la prima publish crea la sezione della versione, la seconda publish della stessa versione (Engine e Worker) non la duplica |

#### `Test-PublishedArtifact.Tests.ps1`

L'API Build è un HttpListener locale con gli artifact della run in memoria.

| Suite | Scenario testato |
|---|---|
| Rerun dello stage di publish con artifact già pubblicato | Rerun dopo un caricamento riuscito: upload saltato e dichiarato nel log; prima esecuzione: upload; API in errore: upload con warning |
| Interrogazione dell'API | Artifact della run corrente con il token della pipeline, nome esatto, step mai fallito |

#### `Test-AdrCorpus.Tests.ps1`

Ogni test costruisce un repository con un bare repo come origin: il corpus di partenza su `main`, la PR su un ramo.

| Suite | Scenario testato |
|---|---|
| Verifica del corpus delle decisioni architetturali | Decisione ben formata; stato non ammesso, numero duplicato, sezione mancante, sostituzione non reciproca; ADR accepted riscritto e sostituito; diagramma cambiato con una versione nuova, modifica non versionata, esito cambiato; modalità `warn` |
| Regole del corpus | ADR accepted eliminato, ADR senza versione alla versione 1, versione senza la sua voce, versione non intera, versione più bassa, ADR proposed riscrivibile, superseded-by verso una decisione inesistente, file senza frontmatter, file non numerati ignorati, run fuori da una PR, modalità `off`, una segnalazione per difetto |

#### `Test-DecisionClasses.Tests.ps1`

Richiede Node.js, come `Test-MermaidDiagrams.Tests.ps1`. Ogni scenario scrive una decisione che governa le classi di un
repository .NET finto con il suo diagramma delle classi e vi introduce un solo difetto.

| Suite | Scenario testato |
|---|---|
| Diagramma delle classi coerente con il codice che governa | Diagramma coerente, con le sole classi governate; classe del diagramma che nessun pattern copre, del codice o assente dal codice, nominata una volta; due diagrammi che insieme coprono le classi governate; classe governata assente dal diagramma, con la classe e la decisione; classe fuori dalle parti governate non nominata; classe di un progetto di test, tipo annidato e classe accanto al prefisso non controllati; voce di `governs` senza classi, voce con il nome di una sola classe, voce che copre un namespace intero, struttura senza `governs`, `governs` senza struttura, struttura senza diagramma delle classi; decisioni chiuse non controllate; corpus senza struttura nel codice senza leggere il codice; codice sorgente assente; `warn` e `off` |
| `DecisionClasses.ps1` | Frontmatter con le liste, pattern esatti e con il prefisso, voci valide e voci respinte (classe sola, namespace intero, prefisso dentro il nome di un namespace annidato), nome della classe senza parametri generici, classi del diagramma non governate nominate una volta, rilievi del confronto nel processo dei test, con una classe parziale in due file nominata una volta |

#### `Repair-DecisionClasses.Tests.ps1`

Richiede Node.js, come `Test-DecisionClasses.Tests.ps1`. La documentazione è una copia con un origin locale, dove
vive il ramo di avanzamento; il codice è un repository .NET finto; il modello linguistico è un endpoint locale che
risponde con le stesure registrate e conserva le richieste.

| Suite | Scenario testato |
|---|---|
| Il modello propone pattern e diagramma delle classi delle decisioni | Classe governata assente dal diagramma aggiunta, con il rilievo e il codice al modello, versione nuova con la sua voce, resto invariato, salvata sul ramo di avanzamento; classe del diagramma non governata tolta dal diagramma e dal flusso; istruzioni con le sole classi governate, la leggibilità alla larghezza della pagina e la divisione per aspetto; decisione in pari valutata una volta, senza una seconda chiamata finché non cambia; classe candidata che appartiene alla decisione aggiunta a `governs` e al registro; candidata che non appartiene, ricordata nel registro senza una seconda chiamata; stesura scartata rimandata con i motivi; stesura con una voce che copre un namespace intero rimandata, e voce proposta con il nome della classe convertita in pattern; decisione con voci che non sono pattern non mandata al modello, con un avviso; stesure esaurite con la decisione invariata e un avviso; modello non disponibile; ripresa dal ramo di avanzamento senza chiamare il modello; ripresa sopra una versione nuova di main, con la versione di main, il lavoro del modello e una versione nuova; lavoro del modello che non si applica sopra main, con la decisione di main e le classi aggiunte di nuovo candidate; decisioni in pari e già valutate senza chiamate |
| `Repair-DecisionClasses.ps1` | Stesura applicata (voci di `governs` convertite in pattern, struttura, versione e voce), flusso riscritto anche senza struttura, nome di una classe convertito in pattern, voce in fondo alle versioni esistenti, stesura vuota; registro delle candidate e candidate dei namespace governati; impronta del testo indipendente dalla fine riga e registro delle decisioni valutate; voci di versione comuni, lavoro del modello applicato sopra main senza la struttura che main ha cambiato e senza le voci per classi gia' governate, nessuna ripresa senza lavoro del modello o senza il testo di partenza; ripresa sopra main nel processo dei test |

#### `TaskDecision.Tests.ps1`

pandoc si scarica alla prima esecuzione, come per la conversione delle pagine della wiki.

| Suite | Scenario testato |
|---|---|
| `TaskDecision.ps1` | Decisione in Markdown com'e', HTML convertito in Markdown, HTML senza testo come decisione mancante; intestazioni di secondo livello fuori dai blocchi di codice e senza enfasi; titolo dal primo h1 o dal Task; sezione mancante e sezioni fuori ordine; decisione sostituita letta dalla riga con l'etichetta della lingua, verificata solo con il lettore del corpus e respinta se non accettata; stato dal frontmatter |

#### `DotNet10Code.Tests.ps1`

| Suite | Scenario testato |
|---|---|
| `DotNet10Code.ps1` | Tipi di primo livello con il namespace del file, tipi annidati esclusi, namespace a blocchi, graffe in stringhe e caratteri, tipo senza namespace; tipi dei soli progetti che non sono di test, con il file che li dichiara |

#### `TerraformCode.Tests.ps1`, `TerraformValues.Tests.ps1` e `Read-C4TerraformModel.Tests.ps1`

Il repository Terraform finto di `Tests/V3/CI/Scripts/C4/Fixtures/TerraformFixture.ps1` ha un modulo radice condiviso,
un modulo radice in tre ambienti con un modulo figlio e un modulo radice istanziato per cliente. Il lettore gira come
in pipeline, in un processo separato; parser e valutatore girano nel processo dei test.

| Suite | Scenario testato |
|---|---|
| `TerraformCode.ps1` | Blocchi, attributi su piu' righe, heredoc e commenti; riferimenti fuori dal testo delle stringhe; riferimenti seguiti attraverso locals, moduli, argomenti e remote state; riferimenti che non si sanno seguire |
| `TerraformValues.ps1` | Operatori e precedenza, template, heredoc, for, splat; funzioni e file; valori sconosciuti che si propagano; ambienti, override, variabili con i default dei tipi, locals, count e for_each, moduli, remote state; errori con file e riga |
| Viste di deployment generate dall'infrastruttura | Ambienti del modello; applicazione nel piano dentro la subnet a cui si integra; risorsa di un solo ambiente; applicazione tolta da un ambiente; risorsa di hosting di un tipo sconosciuto che ferma la lettura |
| `Read-C4TerraformModel.ps1` | Servizio per nome nel codice, private endpoint nella subnet del remote state, directory condivisa, istanze per directory, piano senza integrazione, app azapi, override, sottoscrizione del provider con alias; rilievi su hosts, servizi non ospitati, istanze sconosciute, ambienti mancanti, espressioni non valutate |
| `Export-C4CodeModel.ps1` sugli ambienti di deployment | Ambienti e viste in file propri, nodi annidati con la descrizione del testo, istanze dei container; modello Structurizr valido (Java 17) |

I test degli script di verifica della documentazione partono dal documento valido di
`Tests/V3/CI/Scripts/Common/Fixtures/Documentation/DocumentationFixture.ps1` (le dodici sezioni del template arc42 italiano,
modello C4, diagramma Mermaid, testo entro le soglie) e vi introducono un solo difetto per scenario.
Lo script gira come in pipeline, in un processo separato.

#### `Test-Arc42Document.Tests.ps1`

Il template è l'archivio ufficiale `arc42-template-IT-plain-markdownMP.zip` della release fissata nello
script (CC BY-SA 4.0, in `Tests/V3/CI/Scripts/Common/Fixtures/Documentation/`), servito da un HttpListener locale al posto di
GitHub: lo SHA-256 verificato è quello vero e nessuna prova scarica dalla rete.

| Suite | Scenario testato |
|---|---|
| Struttura del documento sul template arc42 | Documento con le sezioni del template e URL della release nella lingua; sezione mancante, sezione fuori template, titolo diverso; attributo di titolo conservato; file non numerato ignorato |
| Template della release fissata | Lingua non supportata senza download, SHA-256 diverso, download non riuscito |
| Modalità del controllo | `warn`, `off` senza download |

#### `Test-C4Model.Tests.ps1`

Richiede Java 17 o successivo (`STRUCTURIZR_JAVA`, `JAVA_HOME_17_X64` o `JAVA_HOME`); la Structurizr CLI si scarica alla prima esecuzione.

| Suite | Scenario testato |
|---|---|
| Verifica del modello C4 | Modello completo e mostrato; relazione verso un elemento non dichiarato, container senza vista dei componenti, livello mancante, vista non mostrata, marcatore di vista inesistente, modello mancante; nodo di deployment generato senza descrizione |
| Strumenti e modalità | Senza Java 17 la verifica fallisce nominando il controllo non eseguito; `off` |

#### `Test-MermaidDiagrams.Tests.ps1`

Richiede Node.js; il parser Mermaid si installa alla prima esecuzione.

| Suite | Scenario testato |
|---|---|
| Verifica dei diagrammi Mermaid | Diagrammi validi; diagramma non valido con sezione, file e riga; diagramma non valido in una decisione; cartella delle decisioni dichiarata; documento senza decisioni |
| Strumenti e modalità | Senza Node.js la verifica fallisce nominando il controllo non eseguito; `off` |

#### `Test-DiagramFlows.Tests.ps1`

Richiede Java 17 o successivo e Node.js, come `Test-C4Model.Tests.ps1` e `Test-MermaidDiagrams.Tests.ps1`.

| Suite | Scenario testato |
|---|---|
| Flussi coerenti con la struttura | Flussi coerenti; partecipante fuori dal modello C4, partecipante scritto per nome, etichetta diversa dal nome nel modello, container applicativo al posto dei suoi componenti, chiamata senza relazione; risposte e chiamate a sé non controllate; decisione senza flusso, flusso senza diagramma di sequenza, partecipante fuori dal diagramma delle classi; diagramma degli stati in più; decisione senza struttura |
| Partecipanti, decisioni e strumenti | Persone e container senza componenti ammessi; due istanze dello stesso componente; due elementi con lo stesso nome distinti per identificativo; modello mancante; decisione chiusa e modello delle decisioni ignorati; parti nella lingua del documento; diagramma non valido lasciato a `mermaid-verify`; senza Node.js; `off` |

#### `Sync-DiagramLabels.Tests.ps1`

Richiede Java 17 o successivo e Node.js, come `Test-DiagramFlows.Tests.ps1`. La PR è un origin locale con il
commit di merge come copia di lavoro.

| Suite | Scenario testato |
|---|---|
| Diagrammi allineati al modello C4 | Rinomina propagata sul ramo della PR con un commit `[skip ci]` e verifica fermata; diagramma scritto per nome migrato con il modello del ramo base; diagramma già allineato invariato |
| Fuori da una PR e modalità off | Nessun cambiamento fuori da una PR; `off` |

#### `Repair-DiagramFlows.Tests.ps1`

Richiede Java 17 o successivo e Node.js, come `Test-DiagramFlows.Tests.ps1`. La PR è un origin locale con il
commit di merge come copia di lavoro; il modello linguistico è un endpoint locale che risponde con le stesure
registrate e conserva le richieste.

| Suite | Scenario testato |
|---|---|
| Diagrammi riallineati dall'AI | Chiamata senza relazione riparata passando per il modello, con il testo e un commit `[skip ci]` sul ramo della PR; elemento tolto dal modello; stesura scartata rimandata con i motivi; stesure esaurite senza pubblicare; ripresa dal ramo di appoggio senza chiamare il modello; documento in regola e fuori da una PR senza chiamate |
| Stesure che non si applicano | Frase da sostituire che non compare una volta sola; riga senza diagramma |
| Modello linguistico delle pipeline di documentazione | Con il fornitore `anthropic` la riparazione chiede la risposta a `claude-sonnet-5-5` su `/v1/messages` con la chiave Anthropic, senza token Entra ID né Azure CLI |

#### `DiagramModel.Tests.ps1`

Richiede Node.js; il modello C4 è l'export JSON di Structurizr costruito in memoria.

| Suite | Scenario testato |
|---|---|
| Diagrammi che riconoscono gli elementi per identificativo | Rinomina propagata all'etichetta; migrazione per nome con il modello del ramo base, messaggi e note compresi; riquadro con il nome del container dei componenti; elemento sconosciuto lasciato com'è |
| Identificativi, istanze e partecipanti impliciti | Indice per identificativo del DSL e relazioni; istanze con la tilde; partecipante solo nei messaggi dichiarato dopo l'intestazione; alias contenuto in un altro; righe di testo libero dei blocchi; diagramma già allineato identico |

#### `Test-Documentation.Tests.ps1`

| Suite | Scenario testato |
|---|---|
| Controlli comuni sulla documentazione | Rimandi esistenti e testo entro le soglie; rimando a decisione, ancora o file inesistente; testo oltre le soglie (leggibilità, frase troppo lunga); documento di un altro formato senza modello C4 e con file non numerati |
| Modalità del controllo | `warn`, `off` |

#### `MarkdownText.Tests.ps1`

| Suite | Scenario testato |
|---|---|
| Analisi del testo | Frasi, abbreviazioni, decimali, parole, indice Gulpease, testo semplice, ancore |
| Blocchi di una sezione | Titolo e parti senza attributi di titolo, apertura, paragrafi, elenchi, tabelle, marcatori di vista, diagrammi |
| Sezioni di un documento | File Markdown della cartella in ordine di nome, nome dal titolo o dal file, cartella assente |

#### `Test-DocumentationStyle.Tests.ps1`

Il modello è sostituito da un endpoint locale che risponde come Azure OpenAI, o come l'API Messages di Anthropic sul suo percorso: restituisce un rilievo quando la sezione inviata contiene la frase registrata e conserva le richieste. Le prove verificano cosa si manda al modello e come si riporta la risposta; il giudizio vero del modello si prova con gli esempi della guida di stile del repository della documentazione.

| Suite | Scenario testato |
|---|---|
| Giudizio dello stile | Documento conforme; sezione che viola una regola della guida (sezione e regola nominate); regola nuova nella guida senza cambiare la pipeline; modello non disponibile (tre tentativi, poi rilievo) |
| Cosa si manda al modello | Una richiesta per sezione, glossario escluso e mandato come contesto; formato di risposta e deployment; in una PR solo le sezioni cambiate, nessuna chiamata senza sezioni cambiate, tutte se cambia la guida; decisione nuova, righe cambiate di una decisione esistente, decisioni esistenti non rigiudicate quando cambia la guida, regole comuni e del proprio tipo per decisioni e sezioni, sezioni rigiudicate solo se cambiano le loro regole, intestazione della decisione non mandata, cartella delle decisioni dichiarata, nessuna decisione fuori da una PR |
| Correzioni in una decisione nuova | La decisione corretta torna sul ramo della PR con il segno del file giudicato |
| Un file alla volta | Job interrotto a metà documento: il ramo della PR non cambia, il ramo di appoggio ha il commit della prima sezione; la build dopo lo porta sul ramo della PR senza chiamare il modello e fallisce con `giudizio ripreso`; quella dopo ancora giudica solo la seconda sezione. Modello che non risponde sulla seconda sezione: la prima è già sul ramo della PR e il giudizio dopo riparte dalla seconda. Violazioni entro la soglia in più sezioni: un commit per sezione e un commit finale con il segno del giudizio superato |
| Correzioni con rilievi rimasti | Correzione che a ogni giro non toglie la violazione: annullata, verifica fallita, unità in sospeso. Oltre la soglia la verifica fallisce, le correzioni dei giri tornano sul ramo e le unità rimaste restano in sospeso; il giudizio dopo le verifica con un giro senza correggerle e, se restano, non pubblica nulla; entro la soglia la violazione resta come avviso, la verifica passa e il giudizio dopo non manda richieste; con soglia `-1` nessun limite |
| Giudizio delle decisioni | Regola delle decisioni violata (decisione e regola nominate); regola delle sezioni non applicata a una decisione; decisione respinta non giudicata; correzione di una decisione accettata alla versione portata dalla PR, senza versione nuova; titolo di una decisione nuova corretto con la riga dell'indice, che conta come giudicata |
| Titoli e correzioni verificate | Titolo di secondo livello di una sezione corretto con il rimando alla sua ancora; paragrafo aggiunto che non toglie la violazione annullato, con il motivo nel rilievo |
| Configurazione e modalità | Guida indicata dal parametro, guida mancante, endpoint assente, `warn`, `off` |
| Giudizio dello stile nella run del documento | Con `STYLE_BASE_BRANCH` solo i file che differiscono dal ramo di base; correzioni nel checkout senza commit né rami di PR, solo il ramo dei giudizi (`STYLE_JUDGEMENTS_BRANCH`, default `style-judgements`), unico per tutti i rami, con una sola voce per file e ramo di destinazione e le voci per impronta precedenti cancellate; giudizio della bozza ripreso dalla run di main dopo la promozione; un file giudicato senza correzioni salvato una volta; push respinto come avviso contato nel riepilogo; ripresa senza modello dopo una run fallita, nella run di un altro ramo con lo stesso testo e dal ramo di destinazione; due run che scrivono insieme sul ramo dei giudizi senza perdere voci; correzioni che rompono i controlli oggettivi scartate e riportate come rilievo; rilievi residui nel file dei rilievi senza far fallire il passo; risposta che elenca solo le violazioni: una regola che il modello non cita è rispettata, con una sola richiesta per giro, nessun rilievo di regole non giudicate e il giudizio registrato nella cache, tutte le violazioni restituite nel file dei rilievi e, nel controllo di qualità, la violazione restituita senza l'errore delle regole non giudicate; senza ramo di base il passo della PR non cambia |
| Modello linguistico delle pipeline di documentazione | Con il fornitore `anthropic` il giudizio chiede la risposta a `claude-sonnet-5-5` su `/v1/messages` con la chiave Anthropic, senza token Entra ID né Azure CLI; con `foundry` al deployment dichiarato sulle chat completions; senza `ANTHROPIC_API_KEY` il passo fallisce nominando la chiave |

#### `LanguageModel.Tests.ps1`, `Foundry.Tests.ps1`, `Anthropic.Tests.ps1`, `LanguageModelTemplates.Tests.ps1`

Il fornitore è un endpoint locale (`Fixtures/ModelEndpointStub.ps1`) che conserva metodo, percorso, intestazioni
e corpo di ogni richiesta e risponde con le risposte registrate dal test, anche in ritardo o come flusso di eventi
del server; un percorso fisso, come l'API dei modelli di Anthropic, risponde sempre con la sua voce. La Azure CLI
e l'attesa fra i tentativi sono mock. Lo scenario `Un passo di documentazione usa Claude` del requisito si prova
nei test dei tre passi (`Test-DocumentationStyle`, `Write-C4ModelText`, `Repair-DiagramFlows`) con la Azure CLI
finta di `Fixtures/AzureCliProbe.ps1`, e i loro endpoint rispondono all'API dei modelli con il massimo di uscita. `LanguageModelTemplates.Tests.ps1` legge il testo dei template dei passi che chiamano il modello e
degli entry point `quality-arc42` e `quality-docs`.

| Suite | Scenario testato |
|---|---|
| Scelta del fornitore | Foundry senza fornitore dichiarato, nome senza maiuscole e spazi, fornitore sconosciuto con l'elenco dei disponibili, chiamata al modulo del fornitore del client |
| Foundry | Chat completions con token Entra ID, deployment, json_schema stretto con il nome, livello di ragionamento e seme solo se dichiarati, token chiesto alla Azure CLI una volta, token non ottenuto, seme rifiutato tolto per le richieste successive, 400 non ripetuto, `Retry-After`, tentativi esauriti, endpoint o modello mancanti |
| Anthropic | `/v1/messages` con `x-api-key` e `anthropic-version`, `max_tokens` predefinito e dichiarato, system e unico messaggio dell'utente, schema invariato in `output_config.format`, `effort` solo se dichiarato, nessun campionamento, seme, `thinking` o risposta precompilata; testo letto dopo i blocchi di ragionamento, token usati, `refusal` e `max_tokens` come errori, risposta senza testo; 429 con `retry-after`, 529, 5xx, tentativi esauriti, 400 non ripetuto con il messaggio dell'API; chiave o modello mancanti |
| Scelta del fornitore nei template | `documentation-style`, `c4-describe`, `flows-verify`, `adr-classes-verify`: `foundry` di default, `AzureCLI@2` sulla service connection con Foundry, `PowerShell@2` senza Azure CLI con Anthropic e chiave mappata in `ANTHROPIC_API_KEY` da `$(anthropicApiKey)`, fornitore passato allo script, stesse variabili nelle due varianti; `styleProvider` e `styleAnthropicApiKey` negli entry point; riparazione dei diagrammi e proposta delle classi con Anthropic senza endpoint |

#### `Publish-Reference.Tests.ps1`, `ReferenceLinks.Tests.ps1`, `ReferenceSources.Tests.ps1`, `ReferenceTemplates.Tests.ps1`, `Test-ReferenceDescriptions.Tests.ps1`

Le sorgenti sono i moduli Terraform, le specifiche OpenAPI e il Taskfile finti di `Fixtures/ReferenceFixture.ps1`;
la wiki e' un repository git locale con un origin bare; la board e' l'endpoint locale di Azure DevOps di
`Adr/Fixtures/AzureDevOpsStub.ps1`, che conserva le richieste per mostrare che la pubblicazione non ne manda. terraform-docs si scarica alla prima esecuzione (`TERRAFORM_DOCS_PATH` lo evita).

| Suite | Scenario testato |
|---|---|
| Reference generata dal codice | Pagina di ogni modulo con variabili e output descritti e l'elenco delle risorse; pagina di ogni API con endpoint, parametri, risposte e descrizione; comandi con descrizione e parametri; release notes nella pagina radice; risorsa senza descrizione elencata e fuori dalle voci senza descrizione; prima menzione di modulo, API e task nelle pagine sotto le radici indicate |
| Reference che cambia con il codice | Variabile aggiunta, endpoint aggiunto, task tolto con un commit della generazione; voce senza descrizione (variabile, endpoint, task) che fa fallire la pubblicazione nominando la voce e il repository, senza commit nella wiki e senza richieste alla board |
| Scrittura della reference nella wiki | Generazione senza cambiamenti senza commit, resto della wiki e ordine della radice, indice delle voci, pagina tolta dal codice, push ripetuto sopra il commit nuovo, specifica assente, wiki non indicata |
| Voci della reference senza descrizione fanno fallire la pubblicazione | Output di un modulo senza descrizione: il passo fallisce elencando la voce con il repository, la wiki resta com'e', nessuna richiesta alla board |
| `ReferenceLinks.ps1` | Prima menzione, nome piu' lungo, parole intere, titoli, blocchi di codice, link, immagini e tag lasciati, codice in linea esatto, idempotenza, indice |
| `ReferenceSources.ps1` | Taskfile con include piatti e con spazio dei nomi, task interni, descrizioni, parametri; endpoint ordinati, riferimenti risolti; moduli letti con terraform-docs, senza fonti dati; errori di lettura |
| Template | Script di `dotnet-openapi-publish.yaml` che raccoglie le specifiche e fallisce su una assente; `openApiDocuments` in `GitFlow/publish-dotNet.yaml`; variabili di `reference-publish.yaml` uguali a quelle lette dallo script; variabili di `reference-verify.yaml` uguali a quelle lette dallo script, checkout di `quality-reference.yaml` e parametri inoltrati; `referenceRoot` nella pubblicazione arc42 |
| Descrizioni della reference sulla PR | Variabile di un modulo e task del Taskfile senza descrizione che fanno fallire la PR nominando sorgente e voce, output compresi e task interni ignorati; voci tutte descritte; una sola sorgente indicata; nessuna sorgente; sorgente illeggibile; etichette della lingua; modalita' `warn` e `off` |

#### `PullRequestSourcesTemplates.Tests.ps1`

Le condition dei job si leggono dal testo dei template con i parametri sostituiti e si valutano con le
funzioni di espressione di Azure Pipelines che usano (`and`, `not`, `eq`, `ne`, `in`, `split`, `replace`,
`containsValue`).

| Suite | Scenario testato |
|---|---|
| Gate sulle fonti della PR nel modulo di quality GitFlow | `ValidatePRSources` gira sulla PR verso `dev` in `enforce` (`refs/heads/dev` e `dev`), non verso `main` o `staging`, non in una run che non e' una PR, non in `off`; piu' rami scelti dal consumer; default `off` su `dev` nel modulo e nei due entry point, che inoltrano i parametri; job condiviso con checkout del repo dei template e step delle fonti, riusato dalla pipeline agnostica |
| Corpus delle decisioni | `decisionsRepository` e `decisionsDirectory` dichiarati con il loro default e inoltrati da `Agnostic/quality-sources.yaml`, `GitFlow/Modules/quality.yaml`, `GitFlow/quality-dotNet.yaml`, `GitFlow/quality-angular.yaml` e `Common/Jobs/quality-sources.yaml`; lo step li passa allo script come `DECISIONS_REPOSITORY` e `DECISIONS_DIRECTORY` |
| BuildAndTest dopo i gate della PR | Dipende da `ValidatePRTitle` e `ValidatePRSources`; parte con ogni combinazione di `Succeeded`, `SucceededWithIssues`, `Skipped`, non parte se uno dei due fallisce |

#### `Publish-PullRequest.Tests.ps1`

Ogni scenario ha un origin bare locale e un clone come checkout della pipeline; l'API delle PR e delle valutazioni
delle policy è l'endpoint locale di `AzureRepos/Fixtures/AzureReposStub.ps1`, che conserva le richieste e restituisce
lo stato della PR da una sequenza, così l'attesa gira con un intervallo di pochi centesimi di secondo.

| Suite | Scenario testato |
|---|---|
| Ramo e PR | Cartelle portate sul ramo, file fuori dalle cartelle come nella destinazione o nel ramo di base, ramo indietro integrato senza conflitti, nessuna PR senza differenze e ramo rimasto cancellato, PR attiva aggiornata, descrizione con i file dei passi e il commit d'origine, completamento automatico, bozza, strategia, errori dell'API |
| Attesa del completamento | Con `PULL_REQUEST_WAIT_MINUTES` maggiore di zero: PR letta fino a `completed` ed esito riuscito; PR abbandonata, policy bloccante rifiutata (non quella facoltativa) o tempo scaduto fanno fallire il passo nominando la PR o la policy; nessuna PR senza differenze, nessuna attesa; in bozza o senza completamento automatico nessuna lettura e un avviso; con zero nessuna lettura della PR né delle policy |

#### `DocumentSources.Tests.ps1`

Il repository del documento, i repository sorgente e quello dei template hanno ciascuno un origin bare locale; la PR
della run si apre con `Publish-PullRequest.ps1` verso l'endpoint locale di Azure Repos.

| Suite | Scenario testato |
|---|---|
| Un documento, una run, una PR | Main riceve esattamente il lavoro di staging senza stesure del modello; un cambio dei template non respinge le PR aperte; un file generato modificato a mano fa fallire il gate con il nome del file |
| Sorgenti, promozione e verifica | Alberi e impronte dei file generati in `.document-sources`; bozza copiata nel checkout senza PR; ostacoli alla promozione; file generati in più, in meno o cambiati senza il file delle sorgenti; nessun passo del documento apre PR o rami |
| Una run fallita non apre work item | Nei file versionati di `V3/CI/Scripts` e `V3/CI/Common` nessuna chiamata che crea, aggiorna o chiude work item (contenuto json-patch, creazione per tipo, campo dello stato, Azure CLI) |

#### `Register-Decisions.Tests.ps1` e `Update-Documentation.Tests.ps1`

La board è l'endpoint locale di Azure DevOps di `Adr/Fixtures/AzureDevOpsStub.ps1`, che conserva le richieste; il
modello linguistico è l'endpoint locale di `LanguageModel/Fixtures/ModelEndpointStub.ps1`.

| Suite | Scenario testato |
|---|---|
| Una decisione non valida fa fallire la run | Decisione respinta dalla verifica della PR o del corpus: il Task resta in attesa e la verifica delle attese (`Test-PendingDecisions.ps1`) fallisce con il Task, la PR e i motivi, nessuna richiesta che crea, modifica, chiude o cerca work item; il Task corretto entra alla run successiva; work item aperti di rifiuto ignorati, solo le integrazioni della finestra |
| Solo il lavoro dei rami di lavoro, e una decisione respinta non blocca il documento | Back-merge dal ramo sorgente della promozione e PR da `main` o dal ramo di sviluppo verso il ramo di sviluppo senza Task letti; decisione valida registrata, punto di partenza nuovo e Task respinto nel file di attesa con integrazione e motivi, passo riuscito con un avviso e descrizione della PR con il Task in attesa; Task in attesa corretto registrato alla run successiva e uscito dal file, file vuoto cancellato; bozza che riprova le attese del ramo di base; verifica delle attese fallita con il file pieno, riuscita con il file vuoto o assente; registrazione e verifica con lo stesso `pendingFile` |
| Stesure tutte scartate fanno fallire la run | Passo fallito con i motivi dell'ultima stesura, nessuna richiesta alla board, esito non salvato né nel checkout né sul ramo delle stesure e cambiamento ritentato alla run dopo; esito `rejected` salvato da una run precedente, sul ramo delle stesure o nel ramo di destinazione, non ripreso |

#### `ScenarioCoverage.Tests.ps1` (14 suite, 25 test)

Lo script gira come processo (`dotnet run`), come in pipeline. Le fixture `green` e `red` sono l'output
reale di una run Reqnroll + xUnit con `BUILD_BUILDID=4242`; i casi con corpus diversi copiano una
fixture in `TestDrive` e la alterano. Il workflow esegue la suite su `ubuntu-latest` e `windows-latest`.

| Suite | Scenario testato |
|---|---|
| Corpus verificato | Righe di `Esempi` e scenari dentro una `Regola` contati uno per uno; `@ignore` su scenario e su Funzionalità in attesa |
| Scenari non superati | Riga di esempio fallita nominata per riga; frase senza binding distinta dal fallimento |
| Feature non eseguita | `.feature` che nessun progetto di test compila |
| Run diversa | Messages di un altro BuildId ignorati |
| Sorgenti disallineati | Righe spostate dopo la build: scenario non eseguito + esecuzione senza scenario |
| Esecuzione orfana | Messages di un `.feature` rimosso |
| Gherkin non valido | Problema del corpus (exit 1), non errore di invocazione |
| Nessun `.feature` | Exit 0 senza verificare nulla |
| Riepilogo markdown | Tabelle problemi / in attesa |
| CRLF | `.feature` con fine riga Windows: stesse righe di un checkout LF |
| Modalità `warn` | Exit 0 con problemi; `##vso` solo con `TF_BUILD`; SucceededWithIssues anche su messages illeggibili |
| Modalità `enforce` su agent | Exit 1 con `logissue type=error`, `task.uploadsummary` del riepilogo |
| Invocazione non valida | Exit 2: opzioni mancanti o sconosciute, modalità sconosciuta (anche in pipeline), root assente, messages illeggibili |

Per rigenerare le fixture: un progetto xUnit con `Reqnroll.xUnit` 3.3.4, i `.feature` della fixture e
`BUILD_BUILDID=4242`, `REQNROLL_FORMATTERS={"formatters":{"message":{"outputFilePath":"scenario-coverage/{env:BUILD_BUILDID}.ndjson"}}}`
durante `dotnet test -c Release`.

---

## GitHub Actions

I workflow si attivano automaticamente su ogni PR verso `main` e su ogni push.

| Workflow | File | Trigger |
|---|---|---|
| Static Analysis | `.github/workflows/test-static.yml` | modifiche in `V3/**`, `V4/**` o `Tests/Static/**` |
| Script Unit Tests | `.github/workflows/test-scripts.yml` | modifiche in `V3/CI/Scripts/**` o `Tests/V3/CI/Scripts/**` |
| Template Expansion Preview | `.github/workflows/test-preview.yml` | `workflow_dispatch` (da abilitare, vedi Livello 3) |

I risultati Pester vengono pubblicati come report JUnit nella tab "Checks" di GitHub.

---

## Livello 3 — Template Expansion Preview (richiede Azure DevOps)

Usa `az pipelines run --preview` per espandere i template fully-resolved senza eseguirli.
Cattura errori che la static analysis non può vedere:
- Variabili ADO non risolte a runtime
- Condizioni `${{ if }}` con parametri mancanti
- Step template con parametri obbligatori non soddisfatti dalla pipeline host

I file di test pipeline ADO sono in `Tests/V3/Preview/`.

### Setup (una tantum)

**1. Registrare le pipeline in Azure DevOps**

Creare due pipeline in ADO puntando ai file di questo repo:

| Nome pipeline ADO | File |
|---|---|
| `Pipelines - Preview quality-dotNet` | `Tests/V3/Preview/quality-dotNet.yaml` |
| `Pipelines - Preview publish-dotNet` | `Tests/V3/Preview/publish-dotNet.yaml` |

**2. Aggiungere secret e variabili in GitHub**

In `Settings → Secrets and variables → Actions`:

| Tipo | Nome | Valore |
|---|---|---|
| Secret | `AZURE_DEVOPS_PAT` | PAT con scope *Build (Read & Execute)* |
| Variable | `AZURE_DEVOPS_ORG` | `https://dev.azure.com/NomeOrg` |
| Variable | `AZURE_DEVOPS_PROJECT` | Nome progetto ADO |

**3. Abilitare il workflow**

Aprire `.github/workflows/test-preview.yml` e decommentare il blocco `push` / `pull_request`.

### Esecuzione manuale

```bash
# Prerequisito: az CLI + estensione devops installati localmente
export AZURE_DEVOPS_EXT_PAT=<il_tuo_pat>
az devops configure --defaults organization=https://dev.azure.com/NomeOrg project=NomeProgetto

az pipelines run --name "Pipelines - Preview quality-dotNet" --preview
az pipelines run --name "Pipelines - Preview publish-dotNet" --preview
```
