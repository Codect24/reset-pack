# mono-ecran-commun.ps1 : fonctions partagées des scripts mono-écran (Sunshine global_prep_cmd).
# Chargé (dot-source) par mono-ecran-on.ps1, mono-ecran-off.ps1 et reactiver-ecrans.ps1.
# Compatible Windows PowerShell 5.1. Outil : NirSoft MultiMonitorTool (doc : nirsoft.net/utils/multi_monitor_tool.html).
#
# Règles d'or :
#   1. ne JAMAIS désactiver l'écran capté (keepMonitor) ; dans le doute, ne rien désactiver ;
#   2. cibler les écrans par numéro de série / Monitor ID, jamais par un \\.\DISPLAYn fixé à l'avance ;
#   3. ne jamais lever d'exception vers Sunshine (les scripts sortent toujours en 0).
#
# Passage en 16:9 : l'écran gardé prend la forme de l'écran du client (ex. 34" 21:9 -> 16:9 pour EXODIUS), sinon
# Moonlight afficherait une image en bandeau. Résolution demandée par Moonlight (SUNSHINE_CLIENT_WIDTH/HEIGHT), sinon
# celles de repli (settings.json). L'undo remet la résolution d'origine (/LoadConfig, puis contrôle explicite).
#
# Données : %LOCALAPPDATA%\ResetPack\ (remote.log + mono-ecran\agencement.cfg + mono-ecran\etat.json).
# $env:RESETPACK_REMOTE_DIR remplace ce dossier (tests).

if (-not $script:MonoCaller) { $script:MonoCaller = 'mono-ecran' }

function Get-MonoDataDir {
    if ($env:RESETPACK_REMOTE_DIR) { return $env:RESETPACK_REMOTE_DIR }
    $base = $env:LOCALAPPDATA
    if (-not $base) { $base = Join-Path $env:USERPROFILE 'AppData\Local' }
    return (Join-Path $base 'ResetPack')
}

function Get-MonoStateDir {
    $dir = Join-Path (Get-MonoDataDir) 'mono-ecran'
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    return $dir
}

function Write-MonoLog {
    # Journal append-only, rotation à 1 Mo. Ne lève jamais d'exception.
    param([Parameter(Mandatory)][string]$Message, [string]$Level = 'INFO')
    try {
        $dir = Get-MonoDataDir
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        $log = Join-Path $dir 'remote.log'
        if ((Test-Path -LiteralPath $log) -and ((Get-Item -LiteralPath $log).Length -gt 1MB)) {
            Move-Item -LiteralPath $log -Destination "$log.old" -Force
        }
        $line = '{0:yyyy-MM-dd HH:mm:ss} [{1}] [{2}] {3}' -f (Get-Date), $Level, $script:MonoCaller, $Message
        [IO.File]::AppendAllText($log, $line + [Environment]::NewLine, (New-Object Text.UTF8Encoding $false))
    } catch {
        Write-Verbose "journal indisponible : $($_.Exception.Message)"
    }
}

function Get-MonoSetting {
    # Réglages lus dans <dossier des scripts>\settings.json (écrit par modules\17-remote.ps1), avec valeurs par défaut.
    param([Parameter(Mandatory)][string]$Dir)
    $s = [ordered]@{
        mmtPath     = [IO.Path]::GetFullPath((Join-Path $Dir '..\MultiMonitorTool\MultiMonitorTool.exe'))
        keepMonitor = 'primary'
        taskOn      = 'ResetPack-MonoEcranOn'
        taskOff     = 'ResetPack-MonoEcranOff'
        taskRescue  = 'ResetPack-ReactiverEcrans'
        settleMs    = 1500
        timeoutSec  = 20
        # 'client' = résolution demandée par Moonlight puis repli ; 'fixed' = repli seulement ; 'off' = ne pas toucher
        resolution         = 'client'
        resolutionFallback = @('2560x1440', '1920x1080')
    }
    $file = Join-Path $Dir 'settings.json'
    if (Test-Path -LiteralPath $file) {
        try {
            $j = Get-Content -LiteralPath $file -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($p in $j.PSObject.Properties) {
                if ($null -ne $p.Value -and "$($p.Value)" -ne '') { $s[$p.Name] = $p.Value }
            }
        } catch {
            Write-MonoLog "settings.json illisible ($($_.Exception.Message)) : valeurs par défaut" 'WARN'
        }
    }
    return [pscustomobject]$s
}

