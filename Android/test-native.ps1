param([ValidateRange(0,2147483647)][int]$Count = 0)
$ErrorActionPreference = 'Stop'
Push-Location $PSScriptRoot
try {
    $previousPath = $env:Path
    . .\env.ps1
    New-Item -ItemType Directory -Path out -Force | Out-Null
    clang++ -std=c++17 -O3 -static native/engine.cpp -o out/neutral.exe -lpsapi
    if ($LASTEXITCODE) { throw 'Engine compilation failed' }
    clang++ -std=c++17 -O3 -static native/checks.cpp -o out/checks.exe
    if ($LASTEXITCODE) { throw 'Check compilation failed' }
    $tables = Get-ChildItem app/src/main/assets/looks -File | ForEach-Object FullName
    .\out\checks.exe @tables
    if ($LASTEXITCODE) { throw 'Native checks failed' }
    $env:Path = $previousPath
    .\.venv\Scripts\python.exe -E -s validate.py $Count
    if ($LASTEXITCODE) { throw 'Image validation failed' }
} finally {
    $env:Path = $previousPath
    Pop-Location
}
