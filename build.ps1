param(
    [ValidateSet('x86','x86_64','all')][string]$Architecture = 'all'
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$kdir   = $PSScriptRoot
$outdir = Join-Path $kdir 'build'

function Resolve-BuildTool([string]$Name, [string[]]$Candidates) {
    foreach ($candidate in $Candidates) {
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }
    $cmd = Get-Command $Name -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    throw "Required build tool '$Name' was not found."
}

function Invoke-Native([scriptblock]$Action, [string]$Failure) {
    $saved = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = & $Action 2>&1
        $code   = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $saved
    }
    if ($code -ne 0) {
        $output | ForEach-Object { Write-Host $_ -ForegroundColor Red }
        throw "$Failure (exit code $code)"
    }
    return $output
}

$assembler = Resolve-BuildTool 'as'       @('C:\msys64\mingw64\bin\as.exe','C:\msys64\usr\bin\as.exe','C:\mingw64\bin\as.exe')
$objcopy   = Resolve-BuildTool 'objcopy'  @('C:\msys64\mingw64\bin\objcopy.exe','C:\msys64\usr\bin\objcopy.exe','C:\mingw64\bin\objcopy.exe')
$objdump   = Resolve-BuildTool 'objdump'  @('C:\msys64\mingw64\bin\objdump.exe','C:\msys64\usr\bin\objdump.exe','C:\mingw64\bin\objdump.exe')
$dmd       = Resolve-BuildTool 'dmd'      @('C:\D\dmd2\windows\bin\dmd.exe')
$lldlink   = Resolve-BuildTool 'lld-link' @('C:\D\dmd2\windows\bin\lld-link.exe')
$cargo     = Resolve-BuildTool 'cargo'    @("$env:USERPROFILE\.cargo\bin\cargo.exe",'C:\mingw64\bin\cargo.exe')
$python    = Resolve-BuildTool 'python'   @('C:\Python314\python.exe','C:\Python313\python.exe','C:\Python312\python.exe')

New-Item -ItemType Directory -Force -Path $outdir | Out-Null

# 1. Compile D kernel sources (betterC, GC-free, 32-bit COFF)
$srcDir  = Join-Path $kdir 'kernel\src'
$dobj    = Join-Path $outdir 'picokrnl.obj'
$fontobj = Join-Path $outdir 'font8x16.obj'

Invoke-Native {
    & $dmd -m32mscoff -betterC -O -release -boundscheck=off -checkaction=halt "-I$srcDir" "-of$dobj" -c (Join-Path $srcDir 'picokrnl.d')
} 'D kernel compilation failed (picokrnl.d)' | Out-Null

Invoke-Native {
    & $dmd -m32mscoff -betterC -O -release -boundscheck=off -checkaction=halt "-I$srcDir" "-of$fontobj" -c (Join-Path $srcDir 'font8x16.d')
} 'D font compilation failed (font8x16.d)' | Out-Null

# 2. Assemble kernel entry + BIOS VBE helper
$eobj = Join-Path $outdir 'entry.obj'
$vobj = Join-Path $outdir 'bios_video.obj'

Invoke-Native {
    & $assembler --32 -o $eobj (Join-Path $srcDir 'entry.s')
} 'Kernel entry assembly failed' | Out-Null

Invoke-Native {
    & $assembler --32 -o $vobj (Join-Path $srcDir 'bios_video.s')
} 'BIOS video helper assembly failed' | Out-Null

# 3. Link native PE image at base 0x0ff000 (.text starts at 0x100000)
$pe  = Join-Path $outdir 'picokrnl.pe'
$map = Join-Path $outdir 'picokrnl.map'

Invoke-Native {
    & $lldlink /machine:x86 /subsystem:native /base:0xff000 /align:4096 /entry:picokrnl_entry /nodefaultlib /safeseh:no "/lldmap:$map" "/out:$pe" $eobj $vobj $dobj $fontobj
} 'Kernel link failed' | Out-Null

