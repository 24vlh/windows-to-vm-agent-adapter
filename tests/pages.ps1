# Checks the pages of the compiled program with invented VMs. No window opens,
# no approval is asked and nothing is read or changed on this PC, so it can run on
# any Windows. Use Windows PowerShell with -STA. -Pictures saves each page as PNG.
param([Parameter(Mandatory)] [string] $Program, [string] $Pictures = '')
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
Add-Type -AssemblyName System.Windows.Forms, System.Drawing, System.Web.Extensions
# The window keeps a record of its pages in the temporary folder. Keep the user's.
$private = [IO.Directory]::CreateDirectory((Join-Path ([IO.Path]::GetTempPath()) ('pages-' + [guid]::NewGuid().ToString('N')))).FullName
$env:TEMP = $env:TMP = $private
$image = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $Program).ProviderPath))
$hidden = [Reflection.BindingFlags]'Instance,Static,NonPublic,Public'
$script:count = 0
# The real window grows with the screen. Without this the pages are drawn as on
# a screen at 100 %, and a control that stays small is not noticed.
$null = $image.GetType('WindowsToVm.StepWindow', $true).GetMethod('Prepare', $hidden).Invoke($null, @())

function Assert($Value, [string] $Description) {
    if (-not $Value) { throw "FAIL $Description" }
    $script:count++
    "ok $Description"
}
function New-Window([string] $Name, [object[]] $With = @()) {
    $form = [Activator]::CreateInstance($image.GetType("WindowsToVm.$Name", $true), $hidden, $null, $With, $null)
    # Buttons work and pages can be drawn, but the window is never shown.
    $null = $form.Handle
    return $form
}
function Invoke-Hidden($Target, [string] $Name, [object[]] $With) { $Target.GetType().GetMethod($Name, $hidden).Invoke($Target, $With) }
function Get-Hidden($Target, [string] $Name) { $Target.GetType().GetField($Name, $hidden).GetValue($Target) }
function Get-All($Control) { foreach ($child in $Control.Controls) { $child; Get-All $child } }
function Get-Page($Form) {
    $all = @(Get-All $Form)
    [pscustomobject]@{
        Text = (@($all | Where-Object { $_ -is [Windows.Forms.Label] } | ForEach-Object Text) -join "`n")
        Buttons = @($all | Where-Object { $_ -is [Windows.Forms.Button] } | Sort-Object TabIndex)
        List = @($all | Where-Object { $_ -is [Windows.Forms.CheckedListBox] })
        Sliders = @($all | Where-Object { $_ -is [Windows.Forms.TrackBar] })
        Boxes = @($all | Where-Object { $_ -is [Windows.Forms.TextBox] })
        Lists = @($all | Where-Object { $_ -is [Windows.Forms.ComboBox] })
    }
}
function Get-Names($Page) { @($Page.Buttons | ForEach-Object { $_.Text.TrimEnd([char]0x2026) }) -join ', ' }
function Press($Page, [string] $Name) {
    $button = @($Page.Buttons | Where-Object { $_.Text.TrimEnd([char]0x2026) -eq $Name })
    if ($button.Count -ne 1) { throw "No button $Name among: $(Get-Names $Page)" }
    [void][Windows.Forms.Button].GetMethod('OnClick', $hidden).Invoke($button[0], @([EventArgs]::Empty))
}
function Save-Page($Form, [string] $Name) {
    # Windows draws and scrolls only controls that exist. A hidden window makes them late.
    foreach ($control in @(Get-All $Form)) { $null = $control.Handle }
    if (-not $Pictures) { return }
    $picture = [Drawing.Bitmap]::new($Form.Width, $Form.Height)
    try { $Form.DrawToBitmap($picture, [Drawing.Rectangle]::new(0, 0, $Form.Width, $Form.Height)); $picture.Save((Join-Path $Pictures "$Name.png")) } finally { $picture.Dispose() }
}
function Set-Hidden($Target, [string] $Name, $Value) { $Target.GetType().GetField($Name, $hidden).SetValue($Target, $Value) }
# The list of VMs as the service gives it, and what the main window makes of it.
$script:mine = $image.GetType('WindowsToVm.Release', $true).GetField('Version').GetRawConstantValue()
function New-Vm([string] $Name, [hashtable] $More) {
    $vm = @{ vm = $Name; id = [guid]::NewGuid().ToString(); connected = $true; state = 'Off'; memoryGB = 4; reserved = $false; waiting = @() }
    foreach ($key in $More.Keys) { $vm[$key] = $More[$key] }
    return $vm
}
function Read-Overview([object[]] $Machines, [string] $Version = $mine, $Free = 18.2) {
    [string] $text = @{ ok = $true; code = 'ok'; result = @{ adapterVersion = $Version; freeMemoryGB = $Free; machines = $Machines } } | ConvertTo-Json -Depth 8
    $reply = $image.GetType('WindowsToVm.Reply', $true).GetMethod('Parse', $hidden).Invoke($null, [object[]]@($text))
    return $image.GetType('WindowsToVm.Overview', $true).GetMethod('Read', $hidden).Invoke($null, [object[]]@($reply, [datetime]'2026-12-30 21:00'))
}
function New-Linux([string] $Text, [string] $Title = '') {
    $side = [Activator]::CreateInstance($image.GetType('WindowsToVm.LinuxState', $true), $true)
    Set-Hidden $side 'Text' $Text; Set-Hidden $side 'Title' $Title; Set-Hidden $side 'Good' (-not $Title)
    return $side
}
function New-Names([hashtable] $Names) {
    $all = [Collections.Generic.Dictionary[string,string]]::new(); foreach ($key in $Names.Keys) { $all[$key] = $Names[$key] }
    return ,$all
}
function New-Place([int] $Place, [string] $Agent, [string] $Session, [string] $Since) { @{ place = $Place; agent = $Agent; session = $Session; since = $Since; mine = $false } }
function Get-Main($Form) {
    # A hidden form answers Visible with false for all its parts. Ask each part itself.
    $state = [Windows.Forms.Control].GetMethod('GetState', $hidden, $null, [type[]]@([int]), $null)
    $seen = { param($Name) $control = Get-Hidden $Form $Name; [bool]$state.Invoke($control, @(2)) }
    $buttons = foreach ($name in 'make','file','connect','disconnect','points','free','queue','stop','details','uninstall','linux','close') {
        if (& $seen $name) { $button = Get-Hidden $Form $name; $button.Text.TrimEnd([char]0x2026) + $(if (-not [bool]$state.Invoke($button, @(4))) { ' (off)' }) }
    }
    $list = Get-Hidden $Form 'list'
    [pscustomobject]@{
        Status = (Get-Hidden $Form 'status').Text; About = (Get-Hidden $Form 'about').Text; Adapter = (Get-Hidden $Form 'adapter').Text
        Result = $(if (& $seen 'good') { (Get-Hidden $Form 'result').Text } else { '' })
        Rows = @($list.Items | ForEach-Object { @($_.SubItems | ForEach-Object Text) -join ' | ' })
        List = $list; Listed = & $seen 'list'; Buttons = $buttons -join ', '
    }
}
# What every button says that is off: its name and the reason.
function Get-Reasons($Form) {
    $state = [Windows.Forms.Control].GetMethod('GetState', $hidden, $null, [type[]]@([int]), $null); $tips = Get-Hidden $Form 'tips'
    @(foreach ($name in 'make','connect','disconnect','points','free','stop','details','uninstall') {
        $button = Get-Hidden $Form $name
        if (-not [bool]$state.Invoke($button, @(2)) -or [bool]$state.Invoke($button, @(4))) { continue }
        if ($button.AccessibleDescription -ceq $button.Tag -or $tips.GetToolTip($button) -cne $button.AccessibleDescription) { throw "FAIL $name is off and does not say why" }
        "$($button.Text.TrimEnd([char]0x2026)): $($button.AccessibleDescription)"
    }) -join ' | '
}
function Select-Vm($Form, [string] $Name) { foreach ($item in (Get-Hidden $Form 'list').Items) { if ($item.Text -eq $Name) { $item.Selected = $true } } }
function New-Main($Overview, $Linux) {
    $form = New-Window 'MainWindow' @($false, '')
    # A window that is shown makes its parts in this order. A list knows its selection only then.
    foreach ($control in @(Get-All $form)) { $null = $control.Handle }
    Set-Hidden $form 'side' $Linux
    $null = Invoke-Hidden $form 'Take' @($Overview)
    return $form
}
function Hear($Form, [string[]] $Line) { $null = $Form.GetType().GetMethod('Heard', $hidden).Invoke($Form, [object[]]@(, $Line)) }

