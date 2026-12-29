param(
    [Parameter(Mandatory = $true, ParameterSetName = 'Source')]
    [string]$QtDir,
    [Parameter(ParameterSetName = 'Source')]
    [switch]$UseQtScanner,
    [Parameter(Mandatory = $true, ParameterSetName = 'Kit')]
    [switch]$UsePrebuiltUI
)

$ErrorActionPreference = 'Stop'
function Invoke-BuildCommand([string]$program) {
    & $program @args
    if ($LASTEXITCODE -ne 0) { throw "$program failed with exit code $LASTEXITCODE" }
}

if ($env:OS -ne 'Windows_NT' -or $env:PROCESSOR_ARCHITECTURE -ne 'AMD64') {
    throw 'Run this script in an x64 Visual Studio Developer PowerShell on Windows.'
}
if (!$UsePrebuiltUI) {
    $QtDir = (Resolve-Path -LiteralPath $QtDir).Path
    $deploy = Join-Path $QtDir 'bin\windeployqt.exe'
    if (!(Test-Path -LiteralPath $deploy)) { throw "Expected $deploy in an MSVC x64 Qt installation." }
}

$oldPath = $env:PATH
Push-Location (Join-Path $PSScriptRoot '..')
try {
    $kit = Join-Path $PWD 'Windows-x64'
    if ($UsePrebuiltUI) {
        if (!(Test-Path -LiteralPath "$kit\DiskLensSmoke.exe")) { throw 'Use the x64 development kit or specify -QtDir for a source build.' }
    } else {
        $env:PATH = "$QtDir\bin;$oldPath"
    }
    $scanner = ''
    if (!$UseQtScanner) {
        Invoke-BuildCommand swift test
        Invoke-BuildCommand swift build -c release
        $bin = Invoke-BuildCommand swift build -c release --show-bin-path
        $scanner = Join-Path $bin.Trim() 'disklens-scan.exe'
    }
    $desktop = '.build\desktop-windows'
    $dest = Join-Path $PWD '.build\dist\DiskLens-windows-x64'
    if ($UseQtScanner) {
        $desktop += '-qt'
        $dest += '-qt'
    }
    if ($UsePrebuiltUI) {
        $dest = Join-Path $PWD '.build\dist\DiskLens-windows-x64-kit'
        New-Item -ItemType Directory -Path $dest -Force | Out-Null
        Copy-Item -Path "$kit\*" -Destination $dest -Force -Recurse
        Copy-Item -LiteralPath $scanner -Destination $dest -Force
        $platform = $env:QT_QPA_PLATFORM
        try {
            $env:QT_QPA_PLATFORM = 'offscreen'
            $check = Start-Process -FilePath "$dest\DiskLensSmoke.exe" -WorkingDirectory $dest -PassThru -Wait
            if ($check.ExitCode -ne 0) { throw "Desktop tests failed with exit code $($check.ExitCode)" }
        } finally {
            $env:QT_QPA_PLATFORM = $platform
        }
    } else {
        Invoke-BuildCommand cmake -S Portable/Desktop -B $desktop -G 'Visual Studio 17 2022' -A x64 `
            "-DCMAKE_PREFIX_PATH=$QtDir" "-DDISKLENS_SCANNER=$scanner" -DBUILD_TESTING=ON
        Invoke-BuildCommand cmake --build $desktop --config Release --parallel
        Invoke-BuildCommand ctest --test-dir $desktop -C Release --output-on-failure
        Invoke-BuildCommand cmake --install $desktop --config Release --prefix $dest
        Invoke-BuildCommand $deploy --release --no-translations (Join-Path $dest 'DiskLens.exe')
        $drivers = Join-Path $dest 'sqldrivers'
        New-Item -ItemType Directory -Path $drivers -Force | Out-Null
        Copy-Item -LiteralPath (Join-Path $QtDir 'plugins\sqldrivers\qsqlite.dll') -Destination $drivers -Force
    }
    Copy-Item -Path 'LICENSE','Portable\README.md' -Destination $dest -Force
    Copy-Item -LiteralPath 'Library\README.md' -Destination (Join-Path $dest 'Library.md') -Force
    Write-Host "Built $dest\DiskLens.exe"
} finally {
    $env:PATH = $oldPath
    Pop-Location
}