function Test-NeedsRelay {
    # $true si on tourne en session 0 ou en SYSTEM (service Sunshine) : MultiMonitorTool doit alors
    # s'exécuter dans la session de l'utilisateur, via une tâche planifiée.
    try {
        $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $session = [Diagnostics.Process]::GetCurrentProcess().SessionId
        return (($session -eq 0) -or ($sid -eq 'S-1-5-18'))
    } catch {
        return $false
    }
}

function Invoke-MonoRelay {
    # Lance la tâche planifiée (contexte utilisateur) qui fera le travail à notre place. Asynchrone.
    param([Parameter(Mandatory)][string]$TaskName)
    $ErrorActionPreference = 'Continue'
    Write-MonoLog "session 0 / SYSTEM : relais vers la tâche planifiée '$TaskName'"
    try {
        $out = (& schtasks.exe /run /tn $TaskName 2>&1) | Out-String
        if ($LASTEXITCODE -ne 0) { Write-MonoLog "schtasks /run '$TaskName' a échoué (code $LASTEXITCODE) : $($out.Trim())" 'ERREUR' }
    } catch {
        Write-MonoLog "relais impossible : $($_.Exception.Message)" 'ERREUR'
    }
}

function ConvertTo-MmtArgumentString {
    # Start-Process (PS 5.1) concatène les arguments sans les citer : on cite ceux qui contiennent des espaces.
    param([string[]]$Arguments)
    $parts = foreach ($a in $Arguments) {
        if ($a -match '[\s"]') { '"' + ($a -replace '"', '\"') + '"' } else { $a }
    }
    return (@($parts) -join ' ')
}

function Invoke-Mmt {
    # Lance MultiMonitorTool et ATTEND sa fin (c'est une appli GUI : '&' n'attendrait pas), avec délai max.
    # Renvoie $true si l'outil s'est terminé, $false sinon. Ne lève jamais d'exception.
    param(
        [Parameter(Mandatory)][string]$Exe,
        [Parameter(Mandatory)][string[]]$Arguments,
        [int]$TimeoutSec = 20
    )
    $line = ConvertTo-MmtArgumentString -Arguments $Arguments
    try {
        $p = Start-Process -FilePath $Exe -ArgumentList $line -PassThru -WindowStyle Hidden
        $null = $p.Handle   # garde le handle : sinon ExitCode reste vide
        if (-not $p.WaitForExit($TimeoutSec * 1000)) {
            try { $p.Kill() } catch { Write-Verbose 'kill impossible' }
            Write-MonoLog "MultiMonitorTool $line : délai dépassé (${TimeoutSec}s), processus arrêté" 'ERREUR'
            return $false
        }
        Write-MonoLog "MultiMonitorTool $line -> code $($p.ExitCode)"
        return $true
    } catch {
        Write-MonoLog "MultiMonitorTool $line impossible : $($_.Exception.Message)" 'ERREUR'
        return $false
    }
}

function Get-MonoField {
    # Première colonne présente parmi $Names (CSV : 'Monitor ID' ; XML : 'monitor_id'). Insensible à la casse.
    param($Row, [string[]]$Names)
    foreach ($n in $Names) {
        $p = $Row.PSObject.Properties[$n]
        if ($p) { return ("$($p.Value)").Trim() }
    }
    return ''
}

function ConvertTo-MonoBool {
    param($Value)
    return ("$Value".Trim() -match '^(yes|oui|true|1)$')
}

function ConvertTo-MonitorList {
    # Lignes brutes MultiMonitorTool (/scomma ou /sxml) -> objets normalisés.
    param([object[]]$Rows)
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($r in $Rows) {
        if ($null -eq $r) { continue }
        $name = Get-MonoField $r @('Name', 'name')
        $mid = Get-MonoField $r @('Monitor ID', 'monitor_id')
        if (-not $name -and -not $mid) { continue }
        $w = 0; $h = 0; $hz = 0
        $res = ConvertTo-MonoMode (Get-MonoField $r @('Resolution', 'resolution'))
        if ($res) { $w = $res.Width; $h = $res.Height }
        if ((Get-MonoField $r @('Frequency', 'frequency')) -match '(\d+)') { $hz = [int]$Matches[1] }
        $list.Add([pscustomobject]@{
                Name         = $name
                Active       = ConvertTo-MonoBool (Get-MonoField $r @('Active', 'active'))
                Disconnected = ConvertTo-MonoBool (Get-MonoField $r @('Disconnected', 'disconnected'))
                Primary      = ConvertTo-MonoBool (Get-MonoField $r @('Primary', 'primary'))
                MonitorId    = $mid
                ShortId      = Get-MonoField $r @('Short Monitor ID', 'short_monitor_id')
                Serial       = Get-MonoField $r @('Monitor Serial Number', 'monitor_serial_number')
                MonitorName  = Get-MonoField $r @('Monitor Name', 'monitor_name')
                Width        = $w
                Height       = $h
                Frequency    = $hz
            })
    }
    return $list.ToArray()
}

