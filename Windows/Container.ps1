# Stage a private runtime directory, or build and check a Windows container.
param([switch]$StageOnly)
$ErrorActionPreference = 'Stop'
$build = (Resolve-Path "$PSScriptRoot\..\.build").Path
$bin = (swift build --show-bin-path).Trim()
$qt = Split-Path $env:QT_PLUGIN_PATH
$context = Join-Path $build ("windows-preview-" + [guid]::NewGuid().ToString())
$keep = $false
try {
    New-Item -ItemType Directory "$context\platforms" | Out-Null
    Copy-Item "$bin\ADI.exe", "$bin\WordCount.exe" $context
    $runtime = (where.exe swiftCore.dll | Select-Object -First 1)
    if (!$runtime) { throw 'Add the Swift runtime to PATH.' }
    Copy-Item "$(Split-Path $runtime)\*.dll" $context
    Copy-Item "$bin\*.dll" $context
    $crt = Get-ChildItem "$env:VCToolsRedistDir\x64\Microsoft.VC*.CRT\*.dll"
    if (!$crt) { throw 'Install the Visual Studio x64 C++ redistributable files.' }
    $crt | Copy-Item -Destination $context
    foreach ($name in 'Core', 'Gui', 'Widgets') {
        Copy-Item "$qt\bin\Qt6$name.dll" $context
    }
    foreach ($platform in 'qwindows', 'qoffscreen') {
        Copy-Item "$qt\plugins\platforms\$platform.dll" "$context\platforms"
    }
    Copy-Item -Recurse "$build\windows-r2\radare2-6.2.6-w64" "$context\r2"
    $crt | Copy-Item -Destination "$context\r2\bin"
    Copy-Item -Recurse "$build\windows-r2\plugins" "$context\plugins"
    if ($StageOnly) {
        $keep = $true
        return $context
    }
    Copy-Item "$PSScriptRoot\Dockerfile" $context
    docker build -t adi:windows-test $context
    if ($LASTEXITCODE) { throw 'Windows container build failed' }
} finally {
    if (!$keep -and (Test-Path $context)) { Remove-Item -LiteralPath $context -Recurse -Force }
}
$probe = docker run --rm --entrypoint 'C:\ADI\r2\bin\radare2.exe' adi:windows-test -NqS -e scr.color=0 -c 'pdg?' 'C:\ADI\WordCount.exe'
if ($LASTEXITCODE -or !($probe -match 'Ghidra')) { throw 'Container could not load r2ghidra' }
New-Item -ItemType Directory -Force "$build\captures" | Out-Null
$capture = [guid]::NewGuid().ToString() + '.png'
# FreeType can read the host's installed fonts without installing them in the image.
docker run --rm `
    --mount "type=bind,source=$build\captures,target=C:\captures" `
    --mount "type=bind,source=$env:WINDIR\Fonts,target=C:\HostFonts,readonly" `
    --env "QT_QPA_FONTDIR=C:\HostFonts" --env "QTSWIFTUI_SCREENSHOT=C:\captures\$capture" adi:windows-test
if ($LASTEXITCODE -or !(Test-Path "$build\captures\$capture")) { throw 'Container smoke test failed' }
Move-Item -Force "$build\captures\$capture" "$build\captures\desktop.png"
