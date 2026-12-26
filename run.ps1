param(
    [ValidateSet('uefi','bios')][string]$Firmware = 'uefi',
    [ValidateSet('x86_64','x86')][string]$Architecture = 'x86_64',
    [int]$MemoryMB = 256,
    [switch]$NoBuild,
    [switch]$Headless
)

$ErrorActionPreference = 'Stop'

if (-not $NoBuild) {
    & (Join-Path $PSScriptRoot 'build.ps1') -Architecture $Architecture
}

$img = Join-Path $PSScriptRoot 'build\picokrnl.img'
if (-not (Test-Path -LiteralPath $img)) {
    throw "Disk image not found at $img. Run build.ps1 first."
}

$qemuName = if ($Architecture -eq 'x86') { 'qemu-system-i386.exe' } else { 'qemu-system-x86_64.exe' }
$qemu = Get-Command $qemuName -ErrorAction SilentlyContinue
if (-not $qemu) {
    $fallback = Join-Path 'C:\Program Files\qemu' $qemuName
    if (Test-Path -LiteralPath $fallback) { $qemu = [pscustomobject]@{ Source = $fallback } }
}
if (-not $qemu) { throw "QEMU ($qemuName) was not found." }

$qemuArgs = @('-machine', 'pc,accel=tcg', '-m', "${MemoryMB}M", '-drive', "format=raw,file=$img,if=ide", '-nic', 'none')
if ($Headless) {
    $qemuArgs += @('-display', 'none', '-serial', 'stdio')
} else {
    $qemuArgs += @('-serial', 'stdio')
}

$vars = $null
try {
    if ($Firmware -eq 'uefi') {
        $share = Join-Path (Split-Path -Parent $qemu.Source) 'share'
        $codeName = if ($Architecture -eq 'x86') { 'edk2-i386-code.fd' } else { 'edk2-x86_64-code.fd' }
        $code = Join-Path $share $codeName
        $template = Join-Path $share 'edk2-i386-vars.fd'
        if (-not (Test-Path -LiteralPath $code) -or -not (Test-Path -LiteralPath $template)) {
            throw "QEMU EDK2 firmware files were not found in $share"
        }
        $vars = Join-Path ([IO.Path]::GetTempPath()) ("picokrnl-vars-" + [guid]::NewGuid().ToString('N') + '.fd')
        Copy-Item -LiteralPath $template -Destination $vars
        $qemuArgs += @('-drive', "if=pflash,format=raw,readonly=on,file=$code", '-drive', "if=pflash,format=raw,file=$vars")
    } else {
        $qemuArgs += @('-boot', 'c')
    }

    & $qemu.Source @qemuArgs
} finally {
    if ($vars -and (Test-Path -LiteralPath $vars)) {
        Remove-Item -LiteralPath $vars -Force -ErrorAction SilentlyContinue
    }
}
