# Live Frame Monitor (`live_frame_monitor`)

## Regola repository / run

Questa directory contiene l'unico manager/launcher mantenuto. Le patch vanno
applicate ai file esistenti, non duplicando una copia datata del proxy o del
manager per ogni run.

Ogni test usa un identificatore di versione progressivo nel ledger 950M e
un'unica attestazione dei runtime. Non creare package, manifest o build nuovi
soltanto perché cambia l'ora della run: creare una nuova run-local directory
solo come output di esecuzione, mantenere il codice sorgente nel proxy unico e
registrare l'esito nel ledger.

Prima dell'avvio verificare gli SHA-256 installati di `d3d12.dll` e `dxgi.dll`
rispetto al manifest e alla directory del package. Non avviare se i valori
divergono.

### Runner attestato v070

Per una run controllata da harness, l'unico entry point e'
`Invoke-HelaRun.ps1 -Lock <run-lock.json> -AuthorizeLaunch`. Il runner esegue
prima il self-test (8 casi negativi e un fixture positivo) e interrompe la run
se un caso non produce l'esito atteso. `-SelfTest` non avvia Hela e non scrive
nel ledger. Non invocare direttamente `Start-HelaLiveMonitor.ps1` o Hela per
una run soggetta ai gate G0-G9.

Il lock lega sorgente, cache/build CMake, SHA runtime, manifest, inventory cache,
launch profile, junction, timer e percorsi evidenza. La cache inventory contiene
`name`, `sha256`, `bytes` e `last_write_utc` per ogni override, oltre agli hash
di manifest e set; il set hash deriva dalle righe ordinali `nome:sha256` del
manifest. Le verifiche installate e del launcher ricontrollano i metadati e
ricalcolano SHA solo quando dimensione o timestamp differiscono. G8 avvia il
watcher TCP e lo stall observer adattivo/log-only; G9 verifica BUILD_ID,
fingerprint DLL e readback BMP. Restore e append del ledger sono gestiti dal
runner, che non considera validi gli esiti G9 invalidi.

Per creare il lock e la cache compatibile da un manifest e da un package
già preparati, usare in sola lettura `New-HelaRunLock.ps1`. Il generatore non
modifica DLL o junction, non avvia Hela e non scrive il ledger. Include
`-Authorize` solo dopo che esiste una decisione esplicita per quella run:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File `
  tools/LiveFrameMonitor/New-HelaRunLock.ps1 `
  -ManifestPath <run-manifest.json> `
  -EvidenceRoot <run-evidence-directory> `
  -PackageOverrides <package-directory>\overrides `
  -PackageRuntimeDirectory <package-directory>\runtime `
  -GameDirectory "D:\SteamLibrary\steamapps\common\Hela\Hela" `
  -LedgerPath <test-version-ledger.json>
```

Analizzatore diagnostico real-time (Python 3 standard library, zero dipendenze esterne) progettato per affiancare l'esecuzione diretta di **Hela** (`Hela-Win64-Shipping.exe`) e seguire in tempo reale `d3d12on11.log` e i dump BMP generati dal proxy D3D12-to-D3D11.

