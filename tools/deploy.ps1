# Copies the mod folder into BeamNG's unpacked mods folder.
$src = Join-Path $PSScriptRoot '..\mod'
$dst = Join-Path $env:LOCALAPPDATA 'BeamNG\BeamNG.drive\current\mods\unpacked\railmaxxer'
robocopy $src $dst /MIR /NFL /NDL /NJH /NJS | Out-Null
Write-Output "Deployed to $dst"