function Get-MonitorList {
    # Liste les écrans : /scomma (CSV avec en-tête) ; si l'en-tête manque, repli sur /sxml (auto-descriptif).
    param(
        [Parameter(Mandatory)][string]$Exe,
        [Parameter(Mandatory)][string]$WorkDir,
        [int]$TimeoutSec = 20
    )
    $csv = Join-Path $WorkDir 'ecrans.csv'
    Remove-Item -LiteralPath $csv -Force -ErrorAction SilentlyContinue
    if ((Invoke-Mmt -Exe $Exe -Arguments @('/scomma', $csv) -TimeoutSec $TimeoutSec) -and (Test-Path -LiteralPath $csv)) {
        try {
            $rows = @(Import-Csv -LiteralPath $csv)
            if ($rows.Count -gt 0 -and $rows[0].PSObject.Properties['Name'] -and $rows[0].PSObject.Properties['Active']) {
                return (ConvertTo-MonitorList -Rows $rows)
            }
            Write-MonoLog '/scomma sans en-tête exploitable : repli sur /sxml' 'WARN'
        } catch {
            Write-MonoLog "CSV illisible : $($_.Exception.Message)" 'WARN'
        }
    }
    $xmlPath = Join-Path $WorkDir 'ecrans.xml'
    Remove-Item -LiteralPath $xmlPath -Force -ErrorAction SilentlyContinue
    if ((Invoke-Mmt -Exe $Exe -Arguments @('/sxml', $xmlPath) -TimeoutSec $TimeoutSec) -and (Test-Path -LiteralPath $xmlPath)) {
        try {
            $doc = New-Object System.Xml.XmlDocument
            $doc.Load($xmlPath)
            $rows = foreach ($item in $doc.SelectNodes('//item')) {
                $h = [ordered]@{}
                foreach ($c in $item.ChildNodes) { if ($c.NodeType -eq 'Element') { $h[$c.LocalName] = $c.InnerText } }
                [pscustomobject]$h
            }
            return (ConvertTo-MonitorList -Rows @($rows))
        } catch {
            Write-MonoLog "XML illisible : $($_.Exception.Message)" 'ERREUR'
        }
    }
    return @()
}

function Format-MonoMonitor {
    param($Monitor)
    $flags = @()
    if ($Monitor.Active) { $flags += 'actif' } else { $flags += 'inactif' }
    if ($Monitor.Primary) { $flags += 'principal' }
    if ($Monitor.Disconnected) { $flags += 'débranché' }
    return ('{0} [{1}] sn={2} id={3}' -f $Monitor.Name, ($flags -join ','), $Monitor.Serial, $Monitor.MonitorId)
}

function Test-SameMonitor {
    param($A, $B)
    if ($A.MonitorId -and $B.MonitorId) { return ($A.MonitorId -ieq $B.MonitorId) }
    return ($A.Name -and ($A.Name -ieq $B.Name))
}

function Find-KeptMonitor {
    # L'écran à garder : 'primary' (ou vide) = l'écran principal actif ; sinon correspondance EXACTE et UNIQUE
    # sur le numéro de série, le Monitor ID, le Short Monitor ID, le nom d'écran ou \\.\DISPLAYn. Ambigu -> $null.
    param([object[]]$Monitors, [string]$Keep)
    $connected = @($Monitors | Where-Object { -not $_.Disconnected })
    if ((-not $Keep) -or ($Keep -ieq 'primary')) {
        $p = @($connected | Where-Object { $_.Primary -and $_.Active })
        if ($p.Count -eq 1) { return $p[0] }
        return $null
    }
    $hits = @($connected | Where-Object {
            ($Keep -ieq $_.Serial) -or ($Keep -ieq $_.MonitorId) -or ($Keep -ieq $_.ShortId) -or
            ($Keep -ieq $_.Name) -or ($Keep -ieq $_.MonitorName)
        })
    if ($hits.Count -eq 1) { return $hits[0] }
    if ($hits.Count -gt 1) { Write-MonoLog "keepMonitor '$Keep' désigne $($hits.Count) écrans (ambigu) : mets le Monitor ID complet" 'ERREUR' }
    return $null
}