try {
    # A check cannot switch the PC to high contrast. Windows Forms writes dark words on its light
    # default button there only when the program has asked for its newer rules.
    Assert ([Windows.Forms.Form].Assembly.GetType('System.AccessibilityImprovements', $true).GetProperty('Level1', $hidden).GetValue($null, $null)) 'a high contrast theme gets words that fit its buttons'

    # ---- The main window ----
    $linux = New-Linux 'Codex and Claude Code are connected in Ubuntu.'
    $used = @((New-Vm 'WORK-VM' @{ state = 'Running'; reserved = $true; agent = 'Claude Code'; since = '2026-12-30 20:21'; session = 'aaaaaaaa-0000-4000-8000-000000000001' }), (New-Vm 'WORK-VM-2' @{ state = 'Running'; reserved = $true; agent = 'Codex'; since = '2026-12-29 19:00'; session = 'bbbbbbbb-0000-4000-8000-000000000002' }))
    $all = $used + (New-Vm 'WORK-VM-3' @{}) + @{ vm = 'Office'; id = [guid]::NewGuid().ToString(); connected = $false; state = 'Off'; memoryGB = 8 }
    $form = New-Main (Read-Overview $all) $linux
    $main = Get-Main $form; Save-Page $form '1-main'
    Assert ($main.Status -ceq 'This PC has 18 GB of free memory, enough for the 3 VMs that agents can use.') "the window counts the VMs ($($main.Status))"
    Assert (($main.Rows -join '; ') -ceq 'WORK-VM | Yes | In use by Claude Code since 20:21 |  | 4 GB; WORK-VM-2 | Yes | In use by Codex since 29 December, 19:00 |  | 4 GB; WORK-VM-3 | Yes | Free |  | 4 GB; Office | No | Off |  | 8 GB') "every VM has a row ($($main.Rows -join '; '))"
    Assert ($main.Adapter -ceq "Version $mine is installed and running.`nCodex and Claude Code are connected in Ubuntu.") 'the window says what is installed'
    Assert ($main.Buttons -ceq 'Create new VM, Connect (off), Disconnect (off), Choose checkpoint (off), End test, Queue, Details, Uninstall, Close' -and $main.About -match '^WORK-VM is in use by Claude Code, session aaaaaaaa\.') "a VM in use can only be freed ($($main.Buttons))"
    $zoom = $form.GetType().GetProperty('Zoom', $hidden).GetValue($form, $null)
    $wide = 0; foreach ($column in $main.List.Columns) { $wide += $column.Width }
    Assert ($main.List.Width -ge 780 * $zoom - 2 -and $wide -lt $main.List.ClientSize.Width -and $main.List.ClientSize.Height -ge 7 * [int](22 * $zoom)) "the list has room for its columns and six VMs at $([int](100 * $zoom)) %"
    Select-Vm $form 'Office'
    $main = Get-Main $form; Save-Page $form '2-main-other'
    Assert ($main.Buttons -match '^Create new VM, Connect, Disconnect \(off\), Choose checkpoint \(off\), End test \(off\), Queue, Details' -and $main.About -match 'Connect it only if it holds none of your own files') 'a VM that is not for tests can be connected'
    $tall = $form.Height
    Select-Vm $form 'WORK-VM-3'
    $main = Get-Main $form
    Assert ($main.Buttons -match '^Create new VM, Connect \(off\), Disconnect, Choose checkpoint, End test \(off\)' -and $form.Height -eq $tall) "a free one can be disconnected, and the window keeps its size ($($main.Buttons), $($form.Height) of $tall)"
    # The list is read again and again. The selection stays on its VM.
    Invoke-Hidden $form 'Take' @((Read-Overview (@(New-Vm 'A new one' @{}) + $all[2..3])))
    $main = Get-Main $form
    Assert ($main.List.SelectedItems.Count -eq 1 -and $main.List.SelectedItems[0].Text -eq 'WORK-VM-3' -and $main.Rows.Count -eq 3) 'a fresh list keeps the selection'

    # Somebody can watch the list behind another window, and then it must not stay old for long.
    $due = $image.GetType('WindowsToVm.MainWindow', $true).GetMethod('Due', $hidden)
    $when = foreach ($case in @(@($true, $false, 31), @($true, $false, 29), @($false, $false, 119), @($false, $false, 121), @($false, $true, 9999))) { $due.Invoke($null, @($case[0], $case[1], [TimeSpan]::FromSeconds($case[2]))) }
    Assert (($when -join ' ') -ceq 'True False False True False') "a visible window renews its list, a minimized one waits ($when)"

    # The adapter does not answer once. The last list stays and says how old it is.
    Set-Hidden $form 'stale' $true; Set-Hidden $form 'fresh' ([datetime]'2026-12-30 20:58'); $null = Invoke-Hidden $form 'Follow' @()
    $main = Get-Main $form
    Assert ($main.Status -match 'does not answer.*from 20:58' -and $main.Rows.Count -eq 3) 'a list that cannot be renewed stays and says so'
    Set-Hidden $form 'stale' $false

    # Who waits, and what the sessions are called. The service tells the first, Linux and Codex the second.
    $lined = @($all | ForEach-Object { $_.Clone() })
    $lined[0].waiting = @((New-Place 1 'Codex' 'cccccccc-0000-4000-8000-000000000003' '2026-12-30 20:40'), (New-Place 2 'Claude Code' 'dddddddd-0000-4000-8000-000000000004' '2026-12-30 20:51'))
    $lined[2].waiting = @(New-Place 1 'My Agent 2' 'eeeeeeee-0000-4000-8000-000000000005' '2026-12-29 23:59')
    Invoke-Hidden $form 'Take' @((Read-Overview $lined))
    Select-Vm $form 'WORK-VM'; Assert ((Get-Main $form).About -match 'Claude Code, session aaaaaaaa\. Codex, session cccccccc goes next, and one more waits\.') "without the names every session has its number ($((Get-Main $form).About))"
    Invoke-Hidden $form 'Call' @((New-Names @{ 'aaaaaaaa-0000-4000-8000-000000000001' = 'Pictures of the installer'; 'cccccccc-0000-4000-8000-000000000003' = 'Release of the library' }))
    Select-Vm $form 'WORK-VM'; $main = Get-Main $form; Save-Page $form '8-main-waiting'
    Assert (($main.List.Items | ForEach-Object { $_.SubItems[3].Text }) -join ',' -ceq '2,,1,') 'the list counts who waits for each VM'
    Assert ($main.About -ceq "WORK-VM is in use by $([char]0x201C)Pictures of the installer$([char]0x201D) in Claude Code. $([char]0x201C)Release of the library$([char]0x201D) in Codex goes next, and one more waits. You can disconnect it after its test. If that session is gone, end the test.") "a VM in use names who has it and who goes next ($($main.About))"
    Assert ($form.Height -eq $tall) "and the window keeps its size ($($form.Height) of $tall)"
    Select-Vm $form 'WORK-VM-3'; Assert ((Get-Main $form).About -match 'clean state\. My Agent 2, session eeeeeeee goes next\.$') 'a free VM names who may take it first'
    $window = New-Window 'QueueWindow' @(); $table = $window.GetType().GetField('Lines', $hidden).GetValue($window)
    foreach ($control in @(Get-All $window)) { $null = $control.Handle }
    Set-Hidden $form 'line' $window; Set-Hidden $form 'fresh' ([datetime]'2026-12-30 20:58:07')
    Invoke-Hidden $form 'Tell' @(); Save-Page $window '9-queue'
    # The rows carry the time of the test, so compare them without it.
    $rows = @($table.Items | ForEach-Object { @($_.SubItems | ForEach-Object Text)[0..2] -join ' | ' }) -join '; '
    Assert ($rows -ceq "WORK-VM | Uses it | $([char]0x201C)Pictures of the installer$([char]0x201D) in Claude Code; WORK-VM | Goes next | $([char]0x201C)Release of the library$([char]0x201D) in Codex; WORK-VM | 2nd in line | Claude Code, session dddddddd; WORK-VM-2 | Uses it | Codex, session bbbbbbbb; WORK-VM-3 | Free | ; WORK-VM-3 | Goes next | My Agent 2, session eeeeeeee") "the queue shows every test VM, who has it and who waits ($rows)"
    Assert ((Get-Page $window).Text -match 'renews itself.*20:58:07' -and $table.Items[1].SubItems[3].Text -match '20:40$') 'and how old it is and since when each one waits'
    $wide = 0; foreach ($column in $table.Columns) { $wide += $column.Width }
    Assert ($wide -lt $table.ClientSize.Width) "its columns fit ($wide of $($table.ClientSize.Width))"
    Invoke-Hidden $form 'Take' @((Read-Overview $lined[1..3])); Assert ($table.Items.Count -eq 3) 'an open queue follows the list'
    Set-Hidden $form 'line' $null; $window.Dispose()
    # What the user calls a session is read from Codex in Windows too.
    $env:CODEX_HOME = $private; [IO.File]::WriteAllLines((Join-Path $private 'session_index.jsonl'), @('{"id":"cccccccc-0000-4000-8000-000000000003","thread_name":"Old name"}', 'damaged cccccccc-0000-4000-8000-000000000003', '{"id":"cccccccc-0000-4000-8000-000000000003","thread_name":"Library"}', '{"id":"other","thread_name":"No"}'))
    $called = New-Names @{}; $asked = [Collections.Generic.List[string]]::new(); $asked.Add('cccccccc-0000-4000-8000-000000000003')
    $null = $image.GetType('WindowsToVm.LinuxPart', $true).GetMethod('Name', $hidden).Invoke($null, @($called, $asked)); $env:CODEX_HOME = ''
    Assert ($called.Count -eq 1 -and $called['cccccccc-0000-4000-8000-000000000003'] -ceq 'Library') 'the newest name of a session in Codex in Windows counts'

    # A VM is being created in the approved window.
    Invoke-Hidden $form 'Take' @((Read-Overview $all $mine 14.3))
    Hear $form 'making','WORK-VM-4','4'; Hear $form 'now','Copying Windows 11 Pro to the new VM, 45 %'
    Set-Hidden $form 'since' ([datetime]::Now.AddMinutes(-3.5)); Invoke-Hidden $form 'Progress' @()
    $main = Get-Main $form; Save-Page $form '3-main-making'
    Assert ($main.Rows[3] -ceq 'WORK-VM-4 | Soon | Being created: copying Windows, 45 %, 3 minutes |  | 4 GB' -and $main.Rows[4] -match '^Office') "its row says how far it is ($($main.Rows[3]))"
    Assert ($main.Status -ceq 'This PC has 14 GB of free memory, enough for the 3 VMs that agents can use.' -and $main.List.SelectedItems[0].Text -eq 'WORK-VM-4' -and $main.About -match 'Stopping removes it again') "it is selected, and agents cannot use it yet ($($main.Status))"
    Assert ($main.Buttons -ceq 'Create new VM (off), Queue, Stop creating, Details, Uninstall (off), Close' -and $form.Enabled) "it can be stopped, and the window can be closed ($($main.Buttons))"
    Select-Vm $form 'WORK-VM'
    Assert ((Get-Main $form).Buttons -match '^Create new VM \(off\), Connect \(off\), Disconnect \(off\), Choose checkpoint \(off\), End test, Queue, Details') 'another VM can be freed meanwhile'
    Invoke-Hidden $form 'Take' @((Read-Overview ($all + @{ vm = 'WORK-VM-4'; id = [guid]::NewGuid().ToString(); connected = $false; state = 'Running'; memoryGB = 4 })))
    $main = Get-Main $form
    Assert (@($main.Rows -match '^WORK-VM-4').Count -eq 1 -and $main.Status -match 'enough for the 3 VMs that agents can use') 'Hyper-V knows the new VM too, and it has one row'
    Hear $form (,'asks')
    $main = Get-Main $form
    Assert (-not $form.Enabled -and @($main.Rows -match 'Goes on in the other window').Count -eq 1) 'a question in the approved window comes first'
    Hear $form 'making','WORK-VM-4','4'
    Assert ($form.Enabled) 'and after the answer both go on'
    # Every step has words that fit in the row, also after an hour.
    $source = [IO.StreamReader]::new($image.GetManifestResourceStream('Prepare.ps1')).ReadToEnd()
    $steps = @([regex]::Matches($source, "Tell\.Invoke\((.+)\)\r?\n") | ForEach-Object { [regex]::Matches($_.Groups[1].Value, '[''"]([A-Z][^''"]+)[''"]') } | ForEach-Object { $_.Groups[1].Value.Replace('$($image.Name)', 'Windows 11 Pro') -replace ', \d+ %$' })
    $doing = $image.GetType('WindowsToVm.Overview', $true).GetMethod('Doing', $hidden)
    $rows = @($steps | ForEach-Object { "Being created: $($doing.Invoke($null, @([string]$_))), 100 %, 99 minutes".Replace(', 100 %', $(if ($_ -like 'Copying*') { ', 100 %' })) })
    $most = ($rows | ForEach-Object { [Windows.Forms.TextRenderer]::MeasureText($_, $form.Font).Width } | Measure-Object -Maximum).Maximum
    Assert ($steps.Count -ge 9 -and $most -le $main.List.Columns[2].Width) "each of the $($steps.Count) steps fits in its row ($most of $($main.List.Columns[2].Width))"
    $form.Dispose()

    # The result, when the list shows it.
    $form = New-Main (Read-Overview ($all[0..2] + (New-Vm 'WORK-VM-4' @{}) + $all[3])) $linux
    Set-Hidden $form 'done' 'WORK-VM-4 is ready.'; Set-Hidden $form 'use' 'Agents can use it now, also in sessions that are already open.'; Set-Hidden $form 'pick' 'WORK-VM-4'
    Invoke-Hidden $form 'Finish' @()
    $main = Get-Main $form; Save-Page $form '4-main-ready'
    Assert ($main.Result -ceq 'WORK-VM-4 is ready. Agents can use it now, also in sessions that are already open.' -and $main.List.SelectedItems[0].Text -eq 'WORK-VM-4' -and $main.About -match 'starts each test from its clean state' -and $main.Status -match 'enough for the 4 VMs that agents can use') 'the finished VM is selected and announced'
    $form.Dispose()
    $form = New-Main (Read-Overview @(New-Vm 'WORK-VM' @{})) $linux
    Set-Hidden $form 'begins' $true; Invoke-Hidden $form 'Finish' @()
    $main = Get-Main $form; Save-Page $form '5-main-first-result'
    Assert ($main.Result -match '^WORK-VM is ready\. Start a new session of your agent' -and $main.Result -match 'Open Notepad' -and $main.Status -match '^Agents can use your VM\.') 'the first VM says how to begin'
    Invoke-Hidden $form 'Finish' @(); Assert ((Get-Main $form).Result -ceq $main.Result) 'and says it only once'
    $record = Join-Path $private 'WindowsToVmAgentAdapter.log'
    Assert ([IO.File]::ReadAllText($record) -match '=== \d{4}-\d\d-\d\d' -and [IO.File]::ReadAllText($record) -match 'WORK-VM-4 is ready') 'the record keeps what was said'
    $form.Dispose()

    # The line above the list, when the memory is short. WORK-VM has its memory already.
    $short = @((New-Vm 'WORK-VM' @{ state = 'Running'; reserved = $true; agent = 'Codex'; since = '2026-12-30 20:21' }), (New-Vm 'WORK-VM-2' @{}), (New-Vm 'WORK-VM-3' @{}))
    foreach ($case in @(9, 'This PC has 9 GB of free memory, enough for the 3 VMs that agents can use.'), @(8, 'Agents can use 3 of your VMs. This PC has 8 GB of free memory and keeps 1 GB for Windows, enough for only 1 more.'), @(7.9, 'Agents can use 3 of your VMs. This PC has 7.9 GB of free memory and keeps 1 GB for Windows, enough for only 1 more.'),
                       @(4.9, 'Agents can use 3 of your VMs. This PC has 4.9 GB of free memory and keeps 1 GB for Windows, not enough to start another one.'), @(3, 'Agents can use 3 of your VMs. This PC has 3 GB of free memory and keeps 1 GB for Windows, not enough to start another one.')) {
        $form = New-Main (Read-Overview $short $mine $case[0]) $linux; $said = (Get-Main $form).Status
        if ($case[0] -eq 3) { Save-Page $form '6-main-short' }
        $form.Dispose(); Assert ($said -ceq $case[1]) "with $($case[0]) GB the line says what fits ($said)"
    }

    # A button that is off says why, in the words of this VM.
    $form = New-Main (Read-Overview $all) $linux
    $said = foreach ($name in 'WORK-VM', 'WORK-VM-3', 'Office') { Select-Vm $form $name; Get-Reasons $form }
    Assert ($said[0] -ceq 'Connect: WORK-VM is connected already. | Disconnect: A test uses WORK-VM. You can disconnect it afterwards. | Choose checkpoint: A test uses WORK-VM. You can choose another checkpoint afterwards.') "in use ($($said[0]))"
    Assert ($said[1] -ceq 'Connect: WORK-VM-3 is connected already. | End test: No test uses WORK-VM-3, so there is none to end.') "free ($($said[1]))"
    Assert ($said[2] -ceq 'Disconnect: Office is not connected. There is nothing to take away from agents. | Choose checkpoint: Office is not connected. You choose its checkpoint when you connect it. | End test: No test uses Office, so there is none to end.') "not for tests ($($said[2]))"
    (Get-Hidden $form 'list').SelectedItems.Clear(); Invoke-Hidden $form 'Follow' @()
    Assert ((Get-Reasons $form) -ceq (@('Connect', 'Disconnect', 'Choose checkpoint', 'End test' | ForEach-Object { "${_}: Choose a VM in the list first." }) -join ' | ')) "nothing is chosen ($(Get-Reasons $form))"
    Select-Vm $form 'WORK-VM-3'; Hear $form 'making','WORK-VM-4','4'
    Assert ((Get-Reasons $form) -ceq 'Create new VM: Only one VM is created at a time. Wait until WORK-VM-4 is ready. | Uninstall: Wait until WORK-VM-4 is ready, or stop creating it.') "while one is created ($(Get-Reasons $form))"
    Set-Hidden $form 'stopping' $true; Invoke-Hidden $form 'Follow' @()
    Assert ((Get-Reasons $form) -match 'Stop creating: It is being removed already\.') "and while it is removed ($(Get-Reasons $form))"
    $form.Dispose()

    # What can be wrong with a VM.
    $odd = @((New-Vm 'Renamed' @{ problem = 'x'; problemCode = 'vm_changed' }), (New-Vm 'Broken' @{ problem = 'x'; problemCode = 'checks_failed' }), (New-Vm 'Linux' @{ wslCheckpoint = $true }), (New-Vm 'Busy' @{ state = 'Running' }),
             @{ vm = 'Gone'; id = [guid]::NewGuid().ToString(); connected = $true; problem = 'x'; problemCode = 'vm_lookup_failed' })
    $form = New-Main (Read-Overview $odd $mine 7.5) $linux
    $said = foreach ($one in $odd) { Select-Vm $form $one.vm; $main = Get-Main $form; $why = Get-Reasons $form; "$(@($main.Rows -match "^$($one.vm)")[0]) > $(($main.Buttons -split ', ')[1..2] -join ', ')" }
    Assert (($said -join '; ') -ceq 'Renamed | Yes | Needs attention |  | 4 GB > Connect, Disconnect; Broken | Yes | Needs attention |  | 4 GB > Connect, Disconnect; Linux | Yes | Free |  | 4 GB > Connect (off), Disconnect; Busy | Yes | On |  | 4 GB > Connect (off), Disconnect; Gone | Yes | Deleted in Hyper-V |  |  > Connect (off), Disconnect') "each has its own way out ($($said -join '; '))"
    Assert ($why -ceq 'Connect: Gone is not on this PC anymore. | Choose checkpoint: Gone is not on this PC anymore. | End test: Gone is not on this PC anymore.') "a deleted one says so ($why)"
    Select-Vm $form 'Broken'; Assert ((Get-Reasons $form) -ceq 'End test: Broken needs attention. Choose Connect to see what it needs.') "one with a problem too ($(Get-Reasons $form))"
    Assert ($main.Status -ceq 'This PC has 7.5 GB of free memory, enough for the 2 VMs that agents can use.') "and only good ones count ($($main.Status))"
    Save-Page $form '6-main-problems'
    Set-Hidden $form 'side' (New-Linux 'Ubuntu needs attention.' 'Ubuntu needs attention'); Invoke-Hidden $form 'Follow' @()
    Assert ((Get-Main $form).Buttons -match 'Details, Uninstall, Connect agents, Close') 'a missing Linux part has a button of its own'
    Assert ((Get-Main $form).Status -ceq '2 of your 4 VMs are ready for tests. This PC has 7.5 GB of free memory.') "without it nobody says that agents can use the VMs ($((Get-Main $form).Status))"
    Set-Hidden $form 'done' 'Busy is ready.'; Set-Hidden $form 'use' 'Agents can use it now.'; Invoke-Hidden $form 'Finish' @()
    Assert ((Get-Main $form).Result -ceq 'Busy is ready.') "nor after a finished step ($((Get-Main $form).Result))"
    $one = Read-Overview @($odd[3])
    Assert ($one.GetType().GetMethod('Status', $hidden).Invoke($one, [object[]]@(0, $false)) -match '^Your VM is ready for tests\.' -and $one.GetType().GetMethod('Status', $hidden).Invoke($one, [object[]]@(1, $false)) -match '^1 of your 2 VMs is ready for tests\.') 'one VM reads as one'
    Invoke-Hidden $form 'Take' @((Read-Overview $odd '99.0.0'))
    $main = Get-Main $form
    Assert ($main.Buttons -match '^Create new VM \(off\), Connect \(off\), Disconnect \(off\), Choose checkpoint \(off\), End test \(off\), Queue, Details, Uninstall, Connect agents, Close' -and $main.Adapter -match 'Version 99\.0\.0 is installed and running\. This window is from version .* open it again') 'a window that stayed open through an update changes nothing'
    Assert ((Get-Reasons $form) -match '^Create new VM: This window is from another version\. Close it and open it again\. \| Connect: This window') "and says why ($(Get-Reasons $form))"
    $form.Dispose()

    # A PC without a VM.
    $form = New-Main (Read-Overview @()) $linux
    $main = Get-Main $form; Save-Page $form '7-main-empty'
    Assert (-not $main.Listed -and $main.Status -match '^This PC has no VM yet' -and $main.Buttons -ceq 'Create new VM, If you need an ISO to install the VM, download it directly from Microsoft here., Details, Uninstall, Close') "without a VM the window offers to make one ($($main.Buttons))"
    # The approved window asks this one for the page of Microsoft, and only for that.
    $web = $image.GetType('WindowsToVm.Web', $true); $script:opened = @(); $browser = $web.GetField('Browser', $hidden); $usual = $browser.GetValue($null)
    $browser.SetValue($null, [Action[string]] { param($page) $script:opened += $page })
    Hear $form 'file','https://example.com/other'; $link = Get-Hidden $form 'file'
    [void][Windows.Forms.LinkLabel].GetMethod('OnLinkClicked', $hidden).Invoke($link, @([Windows.Forms.LinkLabelLinkClickedEventArgs]::new($link.Links[0])))
    $browser.SetValue($null, $usual)
    Assert ($opened.Count -eq 2 -and @($opened | Where-Object { $_ -cne 'https://www.microsoft.com/en-us/software-download/windows11' }).Count -eq 0 -and $link.Text.Substring($link.LinkArea.Start, $link.LinkArea.Length) -ceq 'here') "the link and the approved window open the page of Microsoft ($($opened -join ', '))"
    # What a button does is said for the mouse and for a screen reader.
    $mute = @(Get-All $form | Where-Object { $_ -is [Windows.Forms.Button] -and $_.Text -ne 'Close' -and ($_.AccessibleDescription.Length -lt 20 -or ($_.Enabled -and $_.AccessibleDescription -cne $_.Tag) -or (Get-Hidden $form 'tips').GetToolTip($_) -cne $_.AccessibleDescription) })
    Assert ($mute.Count -eq 0) "every button explains itself ($(@($mute | ForEach-Object Text) -join ', '))"
    Hear $form 'making','WORK-VM','4'
    $main = Get-Main $form
    Assert ($main.Listed -and $main.Rows.Count -eq 1 -and $main.Buttons -ceq 'Create new VM (off), Stop creating, Details, Uninstall (off), Close') "and shows how far it is ($($main.Buttons))"
    $form.Dispose()

    # The words about Linux.
    $state = $image.GetType('WindowsToVm.LinuxState', $true)
    function Read-Linux([string[]] $Names, [string] $Distro, [hashtable] $Agents, [string] $Version) {
        $all = [Collections.Generic.List[string]]::new(); foreach ($one in $Names) { $all.Add($one) }
        $answer = $null
        if ($Distro) {
            $answer = [Activator]::CreateInstance($image.GetType('WindowsToVm.LinuxPart+Answer', $true), $true); $answer.version = $Version
            $answer.agents = [Collections.Generic.Dictionary[string,string]]::new(); foreach ($key in ($Agents.Keys | Sort-Object -Descending)) { $answer.agents.Add($key, $Agents[$key]) }
        }
        $seen = $state.GetMethod('Read', $hidden).Invoke($null, [object[]]@($all, $(if ($Distro) { $Distro } else { $null }), $answer))
        return "$(Get-Hidden $seen 'Title')|$(Get-Hidden $seen 'Text')"
    }
    Assert ((Read-Linux @('Debian') 'Debian' @{ Codex = 'yes'; 'Claude Code' = 'yes' } $mine) -ceq '|Codex and Claude Code are connected in Debian.') 'a complete Linux part needs nothing'
    Assert ((Read-Linux @('Debian') 'Debian' @{ 'Claude Code' = 'yes' } $mine) -ceq '|Claude Code is connected in Debian.') 'and only the agents that are there are named'
    Assert ((Read-Linux @() '' @{} '') -match '^No agent was found\|This PC has no Linux with agents') 'a PC without Linux is told so'
    Assert ((Read-Linux @('A','B') '' @{} '') -match '^Which Linux do your agents use\?\|') 'two Linux need an answer'
    Assert ((Read-Linux @('A') 'A' @{} $mine) -match '^No agent was found\|The tools are in A') 'a Linux without a known agent has the tools for any other one'
    $find = $state.GetMethod('Find', $hidden); function Find-Linux([string[]] $Names) { $all = [Collections.Generic.List[string]]::new(); foreach ($one in $Names) { $all.Add($one) }; $find.Invoke($null, [object[]]@(, $all)) }
    Assert ((Find-Linux @('Debian')) -ceq 'Debian' -and $null -eq (Find-Linux @("No-$([guid]::NewGuid().ToString('N'))", "No-$([guid]::NewGuid().ToString('N'))"))) 'one Linux is taken, and of several the program prefers none'
    # The two agents that the program connects itself are the ones in the Linux part.
    $script:linuxPart = [IO.StreamReader]::new($image.GetManifestResourceStream('Linux.py')).ReadToEnd()
    $own = @([regex]::Matches([regex]::Match($linuxPart, '(?m)^AGENTS = \{(.+)\}$').Groups[1].Value, ': "([^"]+)"') | ForEach-Object { $_.Groups[1].Value }) -join ' and '
    Assert ($own -ceq $image.GetType('WindowsToVm.LinuxPart', $true).GetField('Automatic', $hidden).GetRawConstantValue()) "both parts connect the same agents by themselves ($own)"

    # Is there a newer version? The answer of GitHub is an address, and only one form of it counts.
    $web = $image.GetType('WindowsToVm.Web', $true); $project = $web.GetField('Project', $hidden).GetRawConstantValue()
    function Ask-Web([scriptblock] $Server, [string] $Mine = '1.9.0') { @($web.GetMethod('Said', $hidden).Invoke($null, @([Func[string]]$Server, $Mine))) -join '|' }
    Assert ((Ask-Web { "$project/releases/tag/v1.10.0" }) -ceq 'Version 1.10.0 is out.|Open its page') 'a newer version is named, and numbers are compared as numbers'
    Assert ((Ask-Web { "$project/releases/tag/v1.9.0" }) -ceq 'You have the newest version.|' -and (Ask-Web { "$project/releases/tag/v1.8.9" }) -ceq 'You have the newest version.|') 'the same and an older one are no news'
    foreach ($odd in '', "$project/releases", "$project/releases/tag/v2.0.0-rc.1", 'https://example.com/releases/tag/v9.0.0', "$project/releases/tag/v9.0.0/x") { Assert ((Ask-Web { $odd }.GetNewClosure()) -ceq 'GitHub named no version.|Open the page') "any other answer names no version ($odd)" }
    Assert ((Ask-Web { throw [Net.WebException]::new('No network.') }) -ceq 'GitHub did not answer: No network.|Try again') 'without a network it says so'

    # The pipe between the two windows, and what each side takes.
    $kind = $image.GetType('WindowsToVm.Report', $true)
    $told = [Collections.Concurrent.ConcurrentQueue[string]]::new(); $name = [guid]::NewGuid().ToString('N')
    Add-Type -TypeDefinition 'using System; using System.Collections.Concurrent; public static class Ear { public static Action<string[]> To(ConcurrentQueue<string> all, string who) { return delegate(string[] line) { all.Enqueue(who + ":" + String.Join("|", line)); }; } public static Action End(ConcurrentQueue<string> all) { return delegate { all.Enqueue("end"); }; } }'
    $main = $kind.GetMethod('Listen', $hidden).Invoke($null, [object[]]@($name, [Ear]::To($told, 'main')))
    $side = $kind.GetMethod('Open', $hidden).Invoke($null, [object[]]@($name, [Ear]::To($told, 'approved'), [Ear]::End($told)))
    $send = $kind.GetMethod('Send', $hidden)
    $null = $send.Invoke($side, [object[]]@(, [string[]]@('making', "Bench`t1", '4'))); $null = $send.Invoke($main, [object[]]@(, [string[]]@('stop')))
    for ($i = 0; $i -lt 100 -and $told.Count -lt 2; $i++) { Start-Sleep -Milliseconds 50 }
    $main.Dispose(); for ($i = 0; $i -lt 100 -and $told.Count -lt 3; $i++) { Start-Sleep -Milliseconds 50 }
    Assert (((@($told) | Sort-Object) -join '; ') -ceq 'approved:stop; end; main:making|Bench 1|4') "both windows hear each other, and the end ($(@($told) -join '; '))"
    $side.Dispose()

    # Which words the approved window accepts.
    $known = $image.GetType('WindowsToVm.Program', $true).GetMethod('Known', $hidden); $id = [guid]::NewGuid().ToString()
    foreach ($good in @('--windows'), @('--hyperv'), @('--new', $name), @('--connect', $id), @('--disconnect', $id), @('--checkpoint', $id), @('--free', $id)) { Assert ($known.Invoke($null, [object[]]@(, [string[]]$good))) "$($good[0]) is known" }
    foreach ($bad in @('--choose'), @('--remove'), @('--new'), @('--new', '..\x'), @('--connect', 'Office'), @('--checkpoint'), @('--checkpoint', 'Agent'), @('--windows', $id), @('--free', $id, 'x')) { Assert (-not $known.Invoke($null, [object[]]@(, [string[]]$bad))) "$($bad -join ' ') is refused" }

    # The folders for the search of a Windows file travel in one word.
    $start = $image.GetType('WindowsToVm.Program', $true)
    $machines = 'D:\me\Documents\Hyper-V-Machines'
    function New-Word([string] $Profile, $Named) { $start.GetMethod('From', $hidden).Invoke($null, @($Profile, $Named)) }
    $word = New-Word 'D:\me' '"E:\Windows files" '
    $told = { param($one) @($start.GetMethod('Told', $hidden).Invoke($null, @($one))) -join '|' }
    Assert ($word -cmatch '\A--from=[A-Za-z0-9_-]+\z' -and (& $told $word) -ceq "$machines|E:\Windows files|D:\me\Downloads|D:\me\Downloads\iso") "the approved window knows where the user who started it keeps files and wants new VMs ($(& $told $word))"
    Assert ((& $told (New-Word "C:\Test $([char]0x0219)i" '\\server\share')) -ceq "C:\Test $([char]0x0219)i\Documents\Hyper-V-Machines|C:\Test $([char]0x0219)i\Downloads|C:\Test $([char]0x0219)i\Downloads\iso" -and (& $told (New-Word '\\server\home' 'E:\iso')) -ceq '|E:\iso') 'any name arrives whole, and a server is neither asked nor used'
    Assert ((& $told (New-Word 'D:\me' $null)) -ceq "$machines|D:\me\Downloads|D:\me\Downloads\iso" -and (& $told '--from=') -eq '' -and (& $told '--from=A') -eq '' -and (New-Word 'D:\a' ('x' * 9000)) -ceq '--from=') 'nothing, a damaged word and a far too long one do no harm'

    # ---- Before the approval ----
    # The list has nothing to show without the service. Only the second button of a page is a
    # change, and none is pressed here.
    $form = New-Window 'MissingWindow' @($true)
    $null = Invoke-Hidden $form 'First' @($false); $page = Get-Page $form
    Assert ((Get-Names $page) -eq 'Turn on Hyper-V, Close' -and $page.Text -match '^Hyper-V is off\n.*Windows asks for your approval and must restart') 'after the installation the program says that Hyper-V is off'
    Save-Page $form 'missing-hyperv'
    $null = Invoke-Hidden $form 'First' @($true); $page = Get-Page $form
    Assert ((Get-Names $page) -eq 'Repair, Uninstall, Close' -and $page.Text -match '^The Windows service does not answer\n.*Your VMs stay connected') 'a service that does not answer can be repaired or removed'
    Save-Page $form 'missing-service'
    $form.Dispose()
    $goes = $image.GetType('WindowsToVm.MainWindow', $true).GetMethod('Goes', $hidden)
    $text = $goes.Invoke($null, @('Ubuntu'))
    Assert ($text -match 'the tools in Ubuntu go\.\n\nThe VMs and their files stay in Hyper-V' -and $goes.Invoke($null, @($null)) -match 'the tools in your Linux go') 'the removal is asked first and says what goes and what stays'
    $form = New-Window 'Question' @('Uninstall Windows to VM Agent Adapter?', $text, $null, [string[]]@('Uninstall', 'Cancel')); Save-Page $form 'uninstall'; $form.Dispose()

    # What the program says about its installation.
    $side = New-Linux 'Codex and Claude Code are connected in Ubuntu.'; Set-Hidden $side 'Distro' 'Ubuntu'
    $answer = [Activator]::CreateInstance($image.GetType('WindowsToVm.LinuxPart+Answer', $true), $true); $answer.version = $mine
    $answer.agents = New-Names @{ 'Claude Code' = 'yes'; Codex = 'no' }; Set-Hidden $side 'Found' $answer
    $details = $image.GetType('WindowsToVm.DetailsWindow', $true).GetMethod('Rows', $hidden)
    $lines = $details.Invoke($null, [object[]]@((Read-Overview $all), $side, 'Running, starts with Windows'))
    $form = New-Window 'DetailsWindow' @($lines, $true); Save-Page $form '10-details'
    $text = (Get-Page $form).Text
    Assert ($text -match "Version\n$([regex]::Escape($mine))\n" -and $text -match 'Linux\nUbuntu, same version\n(?s:.*)Codex\nNot connected\n(?s:.*)Connected VMs\n3, 2 in use\nUpdates\nCheck for updates\nProject page\ngithub\.com/24vlh/windows-to-vm-agent-adapter\nOther agents\nHow to connect another agent' -and $text -match 'Claude Code\nConnected\n' -and (Get-Names (Get-Page $form)) -eq 'Repair, Open the log, Close') "the details name every part ($text)"
    $told = $form.GetType().GetMethod('Told', $hidden); $link = Get-Hidden $form 'updates'
    $null = $told.Invoke($form, [object[]]@(, [string[]]@('Version 9.0.0 is out.', 'Open its page'))); Save-Page $form '10-details-newer'
    Assert ($link.Text -ceq 'Version 9.0.0 is out. Open its page' -and $link.Text.Substring($link.LinkArea.Start, $link.LinkArea.Length) -ceq 'Open its page') 'a newer version can be opened in the browser'
    $null = $told.Invoke($form, [object[]]@(, [string[]]@('You have the newest version.', '')))
    Assert ($link.Text -ceq 'You have the newest version.' -and $link.LinkArea.Length -eq 0 -and -not $link.TabStop) 'and nothing is offered when there is none'
    Press (Get-Page $form) 'Repair'; Assert (Get-Hidden $form 'Repair') 'and a repair starts there'
    $form.Dispose()
    $form = New-Window 'DetailsWindow' @($details.Invoke($null, [object[]]@((Read-Overview @()), $null, 'Running')), $false)
    Assert ((Get-Page $form).Text -match 'Connected VMs\nNone' -and (Get-Names (Get-Page $form)) -eq 'Open the log, Close') 'while a VM is created nothing is repaired'
    $form.Dispose()

    # ---- A second click while Windows starts the approved window ----
    # Only harmless buttons are pressed, so nothing asks Windows for an approval here.
    $starting = $image.GetType('WindowsToVm.StepWindow', $true).GetProperty('Starting', $hidden)
    function Set-Starting([bool] $Value) { $starting.SetValue($null, $Value, $null) }
    function Test-Closing($Form) {
        $closing = [Windows.Forms.FormClosingEventArgs]::new([Windows.Forms.CloseReason]::UserClosing, $false)
        [void][Windows.Forms.Form].GetMethod('OnFormClosing', $hidden).Invoke($Form, [object[]]@($closing)); -not $closing.Cancel
    }
    $script:pressed = 0
    $question = New-Window 'Question' @('Go on?', 'Text', $null, [string[]]@('Yes', 'No')); $main = New-Window 'MainWindow' @($false, '')
    $button = Invoke-Hidden $main 'Press' @('Try', 'Only counts.', [Action]{ $script:pressed++ })
    foreach ($value in $true, $false) {
        Set-Starting $value
        Press @{ Buttons = @($button) } 'Try'; $open = (Test-Closing $question), (Test-Closing $main)
        Press (Get-Page $question) 'Yes'
        if ($value) { Assert ($script:pressed -eq 0 -and (Get-Hidden $question 'Answer') -eq -1 -and $open -notcontains $true) 'while the approved window starts, a second click does nothing and no window closes' }
        else { Assert ($script:pressed -eq 1 -and (Get-Hidden $question 'Answer') -eq 0 -and $open -notcontains $false) 'and afterwards both windows react again' }
    }
    $question.Dispose(); $main.Dispose(); $button.Dispose()

    # ---- After the approval ----
    $form = New-Window 'ApprovedWindow' @('--windows', '')
    $busy = @{ Next = 'busy'; Title = 'A test VM is in use'; Text = 'An agent uses Test VM 1. Let it finish. If that session is gone, end its test.' }
    Invoke-Hidden $form 'Next' @([Collections.Hashtable]$busy)
    Assert ((Get-Names (Get-Page $form)) -eq 'Try again, End its test, Close') 'a VM in use can be freed'
    $busy.Id = [guid]::NewGuid().ToString(); $busy.Several = $true
    Invoke-Hidden $form 'Next' @([Collections.Hashtable]$busy)
    Assert ((Get-Names (Get-Page $form)) -eq 'Try again, End its test, Leave this VM out, Close') 'a renamed VM in use can be left out'
    Invoke-Hidden $form 'Next' @([Collections.Hashtable]@{ Next = 'enable'; Title = 'Turn on Hyper-V'; Text = 'It is off.' })
    Assert ((Get-Names (Get-Page $form)) -eq 'Turn on Hyper-V, Cancel') 'Hyper-V is never switched on without a yes'
    Invoke-Hidden $form 'Next' @([Collections.Hashtable]@{ Next = 'damaged'; Title = 'The adapter is damaged'; Text = 'The Windows service does not start.' })
    Assert ((Get-Names (Get-Page $form)) -eq 'Repair, Cancel' -and -not (Get-Hidden $form 'Damaged')) 'a damaged program offers its repair'
    Press (Get-Page $form) 'Repair'; Assert (Get-Hidden $form 'Damaged') 'and tells the ordinary window, which starts it'
    $form.Dispose()
    $form = New-Window 'ApprovedWindow' @('--disconnect', $id)
    Invoke-Hidden $form 'AskFor' @('WORK-VM-3', $true)
    Assert ((Get-Page $form).Text -match '^Disconnect WORK-VM-3\?\n' -and (Get-Page $form).Text -match 'no other test VM' -and (Get-Page $form).Text -match 'Nothing changes in Hyper-V' -and (Get-Page $form).Text -match 'as long as it is there' -and (Get-Names (Get-Page $form)) -eq 'Disconnect, Cancel') 'a VM is not disconnected without a question that names it'
    Invoke-Hidden $form 'Next' @([Collections.Hashtable]@{ Next = 'done'; Title = ''; Text = '' })
    Assert (Get-Hidden $form 'Done') 'and after it the window is done'
    $form.Dispose()
    $form = New-Window 'ApprovedWindow' @('--connect', $id)
    Set-Hidden $form 'pairing' $true
    Invoke-Hidden $form 'Next' @([Collections.Hashtable]@{ Next = 'done'; Title = ''; Text = '' })
    Assert (Get-Hidden $form 'Done') 'one VM is connected, and nothing else is asked'
    $form.Dispose()

    # Where the tests of a VM start.
    function New-Point([string] $Name, [string] $Made, [object[]] $Linux = @()) { @{ Name = $Name; Made = [datetime]$Made; Linux = $Linux } }
    function New-Points([string] $Next) { @{ Next = $Next; Title = 'Connect WORK-VM'; Text = 'Enter the local administrator account name and password for "WORK-VM". Use the account name alone.'; Id = $id; Name = 'WORK-VM'; Fresh = $false; First = $false; Fix = [string[]]@(); Several = $false
        Points = [object[]]@((New-Point 'CleanWork' '2026-12-12 14:20' @((New-Point 'CleanWork-WSL' '2026-12-14 10:42'), (New-Point 'Other Linux' '2026-12-13 10:42'))), (New-Point 'Before the update' '2026-12-03 09:05')); Hidden = 1; Point = ''; Linux = $null } }
    function Read-Points { $script:page = Get-Page $form; $script:start, $script:linuxes = $page.Lists }
    $form = New-Window 'ApprovedWindow' @('--connect', $id); $null = $form.Handle
    $points = New-Points 'password'; Invoke-Hidden $form 'Next' @([Collections.Hashtable]$points); Read-Points
    Assert ($page.Lists.Count -eq 2 -and $start.SelectedIndex -eq -1 -and $start.Items[0] -ceq 'CleanWork, 12 December 2026, 14:20' -and $page.Text -match 'One more is not in the list, because it was made while Windows was on') "each checkpoint stands with its time, and the program guesses none ($($start.Items -join '; '))"
    foreach ($one in $page.Boxes) { $one.Text = 'tester' }; Press $page 'Continue'
    Assert ((Get-Page $form).Text -match 'Choose the checkpoint that tests start from' -and -not (Get-Hidden $form 'pairing')) 'and the VM is not connected without one'
    $start.SelectedIndex = 0; Assert ($linuxes.Items.Count -eq 3 -and $linuxes.Items[0] -ceq 'None' -and $linuxes.SelectedIndex -eq 1 -and (Get-Page $form).Text -match 'Only for tests that need Linux') 'the one for Linux with the usual name is chosen with it'
    Save-Page $form '7-connect-checkpoint'
    Assert ((Get-Names $page) -eq 'Continue, Cancel') 'a VM that the user picked can be cancelled'
    $start.SelectedIndex = 1; Assert ($linuxes.Items.Count -eq 1 -and $linuxes.SelectedIndex -eq 0 -and (Get-Page $form).Text -match 'This checkpoint has none below it') 'another checkpoint shows only its own'
    $form.Dispose()
    $form = New-Window 'ApprovedWindow' @('--checkpoint', $id); $null = $form.Handle
    $points = New-Points 'point'; $points.Title = 'Checkpoint of WORK-VM'; $points.Point = 'CleanWork'; $points.Linux = 'Other Linux'; $points.Hidden = 2
    Invoke-Hidden $form 'Next' @([Collections.Hashtable]$points); Read-Points
    Assert ((Get-Names $page) -eq 'Save, Cancel' -and $page.Boxes.Count -eq 0 -and $start.SelectedIndex -eq 0 -and $linuxes.SelectedIndex -eq 2 -and $page.Text -match '2 more are not in the list') 'a later change shows the present choice and asks for no password'
    Save-Page $form '7-change-checkpoint'
    $points.Linux = ''; Invoke-Hidden $form 'Next' @([Collections.Hashtable]$points); Read-Points; Assert ($linuxes.SelectedIndex -eq 0) 'None stays chosen'
    $form.Dispose(); $form = New-Window 'ApprovedWindow' @('--windows', ''); $null = $form.Handle
    $points.Several = $true; Invoke-Hidden $form 'Next' @([Collections.Hashtable]$points); Assert ((Get-Names (Get-Page $form)) -eq 'Save, Leave this VM out') 'when the program looks at all VMs, this one can be left out'
    $points.Next = 'password'; Invoke-Hidden $form 'Next' @([Collections.Hashtable]$points); Assert ((Get-Names (Get-Page $form)) -eq 'Continue, Leave this VM out') 'also instead of its password'
    $form.Dispose()
    $form = New-Window 'ApprovedWindow' @('--connect', $id); $null = $form.Handle
    $points = New-Points 'password'; $points.Remove('Points'); $points.Fresh = $true; $points.Point = 'AgentWork'; Invoke-Hidden $form 'Next' @([Collections.Hashtable]$points); $page = Get-Page $form
    $named = @($page.Boxes | Where-Object AccessibleName -eq 'Checkpoint name')[0]
    Assert ($page.Lists.Count -eq 0 -and $named.Text -ceq 'AgentWork' -and $page.Text -match 'The checkpoint is made now') 'a VM without checkpoints gets a name for its first one'
    Save-Page $form '7-first-checkpoint'
    foreach ($one in $page.Boxes) { $one.Text = 'tester' }; $named.Text = ' '; Press $page 'Continue'; Assert ((Get-Page $form).Text -match 'Enter a name for the checkpoint') 'and it cannot be empty'
    $form.Dispose()

    # A new VM. The page keeps what was typed and names the first thing that is wrong.
    $place = $private; $rules = $image.GetType('WindowsToVm.NewMachine', $true)
    $file = Join-Path $private 'Windows11.iso'; [IO.File]::WriteAllText($file, 'x')
    $form = New-Window 'ApprovedWindow' @('--windows', '')
    $usualNet = 'c08cb7b8-9b3c-408e-8e30-5e16a3aeb444'; $officeNet = '11111111-2222-3333-4444-555555555555'; $labNet = '66666666-7777-8888-9999-000000000000'
    function New-Plan { @{ Next = 'make'; Title = 'Create new VM'; Text = 'Windows 11 goes on a new VM, which is then set up and connected. This takes about 20 minutes, and longer while other VMs work. You can go on working.'
                           Name = 'WORK-VM-4'; Parent = $place; Instead = $place; Moved = ''; Taken = [string[]]@('WORK-VM','WORK-VM-2','WORK-VM-3'); Account = 'Agent'; Checkpoint = 'AgentWork'; Least = 2; Start = 4; Most = 8; Free = [long](7.5GB); Cores = 4; Present = 20
                           File = ''; Files = [string[]]@(); Computer = 'WORK-VM-4'; ComputerAuto = $true; Region = 'pc'; Switch = $usualNet
                           Regions = @(@{ Id = 'pc'; Locale = 'en-US'; Keyboard = '0409:00000409'; TimeZone = 'Eastern Standard Time'; Custom = '' }, @{ Id = 'uk'; Locale = 'en-GB'; Keyboard = '0809:00000809'; TimeZone = 'GMT Standard Time'; Custom = '' })
                           Networks = @(@{ Id = $usualNet; Name = 'Default Switch'; Kind = 'Internal'; Usual = $true }, @{ Id = $officeNet; Name = 'Office'; Kind = 'External'; Usual = $false }, @{ Id = $labNet; Name = 'Lab'; Kind = 'Private'; Usual = $false }) } }
    $script:unused = [long](7.5GB); $approved = $image.GetType('WindowsToVm.ApprovedWindow', $true); $measure = $approved.GetField('Unused', [Reflection.BindingFlags]'Static, NonPublic')
    if ($measure) { $measure.SetValue($null, [Func[long]]{ $script:unused }) }
    # The drive of this computer can be full. The page counts what the check gives it.
    $script:left = [long](100GB); $rules.GetField('Left', [Reflection.BindingFlags]'Static, NonPublic').SetValue($null, [Func[IO.DriveInfo, long]]{ $script:left })
    function Read-Form { $script:page = Get-Page $form; $script:box = @{}; foreach ($one in $page.Boxes + $page.Lists) { $box[$one.AccessibleName] = $one } }
    Invoke-Hidden $form 'Next' @([Collections.Hashtable](New-Plan))
    Read-Form
    Assert ($box['VM name'].Text -ceq 'WORK-VM-4' -and $box['Folder'].Text -ceq $place -and $box['Account'].Text -ceq 'Agent' -and $box['Windows 11 file'].Text -eq '') 'name, folder and account have a value from the start'
    Assert ($page.Text -match [regex]::Escape((Join-Path $place 'WORK-VM-4')) -and $page.Text -match '100 GB are free there') 'the page shows where the VM will lie'
    Assert ($page.Text -match 'If you need an ISO to install the VM, download it directly from Microsoft here\.') 'the page says where Windows comes from'
    $names = ((Get-Names $page) -split ', ' | Sort-Object) -join ', '
    Assert ($names -ceq 'Automatic, Cancel, Choose, Choose, Create VM') "it can be left ($names)"
    # Three names. The one of the computer follows the VM until somebody types another.
    $auto = @($page.Buttons | Where-Object Text -eq 'Automatic')[0]
    Assert ($box['Computer name'].Text -ceq 'WORK-VM-4' -and -not $auto.Enabled) 'the computer has the name of the VM at first'
    $box['VM name'].Text = 'Build  Lab_02 with more words'; Assert ($box['Computer name'].Text -ceq 'BUILD-LAB-02-WI') "it follows the VM ($($box['Computer name'].Text))"
    $box['VM name'].Text = '2027'; Assert ($box['Computer name'].Text -ceq 'TEST-VM') 'a name of digits only becomes TEST-VM'
    $box['Account'].Text = 'test-vm'; Assert ($box['Computer name'].Text -notin '', 'TEST-VM', '2027' -and -not $rules::ComputerName($box['Computer name'].Text, 'test-vm')) "and another one when the account has that name ($($box['Computer name'].Text))"
    $box['Account'].Text = 'Agent'; $box['Computer name'].Text = 'LAB-WIN-02'; $box['VM name'].Text = 'Build Lab 02'; $box['Folder'].Text = $private
    Assert ($box['Computer name'].Text -ceq 'LAB-WIN-02' -and $auto.Enabled) 'a typed name stays when the VM gets another one'
    Press $page 'Automatic'; Assert ($box['Computer name'].Text -ceq 'BUILD-LAB-02' -and -not $auto.Enabled) 'Automatic brings back the name that follows'
    $box['VM name'].Text = 'WORK-VM-4'; Assert ($box['Computer name'].Text -ceq 'WORK-VM-4') 'and it follows again'
    # Region and network say what they mean.
    Assert ($box['Region'].Text -ceq 'As on this PC' -and $page.Text -match 'en-US, keyboard US, Eastern Standard Time') 'the region is the one of this PC at first'
    $box['Region'].SelectedIndex = 1; Assert ((Get-Page $form).Text -match 'en-GB, keyboard United Kingdom, GMT Standard Time') 'the United Kingdom can be chosen'; $box['Region'].SelectedIndex = 0
    Assert (($box['Network'].Items -join '; ') -ceq 'Internet through this PC; Office (your network); Lab (only VMs)' -and $box['Network'].SelectedIndex -eq 0 -and $page.Text -match 'Other devices in your network cannot reach it.*Until Windows is set up it has no network') 'the usual network is chosen, and every other one can be seen'
    $box['Network'].SelectedIndex = 1; Assert ((Get-Page $form).Text -match 'joins your own network like another PC') 'the own network says what it opens'
    $box['Network'].SelectedIndex = 2; Assert ((Get-Page $form).Text -match 'Without internet') 'a network without internet says so'; $box['Network'].SelectedIndex = 0
    Assert ($page.Text -match 'No file was found in your Downloads folder') 'without a file the page says what is missing'
    $steps = @(
        @{ Say = 'Choose the Windows 11 file'; Box = 'Windows 11 file'; Text = $file; Left = [long](59.5GB) }
        @{ Say = 'has 59 GB free. The VM needs 60 GB.'; Left = [long](100GB) }
        @{ Say = '7.5 GB of free memory, and the new VM needs 9 GB'; Start = 1 }
        @{ Say = 'Enter a password'; Box = 'Password'; Text = 'one' }
        @{ Say = 'passwords are different'; Box = 'VM name'; Text = 'work-vm-2' }
        @{ Say = 'already has a VM with the name WORK-VM-2'; Box = 'VM name'; Text = 'Bench [1]' }
        @{ Say = 'name cannot be used'; Box = 'VM name'; Text = 'Bench 1' }
        @{ Say = 'passwords are different'; Box = 'Folder'; Text = '\\server\share' }
        @{ Say = 'full folder on a drive'; Box = 'Folder'; Text = $file }
        @{ Say = 'file and not a folder'; Box = 'Folder'; Text = $place }
        @{ Say = 'passwords are different'; Box = 'Computer name'; Text = '12345' }
        @{ Say = 'computer'; Box = 'Computer name'; Text = 'LAB_1' }
        @{ Say = 'computer'; Box = 'Computer name'; Text = 'tester' }
        @{ Say = 'passwords are different'; Box = 'Account'; Text = 'guest' }
        @{ Say = 'Windows uses the name Guest itself'; Box = 'Account'; Text = 'Test User' }
        @{ Say = 'up to 20 letters'; Box = 'Account'; Text = 'Tester' }
        @{ Say = 'computer'; Box = 'Computer name'; Text = 'LAB-WIN-02' }
        @{ Say = 'passwords are different'; Box = 'Checkpoint name'; Text = ' ' }
        @{ Say = 'passwords are different'; Box = 'Password again'; Text = 'one' }
        @{ Say = 'Enter a name for the checkpoint'; Box = 'Checkpoint name'; Text = 'Clean state' }
    )
    $slides = @($page.Sliders | Where-Object AccessibleName -ne 'Processor cores'); $cores = @($page.Sliders | Where-Object AccessibleName -eq 'Processor cores')[0]
    Assert ($cores.Minimum -eq 2 -and $cores.Maximum -eq 20 -and $cores.Value -eq 4 -and $page.Text -match '4 of 20') 'a new VM starts with four processor cores and can get all of them'
    $cores.Value = 11; Assert ((Get-Page $form).Text -match '11 of 20') 'the number beside the slider follows it'
    function Read-Memory { @($slides | ForEach-Object AccessibleDescription) -join ', ' }
    Assert ((Read-Memory) -ceq '2 GB, 4 GB, 8 GB' -and $page.Text -match '7.5 GB of free memory') 'the memory starts with the numbers of Hyper-V Toolkit'
    $seen = foreach ($value in 0..4) { $slides[1].Value = $value; Read-Memory }
    Assert (($seen -join '; ') -ceq '2 GB, 4 GB, 8 GB; 2 GB, 4 GB, 8 GB; 2 GB, 6 GB, 8 GB; 2 GB, 8 GB, 8 GB; 2 GB, 10 GB, 10 GB') "the start has steps from 4 to 10 GB and takes the most along ($($seen -join '; '))"
    $slides[2].Value = 0; Assert ((Read-Memory) -ceq '2 GB, 4 GB, 4 GB') 'the most takes the start along, and both stay at 4 GB'
    $slides[0].Value = 3; Assert ((Read-Memory) -ceq '8 GB, 8 GB, 8 GB') 'the least takes both along'
    foreach ($step in $steps) {
        Press (Get-Page $form) 'Create VM'
        $said = (Get-Page $form).Text
        if ($said -notmatch [regex]::Escape($step.Say)) { throw "FAIL it does not say: $($step.Say). The page has: $said" }
        Assert $true "it says: $($step.Say)"
        if ($step['Left']) { $script:left = $step['Left'] }
        if ($step['Start']) { $slides[1].Value = $step['Start'] }
        if ($step['Box']) { $box[$step.Box].Text = $step.Text }
    }
    Assert ($box['Windows 11 file'].Text -ceq $file -and $box['VM name'].Text -ceq 'Bench 1' -and $box['Account'].Text -ceq 'Tester' -and $box['Checkpoint name'].Text -ceq 'Clean state' -and $box['Computer name'].Text -ceq 'LAB-WIN-02') 'and nothing that was typed is lost'
    # A PC without the usual network. Nothing else is taken in silence.
    $plan = New-Plan; $plan.Switch = ''; $plan.Networks = @($plan.Networks | Select-Object -Skip 1); $plan.File = "$file"
    Invoke-Hidden $form 'Next' @([Collections.Hashtable]$plan); Read-Form
    Assert ($box['Network'].SelectedIndex -eq -1 -and $page.Text -match 'usual network of Hyper-V is missing') 'without the usual network none is chosen'
    $slides = @($page.Sliders | Where-Object AccessibleName -ne 'Processor cores'); $box['Password'].Text = 'one'; $box['Password again'].Text = 'one'
    $script:unused = [long](2.7GB); Press $page 'Create VM'
    Assert ((Get-Page $form).Text -match '2.7 GB of free memory, and the new VM needs 5 GB' -and (Get-Page $form).Text -match '2.7 GB of free memory. A VM') 'the button counts the memory that is free now'
    $script:unused = [long](7.5GB); Press (Get-Page $form) 'Create VM'
    Assert ((Get-Page $form).Text -notmatch '2.7 GB') 'and goes on once another VM is off'
    Assert ((Get-Page $form).Text -match 'Choose a network for the VM') 'and the page asks for one'
    # Several files: one click chooses, and nothing is opened before.
    $plan = New-Plan; $plan.Files = [string[]]@('C:\a\Win11_1.iso', 'C:\a\Win11_2.iso'); Invoke-Hidden $form 'Next' @([Collections.Hashtable]$plan); Read-Form
    Assert ($box['Windows 11 file'].Text -eq '' -and $box['Windows 11 file'].Items.Count -eq 2 -and $page.Text -match '2 files were found') 'several files are offered and none is chosen'
    $plan = New-Plan; $plan.Files = [string[]]@('C:\a\Win11_1.iso'); $plan.File = 'C:\a\Win11_1.iso'; Invoke-Hidden $form 'Next' @([Collections.Hashtable]$plan); Read-Form
    Assert ($page.Text -match 'Found in your Downloads folder') 'one file is suggested'
    $box['Windows 11 file'].Text = 'D:\other.iso'; Assert ((Get-Page $form).Text -match 'checked before the VM is created' -and (Get-Page $form).Text -notmatch 'Found in') 'and another one can be typed'
    # A refusal of the engine keeps every choice.
    $plan = New-Plan; $plan.File = "$file"; $plan.Computer = 'LAB-WIN-02'; $plan.ComputerAuto = $false; $plan.Region = 'uk'; $plan.Switch = $officeNet; $plan.Start = 6
    $form.GetType().GetField('making', $hidden).SetValue($form, [Collections.Hashtable]$plan)
    Invoke-Hidden $form 'Next' @([Collections.Hashtable]@{ Next = 'failed'; Title = 'This step did not finish'; Text = 'This folder exists already.'; Code = 'refused'; Made = $false }); Read-Form
    $box['VM name'].Text = 'Another'
    Assert ($box['Computer name'].Text -ceq 'LAB-WIN-02' -and $box['Region'].SelectedIndex -eq 1 -and $box['Network'].SelectedIndex -eq 1 -and $box['Windows 11 file'].Text -ceq $file -and (@($page.Sliders | ForEach-Object AccessibleDescription) -join ',') -match '6 GB' -and $box['Password'].Text -eq '') 'a refusal keeps the names, region, network, file and memory, and no password'
    $form.GetType().GetField('making', $hidden).SetValue($form, [Collections.Hashtable](New-Plan))
    Invoke-Hidden $form 'Next' @([Collections.Hashtable]@{ Next = 'failed'; Title = 'This step did not finish'; Text = 'This PC has 3 GB of free memory.'; Code = 'refused'; Made = $false })
    Assert ((Get-Page $form).Boxes.Count -eq 7 -and (Get-Page $form).Lists.Count -eq 3 -and (Get-Page $form).Text -match '3 GB of free memory') 'a refusal of the step leads back to the page'
    $form.GetType().GetField('making', $hidden).SetValue($form, [Collections.Hashtable](New-Plan))
    Invoke-Hidden $form 'Next' @([Collections.Hashtable]@{ Next = 'failed'; Title = 'This step did not finish'; Text = 'This file does not contain Windows 11.'; Code = 'file_refused'; Made = $false })
    Press (Get-Page $form) 'Try again'
    Assert ((Get-Page $form).Boxes.Count -eq 7 -and (Get-Page $form).Lists.Count -eq 3) 'after another failure Try again opens the page and not the end of the setup'
    # What the program had to choose differently stands beside it, as long as it holds.
    $plan = New-Plan; $plan.Moved = 'Drive C: with your Documents folder has less than 60 GB free, so this is a folder on another drive.'
    $plan.Regions[0].Locale = 'en-GB'; $plan.Regions[0].Keyboard = '0809:00000809'; $plan.Regions[0].TimeZone = 'Central European Standard Time'; $plan.Regions[0].Custom = '0809:A0000809'
    Invoke-Hidden $form 'Next' @([Collections.Hashtable]$plan); Read-Form; Save-Page $form '3-new-vm-other'
    Assert ($page.Text -match 'less than 60 GB free, so this is a folder on another drive\. It goes to') 'a folder on another drive says why'
    Assert ($page.Text -match 'en-GB, keyboard United Kingdom, Central European Standard Time\. Your own keyboard, .*, is not part of Windows, so the VM gets the usual one\.') "a keyboard that the new Windows does not have is named ($($page.Text))"
    $box['Region'].SelectedIndex = 1; Assert ((Get-Page $form).Text -notmatch 'Your own keyboard') 'the United Kingdom replaces nothing'
    $box['Folder'].Text = Join-Path $private 'Lab'; Assert ((Get-Page $form).Text -notmatch 'on another drive') 'a folder that the user typed needs no reason'
    $box['VM name'].Text = 'Lab'; Assert ((Get-Page $form).Text.Contains((Join-Path $private 'Lab') + '.') -and -not (Get-Page $form).Text.Contains('Lab\Lab')) 'and its name is not added twice'
    $plan = New-Plan; $plan.Parent = 'D:\Virtual Machines'; $plan.File = 'D:\Windows 11.iso'
    if (Test-Path 'D:\') { Invoke-Hidden $form 'Next' @([Collections.Hashtable]$plan) }
    Save-Page $form '3-new-vm'
    # A small screen. The page has the most parts, so it is the tallest.
    $room = $image.GetType('WindowsToVm.StepWindow', $true).GetField('Room', $hidden); $usual = $room.GetValue($null)
    $place = $image.GetType('WindowsToVm.StepWindow', $true).GetMethod('Place', $hidden)
    $tall = $form.Height; $script:screen = [Drawing.Rectangle]::new(0, 0, 3000, $tall + 100)
    $room.SetValue($null, [Func[Windows.Forms.Form, Drawing.Rectangle]] { param($window) $script:screen })
    $form.Location = [Drawing.Point]::new(40, 300); $null = $place.Invoke($null, [object[]]@($form))
    Assert ($form.Top -eq 100 -and $form.Left -eq 40 -and $form.Height -eq $tall -and -not $form.AutoScroll) 'a page that would leave the screen at the bottom moves up, and only as far as it must'
    $script:screen = [Drawing.Rectangle]::new(0, 0, 3000, 400); $null = $place.Invoke($null, [object[]]@($form))
    Assert ($form.AutoScroll -and $form.Top -eq 0 -and $form.Height -eq 400) 'a page that is taller than the screen fits on it and scrolls'
    $last = @(Get-All $form | Where-Object { $_ -is [Windows.Forms.Button] -and $_.Text -eq 'Create VM' })[0]
    $form.ScrollControlIntoView($last); $seen = $form.RectangleToClient($last.RectangleToScreen($last.ClientRectangle))
    Assert ($form.ClientRectangle.Contains($seen) -and -not $form.HorizontalScroll.Visible) 'and its last button can be reached without scrolling sideways'
    $script:screen = [Drawing.Rectangle]::new(0, 0, 3000, $tall + 100); $null = $place.Invoke($null, [object[]]@($form))
    Assert (-not $form.AutoScroll -and $form.Height -eq $tall) 'on a larger screen it has its full height again'
    # The same without help from the test: a small page grows into the tall one.
    Invoke-Hidden $form 'Next' @([Collections.Hashtable]@{ Next = 'failed'; Title = 'This step did not finish'; Text = 'Short.'; Code = 'refused'; Made = $true })
    $small = $form.Height; $script:screen = [Drawing.Rectangle]::new(0, 0, 3000, $small + 100); $form.Top = 50
    Invoke-Hidden $form 'Next' @([Collections.Hashtable]$plan)
    Assert ($small -lt $tall - 200 -and $form.AutoScroll -and $form.Top -ge 0 -and $form.Bottom -le $small + 100) "a small page that grows into the tall one stays on the screen by itself ($small to $($form.Height) of $tall)"
    Invoke-Hidden $form 'Next' @([Collections.Hashtable]@{ Next = 'failed'; Title = 'This step did not finish'; Text = 'Short.'; Code = 'refused'; Made = $true })
    Assert (-not $form.AutoScroll -and $form.Height -eq $small) 'and a small page after it has no scroll bar'
    # Two columns where there is room for them, and one below the other where there is not.
    function Get-Left($Control) { foreach ($one in @(Get-All $form)) { $null = $one.Handle }; foreach ($one in @(Get-All $form)) { $one.PerformLayout() }; $form.RectangleToClient($Control.RectangleToScreen($Control.ClientRectangle)).Left }
    $script:screen = [Drawing.Rectangle]::new(0, 0, 4000, 4000); Invoke-Hidden $form 'Next' @([Collections.Hashtable]$plan); Read-Form
    Assert ((Get-Left $box['Account']) -gt (Get-Left $box['VM name']) + 200) "on a wide screen Windows stands beside the VM ($(Get-Left $box['Account']) and $(Get-Left $box['VM name']), window $($form.Width), room $($room.GetValue($null).Invoke($form).Width))"
    # The small page before it stood in the middle, so the wide one grows over the right edge.
    $wide = $form.Width; Invoke-Hidden $form 'Next' @([Collections.Hashtable]@{ Next = 'failed'; Title = 'This step did not finish'; Text = 'Short.'; Code = 'refused'; Made = $true })
    $script:screen = [Drawing.Rectangle]::new(0, 0, $wide + 30, 4000); $form.Left = 265; Invoke-Hidden $form 'Next' @([Collections.Hashtable]$plan); Read-Form
    Assert ($form.Width -eq $wide -and $form.Left -eq 30) "a page that would leave the screen on the right moves to the left, and only as far as it must ($($form.Left), $($form.Width) of $wide)"
    $script:screen = [Drawing.Rectangle]::new(0, 0, $wide - 20, 4000); Invoke-Hidden $form 'Next' @([Collections.Hashtable]$plan); Read-Form
    Assert ((Get-Left $box['Account']) -eq (Get-Left $box['VM name']) -and $form.Width -le $wide - 20 -and -not $form.HorizontalScroll.Visible) "on a narrow one it stands below it ($($form.Width) of $wide)"
    $room.SetValue($null, $usual); Invoke-Hidden $form 'Next' @([Collections.Hashtable]$plan)
    # The page of a running step, without running one.
    $form.GetType().GetField('working', $hidden).SetValue($form, $true)
    $show = $form.GetType().BaseType.GetMethods($hidden) | Where-Object { $_.Name -eq 'Show' -and $_.GetParameters().Count -eq 3 }
    $none = [Array]::CreateInstance([Collections.Generic.KeyValuePair[string,Action]], 0)
    $null = $show.Invoke($form, [object[]]@('Creating WORK-VM-4', "Copying Windows 11 Pro to the new VM, 45 %$([char]0x2026)`n`nKeep this window open. You can minimize it.", $none))
    $form.GetType().BaseType.GetField('clock', $hidden).GetValue($form).Text = '3 minutes'
    Save-Page $form '4-creating'
    Assert $form.MinimizeBox 'the window can be minimized while a VM is created'
    $form.GetType().GetField('working', $hidden).SetValue($form, $false)
    $form.Dispose()

    # A VM that is ready, with settings that Windows refused.
    $form = New-Window 'ApprovedWindow' @('--new', 'none'); $null = $form.Handle; Set-Hidden $form 'making' ([Collections.Hashtable](New-Plan))
    Invoke-Hidden $form 'Next' @([Collections.Hashtable]@{ Next = 'done'; Title = 'Ready'; Text = ''; Refused = [string[]]@('TaskbarAl', 'the updater of Edge') })
    Assert (-not (Get-Hidden $form 'Done') -and (Get-Page $form).Text -match 'WORK-VM-4 is ready' -and (Get-Page $form).Text -match 'TaskbarAl, the updater of Edge' -and (Get-Names (Get-Page $form)) -ceq 'Continue') 'settings that Windows refused are named once'
    Press (Get-Page $form) 'Continue'; Assert (Get-Hidden $form 'Done') 'and the VM is connected all the same'
    $form.Dispose()

    # A stop. PowerShell wraps the folder that the step wrote into the values of the page.
    Add-Type -TypeDefinition 'using System; using System.Collections; public static class Steps { public static bool Text(Hashtable all, string key) { return all[key] is string; } public static Hashtable Work() { return new Hashtable(); } public static Hashtable Fail(Exception ex) { return new Hashtable(); } public static void Break(Hashtable step) { throw new InvalidCastException("an invented mistake"); } }'
    $given = [Collections.Hashtable](New-Plan); $given.Folder = Join-Path $private 'gone'
    Assert (-not [Steps]::Text($given, 'Folder')) 'the value of the step is wrapped at first'
    $given = $image.GetType('WindowsToVm.Engine', $true).GetMethod('Plain', $hidden).Invoke($null, @($given))
    Assert ([Steps]::Text($given, 'Folder') -and [Steps]::Text($given, 'Name')) 'and plain when the window reads it'
    $form = New-Window 'ApprovedWindow' @('--new', 'none')
    $null = $form.Handle; Set-Hidden $form 'making' $given; Set-Hidden $form 'stopping' $true
    Invoke-Hidden $form 'Next' @([Collections.Hashtable]@{ Next = 'failed'; Title = 'This step did not finish'; Text = 'The pipeline has been stopped.' })
    Assert ((Get-Hidden $form 'Stopped') -and $form.IsDisposed) 'a stopped window ends and says that it was stopped'
    # What follows a step can fail as well. Nobody may wait for a window that says nothing.
    $form = New-Window 'ApprovedWindow' @('--new', 'none'); $null = $form.Handle
    $kinds = [Func[Collections.Hashtable]], [Func[Exception, Collections.Hashtable]], [Action[Collections.Hashtable]]
    $parts = 0..2 | ForEach-Object { [Delegate]::CreateDelegate($kinds[$_], [Steps].GetMethod(('Work', 'Fail', 'Break')[$_])) }
    $form.GetType().BaseType.GetMethod('Work', $hidden).MakeGenericMethod([Collections.Hashtable]).Invoke($form, [object[]](@('A step', 'It works') + $parts))
    for ($i = 0; $i -lt 100 -and (Get-Page $form).Text -match '^A step'; $i++) { [Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 50 }
    Assert ((Get-Page $form).Text -match '^Windows to VM Agent Adapter made a mistake\n.*an invented mistake' -and (Get-Names (Get-Page $form)) -eq 'Close') "a mistake after a step is shown ($((Get-Page $form).Text))"
    $form.Dispose()
    "$script:count page checks passed"
} finally { Remove-Item -LiteralPath $private -Recurse -Force -ErrorAction SilentlyContinue }
