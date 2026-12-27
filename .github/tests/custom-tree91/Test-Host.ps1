param(
    [Parameter(Mandatory)][string] $Assembly,
    [ValidateSet('original','candidate')][string] $Mode = 'candidate',
    [string] $OutputPath
)
$ErrorActionPreference = 'Stop'
$fixed = $Mode -eq 'candidate'
$Assembly = (Resolve-Path -LiteralPath $Assembly).Path
Import-Module $Assembly -Force
$service = [PowerShellToolsPro.VSCode.TreeViewService]::Instance
foreach ($name in 'Register-VSCodeTreeView','New-VSCodeTreeItem') {
    if ((Get-Command $name).ImplementingType.Assembly.Location -ne $Assembly) { throw "Unexpected assembly for $name" }
}
Write-Host "Testing $Assembly SHA256 $((Get-FileHash -LiteralPath $Assembly).Hash) via PowerShell $($PSVersionTable.PSVersion)"
$results = [ordered]@{}
$failures = [Collections.Generic.List[string]]::new()
function Confirm-Result([string] $Case, [string] $Value, [string] $Expected) {
    Write-Host "$Case = $Value"
    $results.Add($Case,$Value)
    if ($Value -cne $Expected) { $failures.Add("Expected '$Expected' for $Case, got '$Value'") }
}

# Real cmdlets return a fresh root each time. Force enumeration so iterator errors surface.
Register-VSCodeTreeView -Label 'Fresh' -LoadChildren {
    New-VSCodeTreeItem -Label 'Root' -Description 'First description' -Tooltip 'First tip' -HasChildren
}
$view = @($service.GetTreeViews() | Where-Object Label -ceq 'Fresh')
Confirm-Result 'Registered view count' $view.Count 1
$initial = @($service.LoadChildren('Fresh',''))
Confirm-Result 'Initial root' "$($initial[0].TreeViewId):$($initial[0].Path):$($initial[0].HasChildren):$($initial[0].CanInvoke)" 'Fresh:Root:True:False'
$repeated = try { @($service.LoadChildren('Fresh',''))[0].Path } catch { $_.Exception.GetBaseException().GetType().Name }
Confirm-Result 'Second root load' $repeated $(if ($fixed) { 'Root' } else { 'NullReferenceException' })
$service.RefreshTreeView('Fresh')
Confirm-Result 'Explicit refresh' (@($service.LoadChildren('Fresh',''))[0].Path) 'Root'

# Returning a previously constructed item must not append its label to its own path.
$script:reusedRoot = New-VSCodeTreeItem -Label 'Stable'
Register-VSCodeTreeView -Label 'Reuse' -LoadChildren { $script:reusedRoot }
Confirm-Result 'Reused item initial path' (@($service.LoadChildren('Reuse',''))[0].Path) 'Stable'
Confirm-Result 'Reused item second path' (@($service.LoadChildren('Reuse',''))[0].Path) $(if ($fixed) { 'Stable' } else { 'StableStable' })

$script:invocations = [Collections.Generic.List[string]]::new()
$script:generation = 0
Register-VSCodeTreeView -Label 'Nested' -InvokeChild {
    $script:invocations.Add("$($args[0].Path):$($args[0].Description)")
} -LoadChildren {
    param($parent)
    if ($null -eq $parent) {
        New-VSCodeTreeItem -Label 'Group' -Description 'Parent' -HasChildren
    } else {
        $script:generation++
        New-VSCodeTreeItem -Label 'Child' -Description "Item$script:generation"
        New-VSCodeTreeItem -Label 'Other' -DisableInvoke
    }
}
$parentRow = @($service.LoadChildren('Nested',''))[0]
Confirm-Result 'Invokable parent' $parentRow.CanInvoke 'True'
foreach ($n in 1,2) {
    $rows = @($service.LoadChildren('Nested','Group'))
    Confirm-Result "Nested rows $n" "$($rows.Count):$($rows[0].Path):$($rows[0].Description):$($rows[0].CanInvoke):$($rows[1].CanInvoke)" "2:Group\Child:Item${n}:True:False"
}
$service.InvokeChild('Nested','Group')
$service.InvokeChild('Nested','Group\Child')
Confirm-Result 'Invoke parent then latest child' ($script:invocations -join ',') $(if ($fixed) { 'Group:Parent,Group\Child:Item2' } else { 'Group\Other:,Group\Child:Item1' })

# Two distinct views can use the same label at both levels without replacing a parent.
$script:seen = [Collections.Generic.List[string]]::new()
foreach ($id in 'Left','Right') {
    Register-VSCodeTreeView -Label $id -LoadChildren {
        param($parent)
        New-VSCodeTreeItem -Label 'Same' -HasChildren:($null -eq $parent)
    } -InvokeChild { $script:seen.Add("$($args[0].TreeViewId)/$($args[0].Path)") }
    $root = @($service.LoadChildren($id,''))[0]
    $child = @($service.LoadChildren($id,'Same'))[0]
    Confirm-Result "Same label at two levels in $id" "$($root.Path):$($root.HasChildren)/$($child.Path):$($child.HasChildren)" 'Same:True/Same\Same:False'
}
foreach ($id in 'Right','Left') {
    $service.InvokeChild($id,'Same')
    $service.InvokeChild($id,'Same\Same')
}
Confirm-Result 'Cross-view path isolation' ($script:seen -join ',') 'Right/Same,Right/Same\Same,Left/Same,Left/Same\Same'