# 4. Extract flat binary (kernel.bin) at exact linked VMA offsets
$dump = Invoke-Native { & $objdump -h $pe } 'Could not inspect linked kernel'
$parts = @()
foreach ($section in '.text', '.rdata', '.data') {
    $line = $dump | Select-String ('\' + $section + '\s') | Select-Object -First 1
    if (-not $line) { continue }
    $fields = $line.ToString().Trim() -split '\s+'
    $vma = [Convert]::ToInt32($fields[3], 16)
    $partFile = Join-Path $outdir ("kernel.bin" + $section)
    Invoke-Native { & $objcopy -j $section -O binary $pe $partFile } "Section extraction failed: $section" | Out-Null
    $bytes = [IO.File]::ReadAllBytes($partFile)
    Remove-Item -Force -LiteralPath $partFile
    $parts += [pscustomobject]@{ Name = $section; Vma = $vma; Bytes = $bytes }
}
if ($parts.Count -eq 0) { throw 'Linked kernel has no loadable sections.' }

$baseVma = [int](($parts | Measure-Object Vma -Minimum).Minimum)
$kernelLen = ($parts | ForEach-Object { ($_.Vma - $baseVma) + $_.Bytes.Length } | Measure-Object -Maximum).Maximum
$kernelBytes = [byte[]]::new($kernelLen)
foreach ($part in $parts) {
    [Array]::Copy($part.Bytes, 0, $kernelBytes, $part.Vma - $baseVma, $part.Bytes.Length)
}
$flat = Join-Path $outdir 'kernel.bin'
[IO.File]::WriteAllBytes($flat, $kernelBytes)
$sectors = [int][Math]::Ceiling($kernelBytes.Length / 512.0)
$stage2Sectors = 4
if ($sectors -gt 3995) { throw "Kernel is $sectors sectors; stage2 limit is 3995." }

# 5. Assemble Legacy BIOS boot sector + stage2
$stage2Obj = Join-Path $outdir 'stage2.o'
$stage2Bin = Join-Path $outdir 'stage2.bin'
Invoke-Native {
    & $assembler --32 --defsym "KERN_SECTORS=$sectors" --defsym "KERN_ENTRY=$baseVma" --defsym "STAGE2_SECTORS=$stage2Sectors" -o $stage2Obj (Join-Path $kdir 'boot\stage2.s')
} 'Stage-two assembly failed' | Out-Null
Invoke-Native { & $objcopy -j .text -O binary $stage2Obj $stage2Bin } 'Stage-two extraction failed' | Out-Null
$stage2 = [IO.File]::ReadAllBytes($stage2Bin)
if ($stage2.Length -gt $stage2Sectors * 512) { throw "Stage-two loader ($($stage2.Length) bytes) exceeds $($stage2Sectors * 512) bytes." }
$stage2Padded = [byte[]]::new($stage2Sectors * 512)
[Array]::Copy($stage2, 0, $stage2Padded, 0, $stage2.Length)

$bootObj = Join-Path $outdir 'boot_sector.o'
$bootBin = Join-Path $outdir 'boot_sector.bin'
Invoke-Native {
    & $assembler --32 --defsym "KERN_SECTORS=$stage2Sectors" --defsym "KERN_ENTRY=0x8000" -o $bootObj (Join-Path $kdir 'boot\boot_sector.s')
} 'Boot-sector assembly failed' | Out-Null
Invoke-Native { & $objcopy -j .text -O binary $bootObj $bootBin } 'Boot-sector extraction failed' | Out-Null
$boot = [IO.File]::ReadAllBytes($bootBin)
if ($boot.Length -ne 512 -or $boot[510] -ne 0x55 -or $boot[511] -ne 0xAA) {
    throw "Generated boot sector is invalid ($($boot.Length) bytes)."
}

# 6. Build UEFI bootloaders (BOOTIA32.EFI and BOOTX64.EFI)
$uefiManifest = Join-Path $kdir 'uefi\Cargo.toml'
$env:PICO_KERNEL_BIN   = $flat
$env:PICO_KERNEL_ENTRY = ('{0:X}' -f [int]$baseVma)
try {
    foreach ($ut in 'i686-unknown-uefi', 'x86_64-unknown-uefi') {
        Invoke-Native { & $cargo build --manifest-path $uefiManifest --target $ut --release } "UEFI loader build failed ($ut)" | Out-Null
    }
} finally {
    Remove-Item Env:PICO_KERNEL_BIN, Env:PICO_KERNEL_ENTRY -ErrorAction SilentlyContinue
}

# 7. Assemble hybrid BIOS + UEFI disk image
$diskImg  = Join-Path $outdir 'picokrnl.img'
$diskSize = 12 * 1024 * 1024
$image    = [byte[]]::new($diskSize)

[Array]::Copy($boot, 0, $image, 0, 512)
[Array]::Copy($stage2Padded, 0, $image, 512, $stage2Padded.Length)
[Array]::Copy($kernelBytes, 0, $image, 512 + $stage2Padded.Length, $kernelBytes.Length)

# Stamp a non-zero MBR disk signature (media ID) at offset 440.
$mediaId = [BitConverter]::ToUInt32([guid]::NewGuid().ToByteArray(), 0)
if ($mediaId -eq 0) { $mediaId = 0x504B524E }
[Array]::Copy([BitConverter]::GetBytes([uint32]$mediaId), 0, $image, 440, 4)

[IO.File]::WriteAllBytes($diskImg, $image)

$ia  = Join-Path $kdir 'uefi\target\i686-unknown-uefi\release\boot.efi'
$x64 = Join-Path $kdir 'uefi\target\x86_64-unknown-uefi\release\boot.efi'
Invoke-Native { & $python (Join-Path $kdir 'tools\mk_esp.py') $diskImg $ia $x64 } 'UEFI ESP creation failed' | Out-Null

Write-Host ("BUILD OK: {0} ({1} bytes, kernel {2} bytes / {3} sectors @ 0x{4:X})" -f $diskImg, (Get-Item -LiteralPath $diskImg).Length, $kernelBytes.Length, $sectors, $baseVma) -ForegroundColor Green