function Get-MonitorTargetId {
    # Identifiant à passer à MultiMonitorTool : numéro de série s'il est UNIQUE, sinon Monitor ID, sinon nom
    # (\\.\DISPLAYn, résolu à l'instant : jamais stocké dans la config). $null si rien de fiable.
    param([Parameter(Mandatory)]$Monitor, [object[]]$Monitors)
    foreach ($field in @('Serial', 'MonitorId', 'Name')) {
        $v = "$($Monitor.$field)".Trim()
        if ((-not $v) -or ($v -match '^(0+|n/?a|-|none)$')) { continue }
        $same = @($Monitors | Where-Object { "$($_.$field)".Trim() -ieq $v })
        if ($same.Count -eq 1) { return $v }
    }
    return $null
}

function Get-MonitorToDisable {
    # Identifiants des écrans à désactiver : actifs, branchés, différents de l'écran gardé. L'identifiant choisi
    # ne doit désigner AUCUN attribut de l'écran gardé (sinon MultiMonitorTool pourrait l'éteindre aussi).
    param([object[]]$Monitors, [Parameter(Mandatory)]$Kept)
    $keptKeys = @(@($Kept.Serial, $Kept.MonitorId, $Kept.ShortId, $Kept.Name, $Kept.MonitorName) | Where-Object { $_ })
    $ids = New-Object System.Collections.Generic.List[string]
    foreach ($m in $Monitors) {
        if (Test-SameMonitor $m $Kept) { continue }
        if ((-not $m.Active) -or $m.Disconnected) { continue }
        $id = Get-MonitorTargetId -Monitor $m -Monitors $Monitors
        if (-not $id) { Write-MonoLog "écran $($m.Name) sans identifiant fiable : laissé actif" 'WARN'; continue }
        if ($keptKeys -contains $id) { Write-MonoLog "l'identifiant '$id' désigne aussi l'écran gardé : $($m.Name) laissé actif" 'WARN'; continue }
        $ids.Add($id)
    }
    return $ids.ToArray()
}

function Save-MonoState {
    # $Resolution : $null, ou { from = '3440x1440' ; fromHz = 144 ; applied = '2560x1440' ou $null }.
    param([Parameter(Mandatory)][string]$Path, [string]$Kept, [string[]]$Disabled = @(), $Resolution)
    $state = [ordered]@{ date = (Get-Date).ToString('s'); kept = $Kept; disabled = @($Disabled); resolution = $Resolution }
    [IO.File]::WriteAllText($Path, ($state | ConvertTo-Json -Depth 4), (New-Object Text.UTF8Encoding $false))
}