Register-VSCodeTreeView -Label 'Empty' -LoadChildren {}
Register-VSCodeTreeView -Label 'NoLoader'
Confirm-Result 'Empty iterator' (@($service.LoadChildren('Empty','')).Count) 0
Confirm-Result 'No loader' (@($service.LoadChildren('NoLoader','')).Count) 0

# Connect the real server to its own command queue. Service requests from this
# test runspace in place of the editor's OnIdle handler, with no IDE or PSES.
$server = [PowerShellToolsPro.PoshToolsServer]::new()
$flags = [Reflection.BindingFlags]'Instance, NonPublic'
$bridge = [runspacefactory]::CreateRunspace()
$bridge.Open()
$server.GetType().GetField('_runspace',$flags).SetValue($server,$bridge)
$null = $server.GetType().GetField('_connected',$flags).GetValue($server).Set()
function Read-ServerTree([string] $Name, [string] $Path = '', [string] $Format = 'scalar') {
    $worker = [powershell]::Create()
    try {
        $null = $worker.AddScript({
            param($HostServer, $View, $Node)
            try {
                $rows = @($HostServer.LoadChildren($View, $Node))
                [pscustomobject]@{ Rows=$rows; ErrorType=''; Message='' }
            } catch {
                $e = $_.Exception.GetBaseException()
                [pscustomobject]@{ Rows=@(); ErrorType=$e.GetType().Name; Message=$e.Message }
            }
        }).AddArgument($server).AddArgument($Name).AddArgument($Path)
        $pending = $worker.BeginInvoke()
        $limit = [datetime]::UtcNow.AddSeconds(12)
        do {
            $queued = [PowerShellProTools.CommandQueue]::GetCommand()
            if ($queued) { break }
            Start-Sleep -Milliseconds 10
        } until ($pending.IsCompleted -or [datetime]::UtcNow -gt $limit)
        if (!$queued) { throw "Missing queued request for $Name $Path. $($worker.Streams.Error)" }
        if (!$queued.Value.StartsWith('[PowerShellToolsPro.VSCode.TreeViewService]::Instance.LoadChildren(')) {
            throw "Unexpected server command $($queued.Value)"
        }
        $response = & ([scriptblock]::Create($queued.Value))
        if ($Format -eq 'collection') {
            if ($null -ne $response) { throw 'Expected an empty pipeline' }
            $response = [Collections.Generic.List[object]]::new()
        }
        [PowerShellProTools.CommandQueue]::SetResults($response, $queued)
        $answer = $worker.EndInvoke($pending)
        if ($worker.HadErrors -or $answer.Count -ne 1) { throw "Unsuccessful worker. $($worker.Streams.Error)" }
        return $answer[0]
    } finally {
        $worker.Dispose()
    }
}
try {
    $service.RefreshTreeView('Nested')
    $one = Read-ServerTree 'Nested'
    Confirm-Result 'Server singleton' "$($one.ErrorType)/$($one.Rows.Count)/$($one.Rows[0].Label)" '/1/Group'
    $many = Read-ServerTree 'Nested' 'Group'
    Confirm-Result 'Server array' "$($many.ErrorType)/$($many.Rows.Count)/$($many.Rows.Path -join ',')" '/2/Group\Child,Group\Other'
    $snapshot = [ordered]@{
        parent = $one.Rows
        children = $many.Rows
    }
    $snapshot | ConvertTo-Json -Depth 8 | Set-Content -Encoding utf8 -LiteralPath "$env:RUNNER_TEMP/inventory/rows-$env:TREE.json"
    foreach ($name in 'Empty','NoLoader') {
        foreach ($format in 'scalar','collection') {
            $zero = Read-ServerTree $name '' $format
            $json = ConvertTo-Json -InputObject $zero.Rows -Compress
            $value = "$($zero.ErrorType)/$json"
            Write-Host "$name $format server response '$value' $($zero.Message)"
            $expected = if ($fixed) { '/[]' } elseif ($format -eq 'scalar') { '/[null]' } else { 'InvalidOperationException/[]' }
            Confirm-Result "Server $name $format" $value $expected
        }
    }
    # During startup, ExecutePowerShellMainRunspace<T> times out and returns a real empty sequence.
    $null = $server.GetType().GetField('_connected',$flags).GetValue($server).Reset()
    $offline = try { @($server.LoadChildren('Nested','')).Count } catch { $_.Exception.GetBaseException().GetType().Name }
    Confirm-Result 'Server disconnected child count' $offline $(if ($fixed) { '0' } else { 'InvalidOperationException' })
    Confirm-Result 'Server disconnected view count' (@($server.GetTreeViews()).Count) '0'
} finally {
    $bridge.Dispose()
}
if ($OutputPath) { $results | ConvertTo-Json | Set-Content -LiteralPath $OutputPath -Encoding utf8 }
if ($failures.Count) { throw ($failures -join [Environment]::NewLine) }
Write-Host "Verified $($results.Count) custom tree checks ($Mode)."
