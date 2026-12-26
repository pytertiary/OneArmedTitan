# Copies only this project's UE4SS gameplay script and enable marker.
[CmdletBinding()]
param(
    [string]$GameRoot='C:\Program Files (x86)\Steam\steamapps\common\One-armed robber',
    [switch]$CheckOnly
)
$ErrorActionPreference='Stop'
$root=Join-Path $GameRoot 'OAR\Binaries\Win64'
$loader=Join-Path $root 'ue4ss'
if (!(Test-Path -LiteralPath (Join-Path $root 'OAR-Win64-Shipping.exe') -PathType Leaf)) {
    throw 'One-armed robber was not found. Check the Steam installation path.'
}
if (!(Test-Path -LiteralPath (Join-Path $loader 'UE4SS.dll') -PathType Leaf)) {
    throw 'The game does not have the expected UE4SS folder. No files changed.'
}
$mods=Join-Path $loader 'Mods'
$dest=Join-Path $mods 'OARDitan'
$source=Join-Path $PSScriptRoot 'OARDitan'
$files=@('Scripts\main.lua','enabled.txt')
foreach($path in @($mods,$dest,(Join-Path $dest 'Scripts'))){
    if(Test-Path -LiteralPath $path){
        $item=Get-Item -LiteralPath $path -Force
        if(!$item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)){
            throw "Unexpected folder at $path"
        }
    }
}
foreach($file in $files){
    if(!(Test-Path -LiteralPath (Join-Path $source $file) -PathType Leaf)){throw "Missing $file in the source folder."}
}
function Test-SameFile([string]$relative) {
    $existing=Join-Path $dest $relative
    if(!(Test-Path -LiteralPath $existing -PathType Leaf)){return $false}
    $a=Get-FileHash -LiteralPath (Join-Path $source $relative) -Algorithm SHA256
    $b=Get-FileHash -LiteralPath $existing -Algorithm SHA256
    return $a.Hash -eq $b.Hash
}
function Assert-GameClosed {
    if(Get-Process -Name 'OAR-Win64-Shipping','OAR' -ErrorAction SilentlyContinue){throw 'Close One-armed robber first and retry.'}
}
if(Test-Path -LiteralPath $dest){
    $relative='Scripts\main.lua'
    $lua=Join-Path $dest $relative
    $supported=@(
        '11AD32E1E2B92DB2A145F6BFA8508B10EF3A19440FDBC81ADBE0EEA1E468574E',
        '593C4E9840C6DDB19077952CA3040D3B9FF68F7F11E95C8E80812098FC70FA7D',
        '85B98F845CCA9DFD881E16F4D729939EBB6C8DC94860EF2465002377F4C1E34A',
        '9B1EC4F62B83F8ED0A34CE3C97EDEFCE848EBD953C44889A66902D6EA99139DF',
        '6ADFFA3594D9F26E13D3D9EEFC116180668423D5279317B19ED3A5C3541D9E6E',
        '6FE8F2F7F5E302C306FD2F23E5C844B123363C5DA2957F674FD2DF067AA230B1',
        '7EBD931F5119EC9CB81D77375440DDD4CA29363D0055EF2F03E4717AD291FD3D',
        '5A83491E10222B8E35B363121B28589CA869BE82076AE8EF19B509502AC63392'
    )
    foreach($file in $files){
        $item=Get-Item -LiteralPath (Join-Path $dest $file) -Force -ErrorAction SilentlyContinue
        if(!$item -or $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)){
            throw "Incomplete or linked installation at $dest. No files overwritten."
        }
    }
    if(!(Test-SameFile 'enabled.txt')){throw "A different installation exists in $dest. No files overwritten."}
    if(Test-SameFile $relative){
        Write-Output "Already installed and verified at $dest"
        return
    }
    $previous=(Get-FileHash -LiteralPath $lua).Hash
    if($supported -notcontains $previous){
        throw "A different installation exists in $dest. No files overwritten."
    }
    if($CheckOnly){Write-Output "Verified the previous OARDitan release at $dest. Ready to update.";return}
    Assert-GameClosed
    $id=[guid]::NewGuid().ToString('N')
    $backup="$lua.$id.bak"
    $stage="$lua.$id.tmp"
    $newLua=Join-Path $source $relative
    try {
        [IO.File]::Copy($newLua,$stage,$false)
        if((Get-FileHash -LiteralPath $stage).Hash -ne (Get-FileHash -LiteralPath $newLua).Hash){throw 'Staged copy failed verification.'}
        Assert-GameClosed
        if((Get-FileHash -LiteralPath $lua).Hash -ne $previous){throw 'The installed script changed. Update cancelled.'}
        [IO.File]::Replace($stage,$lua,$backup)
        try {
            if(!(Test-SameFile $relative) -or (Get-FileHash -LiteralPath $backup).Hash -ne $previous){
                throw 'Update verification failed.'
            }
        } catch {
            [IO.File]::Replace($backup,$lua,"$lua.$id.failed")
            throw 'Verification failed. Restored the previous script.'
        }
    } finally {
        if(Test-Path -LiteralPath $stage -PathType Leaf){Remove-Item -LiteralPath $stage}
    }
    Write-Output "Updated and verified $lua"
    Write-Output "Previous script backed up at $backup"
    return
}
if($CheckOnly){Write-Output "Game and UE4SS files found. Destination is $dest";return}
Assert-GameClosed
[void][IO.Directory]::CreateDirectory((Join-Path $dest 'Scripts'))
foreach($file in $files){
    [IO.File]::Copy((Join-Path $source $file),(Join-Path $dest $file),$false)
    if(!(Test-SameFile $file)){throw "Could not verify $file."}
}
Write-Output "Verified OARDitan at $dest"
Write-Output 'Start the game in Steam, then open OAR-DITAN.exe.'
