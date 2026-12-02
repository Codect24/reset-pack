# mono-ecran-on.ps1 : commande « do » du global_prep_cmd de Sunshine (début de stream).
# Sauvegarde l'agencement des écrans, désactive tous ceux que Sunshine ne capte pas (keepMonitor), puis donne à
# l'écran gardé la forme de l'écran du client (ex. 34" 21:9 -> 16:9) : résolution demandée par Moonlight
# (SUNSHINE_CLIENT_WIDTH/HEIGHT), sinon les résolutions de repli de settings.json.
# Lancé en session 0 / SYSTEM : relais vers la tâche planifiée ResetPack-MonoEcranOn (contexte utilisateur) ;
# la résolution du client lui est passée par client.json (la tâche ne voit pas les variables de Sunshine).
# Sort TOUJOURS en 0 : un échec ne doit pas empêcher Sunshine d'ouvrir la session.
# Journal : %LOCALAPPDATA%\ResetPack\remote.log
[CmdletBinding()]
param(
    [string]$KeepMonitor,   # surcharge ponctuelle de keepMonitor (settings.json)
    [switch]$NoRelay        # posé par la tâche planifiée : ne pas relayer une seconde fois
)
$script:MonoCaller = 'mono-ecran-on'
try {
    . (Join-Path $PSScriptRoot 'mono-ecran-commun.ps1')
    $settings = Get-MonoSetting -Dir $PSScriptRoot
    if ($KeepMonitor) { $settings.keepMonitor = $KeepMonitor }
    $client = Get-StreamClientMode -Dir $PSScriptRoot
    if ((-not $NoRelay) -and (Test-NeedsRelay)) {
        Save-StreamClientMode -Dir $PSScriptRoot -Client $client
        Invoke-MonoRelay -TaskName ([string]$settings.taskOn)
    } else {
        $result = Invoke-MonoEcranOn -Settings $settings -Client $client
        Write-MonoLog "terminé : $result"
    }
} catch {
    try { Write-MonoLog "erreur inattendue : $($_.Exception.Message)" 'ERREUR' } catch { Write-Verbose 'journal indisponible' }
}
exit 0
