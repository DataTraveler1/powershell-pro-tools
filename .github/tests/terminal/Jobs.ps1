# The job writes its output once. Only successful ReceiveJob calls can drain it.
param([ValidateSet('prepare','wait','audit')][string]$Action, [int]$Index)
$ErrorActionPreference='Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:GITHUB_REPOSITORY -cne 'DataTraveler1/powershell-pro-tools' -or !$IsWindows) { throw 'Disposable Windows runners only' }

function Write-Observation([string]$Name,[hashtable]$Values) {
    $Values.pid=$PID
    $Values.runspace=[Runspace]::DefaultRunspace.InstanceId.ToString()
    $file=Join-Path $PSScriptRoot "$Name.json"
    [IO.File]::WriteAllText("$file.tmp",($Values | ConvertTo-Json -Compress -Depth 6))
    [IO.File]::Move("$file.tmp",$file)
}

if ($Action -eq 'wait') {
    Write-Observation "busy-$Index" @{}
    $answer=Read-Host 'Fixture'
    Write-Observation "release-$Index" @{deliberate=($answer -ceq "[void]$Index")}
} elseif ($Action -eq 'audit') {
    $jobs=@(Get-Job | ForEach-Object {
        @{job=$_.Id; complete=($_.State -eq 'Completed'); pending=$_.HasMoreData; count=$_.Output.Count}
    })
    Write-Observation "audit-$Index" @{jobs=$jobs}
} else {
    $hostAssembly=[PowerShellProTools.Common.StartPoshToolsServerCommand].Assembly
    $server=$hostAssembly.GetType('PowerShellToolsPro.PoshToolsServer',$true)
    $check=$server.GetMethod('GetEditorCommandTimeout',[Reflection.BindingFlags]'Static,NonPublic')
    $tests=@()
    if ($null -ne $check) {
        # Invoke the packaged implementation with synthetic integer inputs.
        # No system clock changes. RPC budgets are tested separately.
        [long]$sample=1798595000000
        $cases=@(
            foreach ($budget in -1000,-1,0,1,25,9998,9999,10000,10001,10002,10003,10049,10050,10051,10052,12500) {
                @{now=$sample; expires=($sample+$budget); label=[string]$budget}
            }
            @{now=$sample; expires=[long]::MinValue; label='min'}
            @{now=$sample; expires=[long]::MaxValue; label='max'}
            @{now=[long]::MaxValue; expires=[long]::MinValue; label='wrap'}
            @{now=[long]::MinValue; expires=[long]::MaxValue; label='far'}
            @{now=([long]::MaxValue-1); expires=[long]::MaxValue; label='last'}
        )
        $tests=@(foreach ($case in $cases) {
            try {
                $actual=$check.Invoke($null,[object[]]@([long]$case.expires,[long]$case.now))
                @{label=$case.label; timeout=[int]$actual}
            } catch {
                if ($_.Exception.GetBaseException() -isnot [System.TimeoutException]) {throw}
                @{label=$case.label; rejected=$true}
            }
        })
    }
    $ids=@(foreach($i in 1..$Index) {
        $job=Start-ThreadJob -Name "Deadline-$i" -ScriptBlock { $true }
        $null=$job | Wait-Job -Timeout 8
        if (!$job.HasMoreData -or $job.Output.Count -ne 1 -or $job.State -ne 'Completed') {throw 'Missing output'}
        $job.Id
    })
    Write-Observation 'ready' @{hostHash=(Get-FileHash -LiteralPath $hostAssembly.Location).Hash; tests=$tests; ids=$ids}
}
