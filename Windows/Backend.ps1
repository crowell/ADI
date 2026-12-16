# Dot-source to set up a private Windows x64 test backend under .build.
$ErrorActionPreference = 'Stop'
$root = "$PSScriptRoot\..\.build\windows-r2"
New-Item -ItemType Directory -Force $root | Out-Null
function Expand-BackendRelease($project, $file, $sha256) {
    $archive = "$root\$file"
    if (!(Test-Path $archive)) {
        Invoke-WebRequest "https://github.com/radareorg/$project/releases/download/6.2.6/$file" -OutFile $archive
    }
    if ((Get-FileHash $archive -Algorithm SHA256).Hash -ne $sha256) {
        throw "Unexpected checksum for $archive"
    }
    Expand-Archive -Force $archive -DestinationPath $root
}
Expand-BackendRelease 'radare2' 'radare2-6.2.6-w64.zip' 'c648e354dd584b14ba31d0244feb338c7506eb5b55b8cb4f09b06ee0507de54f'
Expand-BackendRelease 'r2ghidra' 'r2ghidra-6.2.6-windows-x86-64.zip' '80fb4fb2c5112974945f4872f9f5e683041c45b943853350a43d5d92f874f5fa'
$env:ADI_R2 = (Resolve-Path "$root\radare2-6.2.6-w64\bin\radare2.exe").Path
$env:R2_LIBR_PLUGINS = (Resolve-Path "$root\plugins").Path
$env:SLEIGHHOME = "$env:R2_LIBR_PLUGINS\r2ghidra_sleigh"
