# 仅供一次性 GitHub 托管运行器使用。只播放仓库样本，不采集麦克风。
$ErrorActionPreference = 'Stop'
if ($env:RUNNER_ENVIRONMENT -ne 'github-hosted') { throw 'Requires a disposable hosted runner' }
function Get-VerifiedFile($Url, $Path, $Hash) {
    Invoke-WebRequest -Uri $Url -OutFile $Path
    if ((Get-FileHash $Path -Algorithm SHA256).Hash -ne $Hash) { throw "Invalid SHA256 for $Path" }
}
$work = New-Item -ItemType Directory -Path "$env:RUNNER_TEMP/audio-output"
Set-Location $work
Get-VerifiedFile 'https://download.vb-audio.com/Download_CABLE/VBCABLE_Driver_Pack43.zip' 'cable.zip' '66fd0a4d9f4896ff41632b7e3d53892c085c4561f53e8ae8d0f0bc10eedd1cdd'
Get-VerifiedFile 'https://raw.githubusercontent.com/LABSN/sound-ci-helpers/20a2b9bbd21fd005d8fe89933901506dba84ea4e/windows/devcon.exe' 'devcon.exe' '97cff42f8c0fe4fbdf991273159516bf78090625a933c3983ebd6f62284e329a'
Expand-Archive cable.zip -DestinationPath driver
$signature = Get-AuthenticodeSignature ./driver/vbaudio_cable64_win7.cat
if ($signature.Status -ne 'Valid') { throw $signature.StatusMessage }
$publisher = $signature.SignerCertificate
$store = [System.Security.Cryptography.X509Certificates.X509Store]::new('TrustedPublisher', 'LocalMachine')
$store.Open('ReadWrite')
try {
    $added = !$store.Certificates.Contains($publisher)
    if ($added) { $store.Add($publisher) }
    ./devcon.exe install "$work/driver/vbMmeCable64_win7.inf" VBAudioVACWDM
    if ($LASTEXITCODE) { throw "Driver installation failed: $LASTEXITCODE" }
} finally {
    if ($added) { $store.Remove($publisher) }
    $store.Close()
}
Start-Service AudioEndpointBuilder, Audiosrv
foreach ($i in 1..30) {
    $outputs = @(Get-PnpDevice -PresentOnly | Where-Object {
        $_.Class -eq 'AudioEndpoint' -and $_.InstanceId -like '*{0.0.0.*' -and $_.Status -eq 'OK'
    })
    if ($outputs.Count -eq 1 -and $outputs[0].FriendlyName -like '*VB-Audio Virtual Cable*') {
        Write-Host $outputs[0].FriendlyName
        return
    }
    Start-Sleep 1
}
throw "Expected a single virtual output, found $($outputs.FriendlyName)"