function Read-MonoState {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try { return (Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return $null }
}

# ============================================================================
# Passage en 16:9 (forme de l'écran du client)
# ============================================================================
function ConvertTo-MonoMode {
    # « 3440 X 1440 » (MultiMonitorTool), « 2560x1440 » (config) -> { Width ; Height }. $null si illisible.
    param([AllowNull()][AllowEmptyString()][string]$Text)
    if ("$Text" -match '(\d{3,5})\s*[xX\u00D7]\s*(\d{3,5})') {
        return [pscustomobject]@{ Width = [int]$Matches[1]; Height = [int]$Matches[2] }
    }
    return $null
}

function Format-MonoMode {
    param($Mode)
    return ('{0}x{1}' -f $Mode.Width, $Mode.Height)
}

function Get-StreamClientMode {
    # Résolution demandée par Moonlight : Sunshine la passe aux commandes de préparation (SUNSHINE_CLIENT_WIDTH,
    # SUNSHINE_CLIENT_HEIGHT, SUNSHINE_CLIENT_FPS). Via le relais (tâche planifiée), ces variables sont perdues :
    # on relit alors client.json, déposé dans $Dir par le script lancé par Sunshine, s'il a moins de $MaxAgeSec s.
    param([string]$Dir, [int]$MaxAgeSec = 120)
    $w = 0; $h = 0; $fps = 0
    if ([int]::TryParse("$env:SUNSHINE_CLIENT_WIDTH", [ref]$w) -and [int]::TryParse("$env:SUNSHINE_CLIENT_HEIGHT", [ref]$h) -and
        ($w -gt 0) -and ($h -gt 0)) {
        $null = [int]::TryParse("$env:SUNSHINE_CLIENT_FPS", [ref]$fps)
        return [pscustomobject]@{ Width = $w; Height = $h; Fps = $fps; Source = 'sunshine' }
    }
    if (-not $Dir) { return $null }
    $file = Join-Path $Dir 'client.json'
    if (-not (Test-Path -LiteralPath $file)) { return $null }
    try {
        $j = Get-Content -LiteralPath $file -Raw -Encoding UTF8 | ConvertFrom-Json
        $age = ((Get-Date) - [datetime]$j.date).TotalSeconds
        if (($age -ge 0) -and ($age -le $MaxAgeSec) -and ([int]$j.width -gt 0) -and ([int]$j.height -gt 0)) {
            return [pscustomobject]@{ Width = [int]$j.width; Height = [int]$j.height; Fps = [int]$j.fps; Source = 'relais' }
        }
    } catch {
        Write-MonoLog "client.json illisible ($($_.Exception.Message)) : résolutions de repli" 'WARN'
    }
    return $null
}

function Save-StreamClientMode {
    # Avant le relais : dépose la résolution du client pour la tâche planifiée, qui ne voit pas les variables de Sunshine.
    param([Parameter(Mandatory)][string]$Dir, $Client)
    if ((-not $Client) -or ($Client.Source -ne 'sunshine')) { return }
    try {
        $j = [ordered]@{ date = (Get-Date).ToString('s'); width = $Client.Width; height = $Client.Height; fps = $Client.Fps }
        [IO.File]::WriteAllText((Join-Path $Dir 'client.json'), ($j | ConvertTo-Json), (New-Object Text.UTF8Encoding $false))
    } catch {
        Write-MonoLog "client.json non écrit ($($_.Exception.Message)) : la tâche prendra les résolutions de repli" 'WARN'
    }
}

function Get-StreamModeCandidate {
    # Modes à essayer sur l'écran gardé pour que l'image ait la forme de l'écran du client (ex. 21:9 -> 16:9).
    # Rien si la fonction est coupée, si la résolution de l'écran est illisible, ou s'il a déjà la bonne forme
    # (écart de ratio < 0,05). Ordre : la résolution demandée par Moonlight (mode 'client'), puis celles de repli.
    # Jamais plus grand que la résolution actuelle (pas de suréchantillonnage), jamais elle-même, 3 essais au plus.
    param([Parameter(Mandatory)]$Kept, [Parameter(Mandatory)]$Settings, $Client)
    $mode = ("$($Settings.resolution)").Trim().ToLower()
    if ($mode -notin @('client', 'fixed')) { return @() }
    if ((-not $Kept.Width) -or (-not $Kept.Height)) {
        Write-MonoLog "résolution de l'écran gardé illisible : pas de passage en 16:9" 'WARN'
        return @()
    }
    $list = New-Object System.Collections.Generic.List[object]
    if (($mode -eq 'client') -and $Client -and ($Client.Width -gt 0) -and ($Client.Height -gt 0)) {
        $list.Add([pscustomobject]@{ Width = [int]$Client.Width; Height = [int]$Client.Height })
    }
    foreach ($f in @($Settings.resolutionFallback)) {
        $m = ConvertTo-MonoMode ([string]$f)
        if ($m) { $list.Add($m) } elseif ($f) { Write-MonoLog "résolution de repli illisible : '$f'" 'WARN' }
    }
    if ($list.Count -eq 0) { return @() }
    $target = $list[0].Width / $list[0].Height
    if ([math]::Abs(($Kept.Width / $Kept.Height) - $target) -lt 0.05) { return @() }
    $seen = @{}
    $out = New-Object System.Collections.Generic.List[object]
    foreach ($m in $list) {
        $key = Format-MonoMode $m
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        if (($m.Width -gt $Kept.Width) -or ($m.Height -gt $Kept.Height)) { continue }
        if (($m.Width -eq $Kept.Width) -and ($m.Height -eq $Kept.Height)) { continue }
        $out.Add($m)
        if ($out.Count -ge 3) { break }
    }
    return $out.ToArray()
}

function Find-MonitorById {
    # Écran désigné par un identifiant MultiMonitorTool (n° de série, Monitor ID, Short ID, \\.\DISPLAYn). Unique ou $null.
    param([object[]]$Monitors, [string]$Id)
    if (-not $Id) { return $null }
    $hits = @($Monitors | Where-Object { ($Id -ieq $_.Serial) -or ($Id -ieq $_.MonitorId) -or ($Id -ieq $_.ShortId) -or ($Id -ieq $_.Name) })
    if ($hits.Count -eq 1) { return $hits[0] }
    return $null
}

function Invoke-StreamMode {
    # Applique le 1er mode accepté sur l'écran gardé (et lui seul), vérifié en relisant la liste des écrans.
    # D'abord à la fréquence actuelle (garder 144 Hz), puis sans fréquence si Windows refuse.
    # Renvoie le mode appliqué ('2560x1440') ou $null.
    param(
        [Parameter(Mandatory)]$Settings,
        [Parameter(Mandatory)][string]$KeptId,
        [object[]]$Candidates,
        [int]$Hz,
        [Parameter(Mandatory)][string]$WorkDir
    )
    $exe = [string]$Settings.mmtPath
    $timeout = [int]$Settings.timeoutSec
    if ($KeptId -match '\s') {
        Write-MonoLog "identifiant de l'écran gardé avec espace ('$KeptId') : /SetMonitors impossible, résolution inchangée" 'WARN'
        return $null
    }
    foreach ($m in @($Candidates)) {
        $base = 'Name={0} Width={1} Height={2}' -f $KeptId, $m.Width, $m.Height
        $specs = @($base)
        if ($Hz -gt 0) { $specs = @("$base DisplayFrequency=$Hz", $base) }
        foreach ($spec in $specs) {
            $null = Invoke-Mmt -Exe $exe -Arguments @('/SetMonitors', $spec) -TimeoutSec $timeout
            Start-Sleep -Milliseconds ([int]$Settings.settleMs)
            $now = Find-MonitorById -Monitors @(Get-MonitorList -Exe $exe -WorkDir $WorkDir -TimeoutSec $timeout) -Id $KeptId
            if ($now -and ($now.Width -eq $m.Width) -and ($now.Height -eq $m.Height)) {
                Write-MonoLog "résolution du stream : $(Format-MonoMode $m) ($spec)"
                return (Format-MonoMode $m)
            }
        }
        Write-MonoLog "mode $(Format-MonoMode $m) refusé par l'écran ou le pilote" 'WARN'
    }
    return $null
}

function Restore-StreamMode {
    # Filet de l'undo : si /LoadConfig n'a pas remis la résolution d'origine de l'écran gardé, on la remet.
    param([Parameter(Mandatory)]$Settings, $State, [Parameter(Mandatory)][string]$WorkDir)
    if ((-not $State) -or (-not $State.resolution) -or (-not $State.resolution.from)) { return }
    $from = ConvertTo-MonoMode ([string]$State.resolution.from)
    $id = [string]$State.kept
    if ((-not $from) -or (-not $id)) { return }
    $exe = [string]$Settings.mmtPath
    $timeout = [int]$Settings.timeoutSec
    $hz = [int]$State.resolution.fromHz
    $base = 'Name={0} Width={1} Height={2}' -f $id, $from.Width, $from.Height
    $specs = @($null, $base)
    if ($hz -gt 0) { $specs = @($null, "$base DisplayFrequency=$hz", $base) }
    foreach ($spec in $specs) {
        if ($spec) { $null = Invoke-Mmt -Exe $exe -Arguments @('/SetMonitors', $spec) -TimeoutSec $timeout }
        Start-Sleep -Milliseconds ([int]$Settings.settleMs)
        $now = Find-MonitorById -Monitors @(Get-MonitorList -Exe $exe -WorkDir $WorkDir -TimeoutSec $timeout) -Id $id
        if (-not $now) { Write-MonoLog "écran gardé '$id' introuvable : résolution d'origine non vérifiée" 'WARN'; return }
        if (($now.Width -eq $from.Width) -and ($now.Height -eq $from.Height)) {
            if ($spec) { Write-MonoLog "résolution d'origine remise : $($State.resolution.from) ($spec)" }
            else { Write-MonoLog "résolution d'origine en place ($($State.resolution.from))" }
            return
        }
    }
    Write-MonoLog "résolution d'origine $($State.resolution.from) NON remise : Paramètres > Affichage, ou reactiver-ecrans" 'ERREUR'
}

function Invoke-MonoEcranOn {
    # « Do » : sauvegarde l'agencement, désactive tous les écrans sauf celui capté, puis donne à l'écran gardé la forme
    # de l'écran du client (ex. 21:9 -> 16:9). $Client : résolution demandée par Moonlight (Get-StreamClientMode).
    # Renvoie un statut.
    param([Parameter(Mandatory)]$Settings, $Client)
    $exe = [string]$Settings.mmtPath
    $timeout = [int]$Settings.timeoutSec
    if (-not (Test-Path -LiteralPath $exe)) {
        Write-MonoLog "MultiMonitorTool introuvable ($exe) : aucun écran touché" 'ERREUR'
        return 'outil-absent'
    }
    $stateDir = Get-MonoStateDir
    $cfg = Join-Path $stateDir 'agencement.cfg'
    $stateFile = Join-Path $stateDir 'etat.json'

    $mons = @(Get-MonitorList -Exe $exe -WorkDir $stateDir -TimeoutSec $timeout)
    if ($mons.Count -eq 0) {
        Write-MonoLog 'liste des écrans vide ou illisible : aucun écran touché' 'ERREUR'
        return 'liste-vide'
    }
    Write-MonoLog ('écrans : ' + (($mons | ForEach-Object { Format-MonoMonitor $_ }) -join ' | '))

    $kept = Find-KeptMonitor -Monitors $mons -Keep ([string]$Settings.keepMonitor)
    if (-not $kept) {
        Write-MonoLog "écran à garder '$($Settings.keepMonitor)' introuvable, ambigu ou inactif : aucun écran touché" 'ERREUR'
        return 'ecran-garde-introuvable'
    }
    $targets = @(Get-MonitorToDisable -Monitors $mons -Kept $kept)
    if ($Client) { Write-MonoLog "client : $(Format-MonoMode $Client) ($($Client.Source))" }
    $modes = @(Get-StreamModeCandidate -Kept $kept -Settings $Settings -Client $Client)
    if (($targets.Count -eq 0) -and ($modes.Count -eq 0)) {
        Write-MonoLog "déjà en mono-écran ($($kept.Name)) à la bonne forme : rien à faire"
        return 'deja-mono'
    }

    # Sauvegarde de l'agencement COMPLET (résolutions comprises). Si un mono-écran est déjà engagé (undo jamais
    # joué), on garde la sauvegarde d'origine : en refaire une figerait l'agencement réduit ou la résolution 16:9.
    $prev = Read-MonoState -Path $stateFile
    $inactive = @($mons | Where-Object { (-not $_.Active) -and (-not $_.Disconnected) })
    $engaged = $false
    if ($prev -and (Test-Path -LiteralPath $cfg)) {
        if ($inactive.Count -gt 0) { $engaged = $true }
        elseif ($prev.resolution -and $prev.resolution.applied -and ((Format-MonoMode $kept) -eq [string]$prev.resolution.applied)) { $engaged = $true }
    }
    if ($engaged) {
        Write-MonoLog "mono-écran déjà engagé : agencement d'origine conservé"
    } else {
        Remove-Item -LiteralPath $cfg -Force -ErrorAction SilentlyContinue
        $null = Invoke-Mmt -Exe $exe -Arguments @('/SaveConfig', $cfg) -TimeoutSec $timeout
        if (-not (Test-Path -LiteralPath $cfg)) {
            Write-MonoLog "sauvegarde de l'agencement impossible : aucun écran touché" 'ERREUR'
            return 'sauvegarde-ko'
        }
    }

    $keptId = Get-MonitorTargetId -Monitor $kept -Monitors $mons
    if (-not $keptId) { $keptId = $kept.Name }
    # Ce que l'undo devra défaire : écrans désactivés (cumulés si déjà engagé) + résolution d'origine.
    $disabledAll = New-Object System.Collections.Generic.List[string]
    if ($engaged) { foreach ($d in @($prev.disabled)) { if ($d -and -not $disabledAll.Contains([string]$d)) { $disabledAll.Add([string]$d) } } }
    foreach ($t in $targets) { if (-not $disabledAll.Contains($t)) { $disabledAll.Add($t) } }
    $res = $null
    if ($engaged -and $prev.resolution -and $prev.resolution.from) {
        $res = [ordered]@{ from = [string]$prev.resolution.from; fromHz = [int]$prev.resolution.fromHz; applied = $prev.resolution.applied }
    } elseif ($modes.Count -gt 0) {
        $res = [ordered]@{ from = (Format-MonoMode $kept); fromHz = [int]$kept.Frequency; applied = $null }
    }
    # L'état est écrit AVANT toute action : l'undo et le secours sauront quoi défaire même si la suite plante.
    Save-MonoState -Path $stateFile -Kept $keptId -Disabled $disabledAll.ToArray() -Resolution $res

    if ($targets.Count -gt 0) {
        if (-not $kept.Primary) {
            # Windows ne peut pas désactiver l'écran principal : l'écran gardé le devient d'abord.
            $null = Invoke-Mmt -Exe $exe -Arguments @('/SetPrimary', $keptId) -TimeoutSec $timeout
        }
        $null = Invoke-Mmt -Exe $exe -Arguments (@('/disable') + $targets) -TimeoutSec $timeout
        Write-MonoLog "désactivés : $($targets -join ', ') ; gardé : $keptId"

        # Contrôle : l'écran gardé doit rester actif, sinon restauration immédiate (pas de bureau noir).
        Start-Sleep -Milliseconds ([int]$Settings.settleMs)
        $after = @(Get-MonitorList -Exe $exe -WorkDir $stateDir -TimeoutSec $timeout)
        if ($after.Count -eq 0) {
            Write-MonoLog 'contrôle après /disable impossible (liste vide) : résolution laissée telle quelle' 'WARN'
            return 'ok-non-verifie'
        }
        $k2 = @($after | Where-Object { Test-SameMonitor $_ $kept }) | Select-Object -First 1
        if ((-not $k2) -or (-not $k2.Active)) {
            Write-MonoLog "ALERTE : l'écran gardé n'est plus actif après /disable -> restauration complète" 'ERREUR'
            $null = Invoke-MonoEcranOff -Settings $Settings -Rescue
            return 'restaure'
        }
    }

    if ($modes.Count -gt 0) {
        $applied = Invoke-StreamMode -Settings $Settings -KeptId $keptId -Candidates $modes -Hz ([int]$kept.Frequency) -WorkDir $stateDir
        if ($applied) {
            $res.applied = $applied
            Save-MonoState -Path $stateFile -Kept $keptId -Disabled $disabledAll.ToArray() -Resolution $res
        } else {
            $tried = ($modes | ForEach-Object { Format-MonoMode $_ }) -join ', '
            Write-MonoLog "aucun des modes $tried accepté : stream à la résolution actuelle ($(Format-MonoMode $kept))" 'WARN'
        }
    }
    return 'ok'
}

function Invoke-MonoEcranOff {
    # « Undo » : réactive les écrans puis recharge l'agencement exact.
    # -Rescue (reactiver-ecrans) : réactive TOUS les écrans, même sans état mémorisé, puis tente /LoadConfig.
    param([Parameter(Mandatory)]$Settings, [switch]$Rescue)
    $exe = [string]$Settings.mmtPath
    $timeout = [int]$Settings.timeoutSec
    if (-not (Test-Path -LiteralPath $exe)) {
        Write-MonoLog "MultiMonitorTool introuvable ($exe) : rien restauré" 'ERREUR'
        return 'outil-absent'
    }
    $stateDir = Get-MonoStateDir
    $cfg = Join-Path $stateDir 'agencement.cfg'
    $stateFile = Join-Path $stateDir 'etat.json'
    $state = Read-MonoState -Path $stateFile
    if ((-not $Rescue) -and (-not $state)) {
        Write-MonoLog "aucun mono-écran engagé (pas d'état) : rien à restaurer"
        return 'rien'
    }

    $ids = New-Object System.Collections.Generic.List[string]
    if ($state) {
        foreach ($d in @($state.disabled)) { if ($d -and -not $ids.Contains([string]$d)) { $ids.Add([string]$d) } }
    }
    $mons = @(Get-MonitorList -Exe $exe -WorkDir $stateDir -TimeoutSec $timeout)
    foreach ($m in $mons) {
        if ($m.Disconnected) { continue }
        if ($m.Active -and -not $Rescue) { continue }
        $id = Get-MonitorTargetId -Monitor $m -Monitors $mons
        if ($id -and -not $ids.Contains($id)) { $ids.Add($id) }
    }
    if ($Rescue -and $mons.Count -eq 0 -and $ids.Count -eq 0) {
        Write-MonoLog 'liste illisible et aucun état : on tente /enable 1 à 6' 'WARN'
        foreach ($n in 1..6) { $ids.Add([string]$n) }
    }
    if ($ids.Count -gt 0) {
        $null = Invoke-Mmt -Exe $exe -Arguments (@('/enable') + $ids.ToArray()) -TimeoutSec $timeout
        Write-MonoLog "réactivés : $($ids -join ', ')"
    } else {
        Write-MonoLog 'aucun écran désactivé détecté'
    }

    if (Test-Path -LiteralPath $cfg) {
        Start-Sleep -Milliseconds ([int]$Settings.settleMs)
        $null = Invoke-Mmt -Exe $exe -Arguments @('/LoadConfig', $cfg) -TimeoutSec $timeout
        Write-MonoLog "agencement rechargé ($cfg)"
    } else {
        Write-MonoLog "pas d'agencement sauvegardé : écrans réactivés sans recharger la disposition" 'WARN'
    }
    Restore-StreamMode -Settings $Settings -State $state -WorkDir $stateDir
    Remove-Item -LiteralPath $stateFile -Force -ErrorAction SilentlyContinue
    return 'ok'
}
