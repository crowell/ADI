# Stage only the runtime files. Build and run with a Windows Docker engine.
$ErrorActionPreference = 'Stop'
$build = (Resolve-Path "$PSScriptRoot\..\.build").Path
$bin = (swift build --show-bin-path).Trim()
$context = Join-Path $build ([guid]::NewGuid().ToString())
try {
    New-Item -ItemType Directory "$context\platforms" | Out-Null
    Copy-Item "$PSScriptRoot\Dockerfile" $context
    Copy-Item "$bin\ADI.exe", "$bin\WordCount.exe" $context
    $runtime = (where.exe swiftCore.dll | Select-Object -First 1)
    if (!$runtime) { throw 'Add the Swift runtime to PATH.' }
    Copy-Item "$(Split-Path $runtime)\*.dll" $context
    Copy-Item "$bin\*.dll" $context
    Copy-Item "$env:VCToolsRedistDir\x64\Microsoft.VC*.CRT\*.dll" $context
    foreach ($name in 'Core', 'Gui', 'Widgets') {
        Copy-Item "$env:QT_ROOT_DIR\bin\Qt6$name.dll" $context
    }
    Copy-Item "$env:QT_ROOT_DIR\plugins\platforms\qoffscreen.dll" "$context\platforms"
    Copy-Item -Recurse "$build\windows-r2\radare2-6.2.6-w64" "$context\r2"
    Copy-Item -Recurse "$build\windows-r2\plugins" "$context\plugins"
    docker build -t adi:windows-test $context
    if ($LASTEXITCODE) { throw 'Windows container build failed' }
} finally {
    if (Test-Path $context) { Remove-Item -LiteralPath $context -Recurse -Force }
}
New-Item -ItemType Directory -Force "$build\captures" | Out-Null
docker run --rm --mount "type=bind,source=$build\captures,target=C:\captures" adi:windows-test
if ($LASTEXITCODE -or !(Test-Path "$build\captures\desktop.png")) { throw 'Container smoke test failed' }