## Caratteristiche e Comportamento Esatto
- **Tailing resiliente**: attende la creazione di `d3d12on11.log` se non esiste ancora, legge solo righe complete terminate da `\n` (sfruttando `fflush(g_logFile)` del proxy C++), e rileva automaticamente **troncamento o rotazione** del file (`size < offset`), azzerando i contatori transitori e incrementando il contatore `generation`.
- **Polling live limitato**: ogni `poll()` live elabora al massimo 4 MiB, poi torna al ciclo che controlla Present e timeout; questo evita che un singolo backlog monopolizzi il monitor. `--once` continua invece a leggere il log esistente fino in fondo.
- **Correlazione Readback multi-header e interfogliata (`(kind, present)`)**:
  - Unisce automaticamente gli header multipli dello stesso `(kind, present)` (es. `[READBACK_SRC] Present #100 CopyResource source=...` seguito da righe di altri thread/shader e poi `[READBACK_SRC] Present #100 size=1280x720...`).
  - Riconosce sia le 5 righe campione native (`Top-left`, `Top-right`, `Center`, `Bottom-left`, `Bottom-right`) sia l'eventuale riga esplicita `Non-black pixels: X/Y (Z%)`, senza perdere il contesto quando righe di altri thread si interfogliano.
  - **Semantica Black / Alpha**: un campione RGBA è considerato **non-nero** se e solo se almeno uno dei canali colore visibili `(R, G, B)` è diverso da zero (`R != 0 or G != 0 or B != 0`), in pieno allineamento con l'ispezione BMP a 24/32-bit; `all_samples_zero` verifica invece che tutti e 4 i canali siano zero `(0, 0, 0, 0)`.
  - **Isolamento rigoroso del Present #100**: la sezione `present_100` del report espone esclusivamente i record del Present #100 (nessun fallback silenzioso a Present #200+ se il #100 manca), e `--stop-after-present100` termina non appena entrambi i record `#100` (`source` e `backbuffer`) sono completi (con attesa limitata a `--bmp-wait-timeout` se i BMP non vengono creati).
  - **Target Present configurabile**: `--stop-after-present N` (o `-StopAfterPresent N` dal launcher PowerShell) attende i readback source e backbuffer dello stesso Present; `capture_target` nel JSON riporta l'osservazione richiesta senza alterare la semantica rigorosa di `present_100`.
  - **Identita runtime della run**: `--run-manifest` carica un manifest versionato; il report espone versione, hash attesi/osservati per `d3d12.dll` e `dxgi.dll` e stato `pending`, `verified`, `mismatch` o `failed`. La rotazione/troncamento del log azzera le osservazioni runtime per non associare fingerprint della generazione precedente.
