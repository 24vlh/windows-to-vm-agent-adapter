# Copies files with the real scripts of the adapter between two processes of this PC. Hyper-V
# connects them with the same kind of line that leads into a VM. No VM is used or changed.
param([Parameter(Mandatory)] [string] $Build)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$image = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes((Join-Path (Resolve-Path -LiteralPath $Build).ProviderPath 'cvm.exe')))
$source = foreach ($part in 'State', 'HyperV', 'Guest', 'Lifecycle', 'Exchange', 'Desktop', 'Helper', 'Free') {
    $stream = $image.GetManifestResourceStream("$part.ps1"); $reader = [IO.StreamReader]::new($stream); $reader.ReadToEnd(); $reader.Dispose()
}
. ([scriptblock]::Create($source -join "`n"))
$private = [IO.Directory]::CreateDirectory((Join-Path ([IO.Path]::GetTempPath()) ('channel-' + [guid]::NewGuid().ToString('N')))).FullName
$script:count = 0
function Assert($Value, [string] $Description) { if (-not $Value) { throw "FAIL $Description" }; $script:count++; "ok $Description" }
function New-Other {
    # A second PowerShell stands for Windows in the VM. It gets everything as text, like a VM.
    $space = [runspacefactory]::CreateOutOfProcessRunspace($null)
    $space.Open()
    [pscustomobject]@{ Runspace = $space; VMId = [guid]'e0e16197-dd56-4a10-9195-5ee7a155a838' }
}
function Same($One, $Two) { (Get-FileHash -LiteralPath $One).Hash -eq (Get-FileHash -LiteralPath $Two).Hash }
function New-File([string] $Name, [long] $Size) {
    $bytes = [byte[]]::new($Size); [Random]::new(7).NextBytes($bytes)
    $path = Join-Path $private $Name; [IO.File]::WriteAllBytes($path, $bytes); $path
}
$other = $null
try {
    # In a VM the listener takes only the PC below it. Here both ends are the PC.
    $inVm = $script:GuestChannel.ToString()
    $script:GuestChannel = [scriptblock]::Create($inVm.Replace('::new($Peer, $Service)', '::new([guid]::Empty, $Service)'))
    Assert ($script:GuestChannel.ToString() -cne $inVm) 'the listener is opened for this PC'
    $global:CvmNoChannel = ''
    $other = New-Other
    $big = New-File 'big.bin' 50000001
    $there = Join-Path $private 'there.bin'; $back = Join-Path $private 'back.bin'
    Copy-CvmBytes $other $big $there 50000001 $true
    Assert ((Same $big $there) -and -not $global:CvmNoChannel) 'a large file goes over the direct channel'
    Copy-CvmBytes $other $back $there 50000001 $false
    Assert ((Same $big $back) -and -not $global:CvmNoChannel) 'and comes back the same way'
    $many = @(1..6 | ForEach-Object { $to = Join-Path $private "many$_"; $one = Copy-CvmChannel $other $big $to 50000001 $true; $one -and (Same $big $to); [IO.File]::Delete($to) })
    Assert ($many.Count -eq 6 -and $many -notcontains $false) 'six in a row arrive whole'
    foreach ($size in 0, 1, 2097152, 2097153) {
        $small = New-File "small$size" $size
        foreach ($closed in '', [string]$other.VMId) {
            $global:CvmNoChannel = $closed
            $to = Join-Path $private "to$size"; $from = Join-Path $private "from$size"
            Copy-CvmBytes $other $small $to $size $true; Copy-CvmBytes $other $from $to $size $false
            Assert ((Same $small $to) -and (Same $small $from)) "$size bytes arrive both ways$(if ($closed) { ' without the channel' })"
            [IO.File]::Delete($to); [IO.File]::Delete($from)
        }
    }
    # Without the channel the same file arrives through the session.
    $global:CvmNoChannel = ''
    $script:GuestChannel = { throw 'This Windows has no such line' }
    [IO.File]::Delete($there); [IO.File]::Delete($back)
    Copy-CvmBytes $other $big $there 50000001 $true
    Assert ((Same $big $there) -and $global:CvmNoChannel -eq [string]$other.VMId) 'when the channel does not open, the file goes through the session'
    Copy-CvmBytes $other $back $there 50000001 $false
    Assert (Same $big $back) 'and comes back through it'
    # A program in the VM that took the place of the listener does not know the secret.
    $global:CvmNoChannel = ''
    $script:GuestChannel = [scriptblock]::Create($inVm.Replace('::new($Peer, $Service)', '::new([guid]::Empty, $Service)').Replace('$listener.Listen(1)', '$listener.Listen(1); $Secret[3] = $Secret[3] -bxor 1'))
    [IO.File]::Delete($there)
    Assert (-not (Copy-CvmChannel $other $big $there 50000001 $true)) 'a listener with another secret gets nothing'
    Assert (-not (Test-Path -LiteralPath $there)) 'and no byte of the file'
    # And a program on the PC that does not know it gets nothing from the VM.
    $script:GuestChannel = [scriptblock]::Create($inVm.Replace('::new($Peer, $Service)', '::new([guid]::Empty, $Service)').Replace('$listener.Listen(1)', '$listener.Listen(1); $Secret[40] = $Secret[40] -bxor 1'))
    [IO.File]::Delete($back)
    Assert (-not (Copy-CvmChannel $other $back $big 50000001 $false)) 'a caller with another secret gets no file either'
    # The session still works after every one of these.
    Assert ((Invoke-CvmTimed $other { 7 } @() 10) -eq 7) 'and the session goes on'
    "All $script:count checks of copying passed."
} finally {
    if ($other) { $other.Runspace.Dispose() }
    Remove-Item -LiteralPath $private -Recurse -Force -ErrorAction Continue
}