- **History dei draw**: accetta sia il formato legacy `VS=... PS=...` sia quello nativo `vs_hash=... ps_hash=...`, conservando tipo draw, conteggi, slot RTV e viewport (incluse le viewport native `(x,y,width,height)`).
- **Memoria limitata (Bounded Memory)**: utilizza ring-buffer (`collections.deque` / `OrderedDict`) con capacità fissa per draw sample per risorsa (max 20), record readback per Present (max 16, preservando Present #100), eventi `COPY_TO_BB` (max 16), heartbeat (max 10), indizi `Dispatch` (max 25) ed eventi live (max 100).
- **Ispezione atomica dei BMP**: quando vengono passati `--source-bmp` e/o `--backbuffer-bmp`, attende che la dimensione su disco raggiunga `pixel_offset + row_stride * height` prima di leggere e contare i pixel non-neri.
- **Separazione rigorosa Fatti vs Ipotesi**:
  - Una sorgente `[READBACK_SRC]` 100% nera e un backbuffer `[READBACK]` 100% nero provano che il nero si origina **a monte** di `CopyResource`, ma **non** provano la fedeltà di trasferimento di `CopyResource` (copiare zeri su zeri è indistinguibile da una copia non eseguita).
  - Un evento `SHADER PLACEHOLDER` per un Compute Shader prova l'assenza di bytecode SM5 utilizzabile per quell'hash, ma **non** prova da solo che il relativo `Dispatch` sia stato saltato né che l'output di quel CS alimenti il Render Target del Present #100.

### Trace del flusso risorse limitato a Present

Per abilitare la telemetria di flusso impostare, nel processo che avvia il
launcher, `D3D12ON11_DATAFLOW_TRACE=1`,
`D3D12ON11_DATAFLOW_PRESENT_MIN=<N>` e
`D3D12ON11_DATAFLOW_PRESENT_MAX=<N>`. I limiti sono inclusivi e devono essere
interi decimali validi con `MIN <= MAX`; se manca un limite o è invalido, il
proxy disabilita il trace e registra il motivo. La finestra filtra gli eventi
`DATAFLOW_DRAW`, `DATAFLOW_DISPATCH`, `DATAFLOW_UAV` e `DATAFLOW_COPY`; gli ID
risorsa sono ordinali della singola run e non vanno allineati tra run. Il log
v050, prodotto senza questi ID, si confronta con v070 usando firme dei
descrittori e grafo normalizzato delle copie; firme duplicate mantengono
ambiguità e non provano un'identità univoca. `id_missing=1` e
`outcome=rejected_missing_wrapper` indicano una richiesta di copia respinta
perché manca un wrapper, non una copia GPU eseguita.

## Istruzioni di Avvio e Arresto

Per l'installazione completa, l'eseguibile predefinito e' `D:\SteamLibrary\steamapps\common\Hela\Hela\Binaries\Win64\Hela-Win64-Shipping.exe`. Sia `ProxyManager.ps1` sia `Start-HelaLiveMonitor.ps1` usano questo percorso come default; passare `-GameExePath` esplicitamente quando si opera su un'installazione diversa.

### 1. Modalità Test / Post-Run su log esistente o fixture (senza avviare Hela)
```powershell
$existingLog = Read-Host "Path to an existing log or fixture"
python tools/LiveFrameMonitor/live_frame_monitor.py `
  $existingLog `
  --once `
  --json tools/LiveFrameMonitor/out/live_present100.json
```

### 2. Modalità Live in tempo reale durante l'esecuzione di Hela
Per avviare il monitor prima di Hela e lanciare direttamente l'eseguibile (`-graphicsadapter=0 -windowed -ResX=1280 -ResY=720`, senza Steam, senza toccare DLL/INI, con quoting Win32 sicuro per percorsi con spazi e ripristino automatico delle variabili d'ambiente process-scoped anche su `Ctrl-C`). Ogni run deve avere un manifest `hela-run-manifest/v1` con `runtimeAttestation: module-and-shader-sha256`, SHA-256 attesi per entrambe le DLL e l'intero set di override; il launcher rifiuta l'avvio se i file installati non corrispondono e controlla che il log attesti le DLL e gli shader richiesti. Anche il report live riceve lo stesso manifest e attesta i fingerprint dei moduli osservati. I manifest storici senza attestazione runtime servono solo a documentare gli hash dei file, non sono validi per avviare una run:
```powershell
powershell -ExecutionPolicy Bypass -File tools/LiveFrameMonitor/Start-HelaLiveMonitor.ps1 `
  -GameExePath "D:\SteamLibrary\steamapps\common\Hela\Hela\Binaries\Win64\Hela-Win64-Shipping.exe" `
  -LaunchGame `
  -RunManifestPath evidence/GTX_950M/runs/<run>/run-manifest.json `
  -EnableReadback `
  -EnableFullBmpReadback `
  -FullBmpPresent 1300 `
  -StopAfterPresent 1300 `
  -JsonOutPath tools/LiveFrameMonitor/out/live_run.json
```

`-EnableCrashDiagnostics` abilita in modo opt-in `D3D12ON11_CRASH_DIAGNOSTICS=1`
solo per il processo di gioco; il launcher ripristina il valore ambientale
precedente anche in caso di errore. Il crash handler crea report `.txt` e
minidump `.dmp` accanto al modulo proxy caricato. Nelle run gestite da
`ProxyManager.ps1`, i nuovi file vengono archiviati in `crash-diagnostics`
all'interno della cartella della run e lo stato dell'opzione viene registrato
in `manager-run.json`. Senza questa opzione il flag è impostato esplicitamente
a `0`.

`-FullBmpPresent` and `-StopAfterPresent` must be positive multiples of 100,
matching the native readback cadence. When full BMP readback is enabled, the
proxy captures both Present #100 and the requested Present (for example
#1300). The default BMP target is 100, preserving the original single-capture
behavior. Dumps are written to
`D:\HelaReadback_Present<number>_<source|backbuffer>.bmp`; the monitor's BMP
arguments only identify files to inspect and do not change these native paths.
`-StopAfterPresent100` remains available for a #100-only run. If a target is
requested without BMP paths, the monitor stops as soon as both target readbacks
are complete; supplied BMP paths receive a bounded additional wait.
For a no-override baseline, use `"overrides": {}` and `"requiredOverrides": []`
in the manifest and leave the installed override directory empty; the launcher
still verifies the runtime DLL fingerprints.

### 3. Proxy Manager (inventario, preflight, run riproducibili e restore)
`ProxyManager.ps1` centralizza il controllo del pacchetto e l'installazione temporanea.
`Inventory` elenca hash installati e pacchetti disponibili senza modificare file; `Prepare` verifica che
DLL, set di override e manifest coincidano; `Run` richiede conferma, crea una
cartella run univoca, salva un restore point byte-per-byte, archivia gli output
globali precedenti, avvia launcher e monitor sul Present richiesto con timeout
massimo (180 secondi di default, configurabile con `-MonitorTimeoutSeconds`).
Il timeout decorre dall'avvio del monitor e va impostato oltre il tempo previsto
per raggiungere il Present target. Il manager ripristina in `finally` lo stato installato
precedente, che puo' gia' contenere DLL proxy iniettate. Il restore point resta nella run se serve
un recupero manuale. Il restore conserva anche lo stato iniziale in cui le DLL
proxy o la directory override non esistevano; `Restore` valida il restore point
prima di applicarlo e resta compatibile con i manifest di ripristino precedenti.

Per la bisezione shader, `Stage-HelaBisectPackage.ps1` crea il package fisico
partendo dal manifest dello step: copia soltanto i `.cso` elencati e le due DLL
runtime dalla directory sorgente indicata, quindi esegue
`Assert-HelaPackageGate.ps1` sul risultato. Rifiuta di sovrascrivere un output
esistente e rimuove il package appena creato se il gate fallisce. Non installa
file nel gioco; `ProxyManager.ps1 -Action Prepare` resta il preflight
obbligatorio prima di `Run`. Il controller `bisect-shaders.py` genera il comando
con manifest, sorgenti e cartella output specifici per ogni step e tentativo.

Per isolare l'effetto delle catture diagnostiche, `Run` accetta
`-EnableReadback:$false -EnableFullBmpReadback:$false`. Senza readback il monitor
non puo' fermarsi o verificare il Present target tramite le readback: la run
termina alla chiusura del gioco o al timeout, e `manager-run.json` indica
`present_target_validation=render-trace-postcheck-required`. Verificare il
conteggio del target nel log `[RENDER_TRACE]`, non nel campo `capture_target`.

```powershell
$manager = "tools/LiveFrameMonitor/ProxyManager.ps1"
$version = Read-Host "Path to an existing package directory matching the manifest"
$manifest = "evidence/GTX_950M/runs/20261111/950m-v015-no-shader-override-srv-diagnostics-20261111/run-manifest.json"
$runRoot = "evidence/GTX_950M/runs"

powershell -ExecutionPolicy Bypass -File $manager -Action Inventory
powershell -ExecutionPolicy Bypass -File $manager -Action Prepare `
  -VersionPath $version -ManifestPath $manifest -RunRoot $runRoot -Present 400
powershell -ExecutionPolicy Bypass -File $manager -Action Run `
  -VersionPath $version -ManifestPath $manifest -RunRoot $runRoot -Present 400 `
  -EnableCrashDiagnostics
```

`-RunRoot` e' obbligatorio per `Prepare` e `Run`, cosi' il manager non puo'
archiviare per errore una GPU nella cartella dell'altra. Per i test 1050 Ti,
impostarlo a `evidence/GTX_1050TI/runs`. I percorsi relativi sono risolti
rispetto alla root del progetto. Le run vengono salvate in
`<RunRoot>/<data>/<testVersion>-<UTC time>`; una collisione viene rifiutata,
mai sovrascritta. Se si usa una copia del manager esterna al tree Hela
(ad esempio la copia attiva in `Plugin Nuovi`), passare un `RunRoot` assoluto
verso la corretta cartella `evidence/GTX_*/runs`: il percorso relativo segue
la posizione del manager, non quella di un altro checkout Hela. Per un recupero esplicito:

```powershell
powershell -ExecutionPolicy Bypass -File $manager -Action Restore `
  -RunDirectory "evidence/GTX_950M/runs/<data>/<run-id>"
```

Non eseguire una nuova run finché il gioco è aperto. Il manager non cancella le
evidenze precedenti e non installa nulla in `Inventory` o `Prepare`.

I manifest possono inoltre definire un `launchProfile` opzionale con nome,
hash SHA-256 dell'ambiente ordinato, variabili `D3D12ON11_*`, argomenti e
marker di attestazione. Durante `Run`, ProxyManager risolve i token
`@RUN_OVERRIDES@` e `@RUN_DUMP@` in cartelle nuove dentro la run; il launcher
avvia Hela con un ambiente child esplicito dopo aver rimosso tutte le variabili
`D3D12ON11_*` ereditate. Il nome, l'hash, l'ambiente risolto e gli argomenti
vengono registrati in `manager-run.json`. I marker richiesti dal profilo
vengono verificati prima dell'attestazione degli shader; se mancano, la run
fallisce e il normale ripristino del ProxyManager resta attivo. I manifest
senza `launchProfile` mantengono il comportamento precedente.

### 4. Esecuzione della suite di test unitari
```powershell
python -m unittest discover -s tools/LiveFrameMonitor -p "test_*.py" -v
powershell.exe -NoProfile -ExecutionPolicy Bypass `
  -File tools/LiveFrameMonitor/Tests/Stage-HelaBisectPackage.Tests.ps1
```

### 5. Snapshot diagnostico del Proxy
`Get-HelaProxySnapshot.ps1` ispeziona in sola lettura le DLL runtime e gli override
installati, confrontandoli facoltativamente con un run manifest o un restore point.
Non installa, ripristina o rimuove file. `-JsonOut` scrive solo il report e deve
indicare una destinazione esterna all'installazione e al restore point.

Il nome della directory degli override va specificato esplicitamente; per il layout
gestito da `ProxyManager.ps1` è `D3D12On11Patch\overrides`:

```powershell
$gameDir = "D:\SteamLibrary\steamapps\common\Hela\Hela\Binaries\Win64"
$runManifest = "evidence\GTX_950M\runs\<data>\<run-id>\run-manifest.json"
powershell.exe -NoProfile -ExecutionPolicy Bypass `
  -File tools/LiveFrameMonitor/Get-HelaProxySnapshot.ps1 `
  -GameDirectory $gameDir -RunManifestPath $runManifest `
  -OverridesDirectoryName "D3D12On11Patch\overrides"
```

Per confrontare lo stato installato con un restore point:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass `
  -File tools/LiveFrameMonitor/Get-HelaProxySnapshot.ps1 `
  -RestorePointPath "evidence\GTX_950M\runs\<data>\<run-id>\restore-point" `
  -OverridesDirectoryName "D3D12On11Patch\overrides"
```

I manifest legacy senza `overrides_directory_present` assumono la directory
presente; non attestano un'assenza originaria. Exit code: `0` match/inventario,
`1` discrepanze, `2` input o I/O non validi, `3` confronto inconclusivo.
I test PowerShell autosufficienti (senza Pester) si eseguono con:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass `
  -File tools/LiveFrameMonitor/Tests/Get-HelaProxySnapshot.Tests.ps1
```

### 6. Hot-reload sperimentale degli shader
`tools/ShaderHotReload/watch.mjs` osserva i dump `.dxil` della run e usa
`buildHelaOverrideStage` di Shader-Lab per tradurre gli hash nuovi. Copia nella
cartella override **solo** gli entry inclusi nel report di Shader-Lab, dopo aver
verificato l'hash del dump, lo SHA-256 del `.cso` e la validazione della coppia
VS/PS. La promozione è atomica; un override esistente con contenuto diverso non
viene sovrascritto. I rifiuti e gli staging report restano disponibili per
diagnosi.

Shader-Lab va compilato prima di avviare il satellite. `tsc` scrive
`dist\hela-pipeline.js` nella root di `sm6-to-sm5-mcp`; verificare che esista:

```powershell
$ShaderLabRoot = "D:\Ghidra MCP\Plugin\sm6-to-sm5-mcp"
Push-Location $ShaderLabRoot
try {
  npm run build
  if ($LASTEXITCODE -ne 0) { throw "Shader-Lab build failed" }
  if (-not (Test-Path -LiteralPath (Join-Path $ShaderLabRoot "dist\hela-pipeline.js") -PathType Leaf)) {
    throw "Build output dist\hela-pipeline.js not found"
  }
} finally {
  Pop-Location
}
```

Per avviare satellite e ProxyManager senza indovinare il run ID, usare due
terminali. Avviare prima il terminale 1: attende la nuova cartella
`launch-profile\dump` creata da ProxyManager e avvia il watcher appena i path
run-local esistono. Scegliere in `$Gpu` la GPU della run:

```powershell
# Terminale 1: avviare prima questo blocco e lasciarlo in attesa
$RepoRoot = "D:\Ghidra MCP\Hela-Export"
$Gpu = "GTX_950M" # usare GTX_1050TI sul PC con quella GPU
$RunRoot = Join-Path $RepoRoot "Hela_AI_20261109_1045\evidence\$Gpu\runs"
$SinceUtc = [DateTime]::UtcNow
$GameDir = "D:\SteamLibrary\steamapps\common\Hela\Hela\Binaries\Win64"
$ShaderLabModule = "D:\Ghidra MCP\Plugin\sm6-to-sm5-mcp\dist\hela-pipeline.js"
if (-not (Test-Path -LiteralPath $ShaderLabModule -PathType Leaf)) {
  throw "Shader-Lab module not found: $ShaderLabModule"
}

$Dump = $null
while ($null -eq $Dump) {
  $Dump = Get-ChildItem -LiteralPath $RunRoot -Directory -Recurse -Filter "dump" `
    -ErrorAction SilentlyContinue |
    Where-Object { $_.Parent.Name -eq "launch-profile" -and $_.CreationTimeUtc -ge $SinceUtc } |
    Sort-Object CreationTimeUtc -Descending |
    Select-Object -First 1
  if ($null -eq $Dump) { Start-Sleep -Milliseconds 250 }
}

$LaunchProfile = $Dump.Parent.FullName
$RunDirectory = Split-Path -Parent $LaunchProfile
$env:HELA_DUMP_DIR = $Dump.FullName
$env:HELA_OVERRIDES_DIR = Join-Path $LaunchProfile "overrides"
$env:HELA_STAGING_ROOT = Join-Path $RunDirectory "shader-hot-reload-staging"
$env:HELA_SHADERLAB_MODULE = $ShaderLabModule
$env:HELA_PROXY_LOG = Join-Path $GameDir "d3d12on11.log"
$Forge = Join-Path $RepoRoot "Hela_AI_20261109_1045\proxy-source\tools\ShaderHotReload"
npm --prefix $Forge start
```

Nel terminale 2 avviare ProxyManager con il package e il manifest della run:

```powershell
$RepoRoot = "D:\Ghidra MCP\Hela-Export"
$Gpu = "GTX_950M" # deve coincidere con il terminale 1
$Manager = Join-Path $RepoRoot "Hela_AI_20261109_1045\proxy-source\tools\LiveFrameMonitor\ProxyManager.ps1"
$RunRoot = Join-Path $RepoRoot "Hela_AI_20261109_1045\evidence\$Gpu\runs"
& $Manager -Action Run -VersionPath "<package path>" -ManifestPath "<run-manifest.json>" `
  -RunRoot $RunRoot -Present 400
```

Il `launchProfile.environment` del manifest deve contenere i flag di proxy
`D3D12ON11_DUMP_SHADERS=1`, `D3D12ON11_HOTRELOAD_ENABLED=1` e, facoltativamente,
`D3D12ON11_HOTRELOAD_INTERVAL_MS=750`, oltre a `D3D12ON11_DUMP=@RUN_DUMP@` e
`D3D12ON11_OVERRIDES=@RUN_OVERRIDES@`. Il proxy legge questi nomi senza suffisso
`_DIR`; il satellite usa invece `HELA_DUMP_DIR` e `HELA_OVERRIDES_DIR`. Dopo
aver modificato l'ambiente del profilo, ricalcolare il suo SHA-256: ProxyManager
rifiuta profili con fingerprint non corrispondente. Non basta impostare i flag
nel terminale, perché il launcher usa l'ambiente esplicito del manifest.

Il watcher salva per default `shaderforge.log` nello staging run-local; il
percorso può essere sostituito con `HELA_FORGE_LOG`. Dopo la fine della run,
fermare il watcher con `Ctrl+C`; la scansione iniziale recupera i dump già scritti.

In `BuildHelaStageOptions`, solo `dumpDir` e `stagingDir` sono obbligatorie;
`logPath`, `baselineManifestPath`, `baselineOverridesDir`, `runtimeDir`,
`bindingMapPath`, `testVersion`, `autoDisassemble`,
`requirePairValidationForPs`, `enableDumpInCandidateManifest`,
`addNewCandidatesToRequiredOverrides`, `onlyHashes` e `dxcPath` sono opzionali.
Se si passa un `baselineManifestPath` con override, la funzione richiede però
anche `baselineOverridesDir` a runtime. Il watcher passa i campi necessari e
non usa un baseline manifest.

Per un avvio manuale con una run già creata, impostare `HELA_DUMP_DIR` e
`HELA_OVERRIDES_DIR` ai corrispondenti path sotto `launch-profile`, impostare
`HELA_STAGING_ROOT`, `HELA_SHADERLAB_MODULE` e `HELA_PROXY_LOG` come sopra, poi
eseguire `npm --prefix tools/ShaderHotReload start` dalla root di `proxy-source`.

Il satellite salva un log persistente in `HELA_FORGE_LOG` (per default sotto
`HELA_STAGING_ROOT`), limita le traduzioni simultanee con
`HELA_FORGE_CONCURRENCY` (default `2`) e riprova gli errori fino a
`HELA_FORGE_RETRY_LIMIT` volte (default `2`, intervallo iniziale 3 secondi,
configurabile con `HELA_FORGE_RETRY_DELAY_MS`). Scrive un riepilogo `STATS`
ogni 15 secondi.
La cartella include un `package.json` senza dipendenze esterne:
`npm --prefix tools/ShaderHotReload test` esegue il test isolato e
`npm --prefix tools/ShaderHotReload start` avvia il watcher.

Il `launchProfile` del manifest usato da ProxyManager deve includere
`D3D12ON11_DUMP_SHADERS=1`, `D3D12ON11_HOTRELOAD_ENABLED=1` e, facoltativamente,
`D3D12ON11_HOTRELOAD_INTERVAL_MS=750`, oltre ai token run-local già richiesti
per `D3D12ON11_DUMP` e `D3D12ON11_OVERRIDES`. Aggiornare e ricalcolare lo SHA-256
del profilo dopo averne modificato l'ambiente; ProxyManager rifiuta profili con
fingerprint non corrispondente. L'hot-reload è disattivato per default nel
proxy. I controlli degli override sono limitati a quattro PSO per intervallo
globale tra chiamate `Present`; il budget viene azzerato dopo ogni `Present`,
non a ogni submission `ExecuteCommandLists`. Le prenotazioni sono sincronizzate
con il reset per mantenere il limite anche se submission e `Present` si
sovrappongono. Il test CTest `d3d12on11_hot_reload_budget_smoke` verifica il
limite concorrente e il ripristino del budget. Questo percorso è sperimentale:
validazione del `.cso` e ripresa del comando non dimostrano correttezza visiva
né stabilità del gioco.
Gli override generati dopo l'avvio non vengono aggiunti al manifest pre-run;
conservare i report in staging come evidenza e non trattare la run come pacchetto
riproducibile.
Il test del watcher usa un modulo Shader-Lab fittizio e non avvia il gioco:
`node --test tools/ShaderHotReload/watch.test.mjs`.
