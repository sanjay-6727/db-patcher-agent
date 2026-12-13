Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
function Query($node,$sql,[int]$Timeout=30) {
    SqlServer\Invoke-Sqlcmd -ServerInstance $node.endpoint -Database master -Query $sql -ConnectionTimeout 10 -QueryTimeout $Timeout -AbortOnError -ErrorAction Stop -TrustServerCertificate:$script:c.trustServerCertificate
}
function Literal([string]$s) { "N'"+$s.Replace("'","''")+"'" }
function Ident([string]$s) { '['+$s.Replace(']',']]')+']' }
function Audit($state,$detail) {
    $script:state=$state
    $record=[ordered]@{utc=[DateTime]::UtcNow.ToString('o');state=$state;detail=$detail}
    $record | ConvertTo-Json -Depth 12 -Compress | Add-Content "$script:run/audit.jsonl" -Encoding UTF8
    $record | ConvertTo-Json -Depth 12 | Set-Content "$script:run/report.json" -Encoding UTF8
    Write-Host "$state : $($detail | ConvertTo-Json -Depth 5 -Compress)"
}
function HostRun($node,[scriptblock]$code,[object[]]$arguments=@()) {
    if($node.hostName -in @('localhost','.',$env:COMPUTERNAME)){ & $code @arguments }
    else { Invoke-Command -ComputerName $node.hostName -ScriptBlock $code -ArgumentList $arguments -ErrorAction Stop }
}
function Inventory($n) {
    $r=Query $n "SELECT CAST(SERVERPROPERTY('ProductVersion') AS varchar(40)) build, CAST(SERVERPROPERTY('Edition') AS nvarchar(128)) edition, COALESCE(CAST(SERVERPROPERTY('InstanceName') AS nvarchar(128)),'MSSQLSERVER') instanceName, CAST(SERVERPROPERTY('IsClustered') AS int) fci, CAST(SERVERPROPERTY('IsHadrEnabled') AS int) hadr, CAST(SERVERPROPERTY('ComputerNamePhysicalNetBIOS') AS nvarchar(128)) physicalHost"
    if($r.instanceName -ne $n.instanceName){throw 'Instance identity mismatch'}
    $actual=HostRun $n { $env:COMPUTERNAME }
    if($r.physicalHost -ne $actual){throw 'SQL endpoint does not match physical host'}
    $r
}
function Preflight($n, [switch]$DiagnosticOnly, [switch]$BackupOnly) {

    $issues = @(HostRun $n {
        param($min, $patch, $backup)

        $rebootPaths = @(
            'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending',
            'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
        )

        foreach ($p in $rebootPaths) {
            if (Test-Path $p) {
                "Pending reboot: $p"
            }
        }

        $registryPath = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager'

        $property = Get-ItemProperty `
            -Path $registryPath `
            -Name PendingFileRenameOperations `
            -ErrorAction SilentlyContinue

        if ($null -ne $property) {
            $pending = @(
                $property.PendingFileRenameOperations |
                Where-Object {
                    $_ -and $_.Trim()
                }
            )

            foreach ($file in $pending) {
                "Pending file operation: $file"
            }
        }

        foreach ($path in @($patch, $backup, $env:SystemRoot)) {

            if ($path -notmatch '^[A-Za-z]:\\') {
                "Invalid local path: $path"
                continue
            }

            try {
                $drive = Get-PSDrive `
                    -Name $path.Substring(0,1) `
                    -ErrorAction Stop

                if ($drive.Free -lt ($min * 1GB)) {
                    "Insufficient disk space: $path"
                }
            }
            catch {
                "Disk check failed: $path"
            }
        }

    } @($script:c.minimumFreeGB, $n.patchPath, $n.backupDirectory))

    try {
        $busy = Query $n "
            SELECT CAST(session_id AS nvarchar(128)) AS name
            FROM sys.dm_exec_requests
            WHERE command LIKE 'BACKUP%'
               OR command LIKE 'RESTORE%'
            UNION ALL
            SELECT j.name
            FROM msdb.dbo.sysjobactivity a
            JOIN msdb.dbo.sysjobs j ON j.job_id = a.job_id
            WHERE a.session_id = (
                SELECT MAX(session_id)
                FROM msdb.dbo.syssessions
            )
            AND a.start_execution_date IS NOT NULL
            AND a.stop_execution_date IS NULL;
        "

        foreach ($job in @($busy | Where-Object { $_ })) {
            $issues += "Active backup, restore or job: $($job.name)"
        }
    }
    catch {
        $issues += "Job check failed: $($_.Exception.Message)"
    }

    try {
        $bad = Query $n "
            SELECT name
            FROM sys.databases
            WHERE state_desc <> 'ONLINE'
            AND database_id <> 2
        "

        foreach ($db in @($bad | Where-Object { $_ })) {
            $issues += "Non-online database: $($db.name)"
        }
    }
    catch {
        $issues += "Database check failed: $($_.Exception.Message)"
    }

    if ($BackupOnly) {
        $blockingIssues = @()

        foreach ($issue in $issues) {
            if ($issue -match '^Pending (reboot|file operation):') {
                Audit 'BACKUP_ADVISORY' @{
                    node = $n.id
                    issue = $issue
                }
            }
            else {
                $blockingIssues += $issue
            }
        }

        $issues = @($blockingIssues)
    }

    if ($issues.Count -gt 0) {

        foreach ($issue in $issues) {
            Write-Warning $issue

            Audit 'PREFLIGHT_WARNING' @{
                node = $n.id
                issue = $issue
            }
        }

        if ($DiagnosticOnly) {
            $script:preflightBlocked = $true
        }
        else {
            throw "Preflight blocked: $($issues -join '; ')"
        }
    }
    else {
        Audit 'PREFLIGHT_PASSED' $n.id
    }
}


function Baseline($n, $i) {

    Write-Host "[BASELINE] Collecting inventory..." -ForegroundColor Cyan

    $inventory = [ordered]@{
        build        = [string]$i.build
        edition      = [string]$i.edition
        instanceName = [string]$i.instanceName
        physicalHost = [string]$i.physicalHost
        fci          = [int]$i.fci
        hadr         = [int]$i.hadr
    }

    Write-Host "[BASELINE] Collecting SQL configuration..." -ForegroundColor Cyan

    $configuration = @(
        Query $n 'SELECT name,value,value_in_use FROM sys.configurations' |
        ForEach-Object {
            [PSCustomObject]@{
                name         = [string]$_.name
                value        = [string]$_.value
                value_in_use = [string]$_.value_in_use
            }
        }
    )

    Write-Host "[BASELINE] Collecting databases..." -ForegroundColor Cyan

    $databases = @(
        Query $n 'SELECT name,state_desc,recovery_model_desc FROM sys.databases' |
        ForEach-Object {
            [PSCustomObject]@{
                name                = [string]$_.name
                state_desc          = [string]$_.state_desc
                recovery_model_desc = [string]$_.recovery_model_desc
            }
        }
    )

    Write-Host "[BASELINE] Collecting target SQL services..." -ForegroundColor Cyan

    $services = @(HostRun $n {
        param($instance)

        if ($instance -eq 'MSSQLSERVER') {
            $names = @('MSSQLSERVER', 'SQLSERVERAGENT')
        }
        else {
            $names = @(
                ('MSSQL$' + $instance),
                ('SQLAgent$' + $instance)
            )
        }

        Get-Service -Name $names -ErrorAction SilentlyContinue |
        ForEach-Object {
            [PSCustomObject]@{
                Name      = [string]$_.Name
                Status    = [string]$_.Status
                StartType = [string]$_.StartType
            }
        }
    } @($n.instanceName) | ForEach-Object {
        [PSCustomObject]@{
            Name      = [string]$_.Name
            Status    = [string]$_.Status
            StartType = [string]$_.StartType
        }
    })

    $baseline = [ordered]@{
        inventory     = $inventory
        configuration = $configuration
        databases     = $databases
        services      = $services
    }

    Write-Host "[BASELINE] Saving JSON report..." -ForegroundColor Cyan

    $baseline |
        ConvertTo-Json -Depth 5 |
        Set-Content "$script:run/$($n.id)-baseline.json" -Encoding UTF8

    Audit 'BASELINE_COMPLETED' @{
        node = $n.id
        databases = $databases.Count
        configurationItems = $configuration.Count
        services = $services.Count
    }
}


function Backup($n){
    $dbs=Query $n "SELECT name FROM sys.databases WHERE database_id<>2 AND source_database_id IS NULL AND (replica_id IS NULL OR sys.fn_hadr_is_primary_replica(name)=1)"
    $size=Query $n "SELECT COALESCE(SUM(CAST(size AS bigint))*8192,0) bytes FROM sys.master_files WHERE type=0 AND database_id<>2"
    HostRun $n {param($dir,$bytes) if((Get-PSDrive $dir.Substring(0,1)).Free -lt $bytes){throw 'Backup capacity insufficient'}; New-Item -ItemType Directory -Path $dir -Force | Out-Null} @($n.backupDirectory,[long]$size.bytes)
    foreach($db in $dbs){
        $path=$n.backupDirectory.TrimEnd('\')+'\'+[guid]::NewGuid().ToString()+'.bak'
        $id=Ident $db.name; $p=Literal $path
        Query $n "BACKUP DATABASE $id TO DISK=$p WITH COPY_ONLY,CHECKSUM; RESTORE VERIFYONLY FROM DISK=$p WITH CHECKSUM;" -Timeout 7200 | Out-Null
        Audit 'BACKUP_VERIFIED' @{node=$n.id;database=$db.name;path=$path}
    }
}
function Stage($n){
    HostRun $n {
        param($path,$url,$hash)
        if($hash -notmatch '^[a-fA-F0-9]{64}$'){throw 'Pinned SHA256 required'}
        if(!(Test-Path -LiteralPath $path)){
            if($url -notmatch '^https://(download\.microsoft\.com|catalog\.s\.download\.windowsupdate\.com)/'){throw 'Approved Microsoft HTTPS URL required'}
            New-Item -ItemType Directory -Path (Split-Path $path) -Force | Out-Null
            Invoke-WebRequest -Uri $url -OutFile "$path.partial" -UseBasicParsing
            Move-Item "$path.partial" $path -Force
        }
        if((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ne $hash){throw 'Hash mismatch'}
        $sig=Get-AuthenticodeSignature -LiteralPath $path
        if($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'CN=Microsoft Corporation(,|$)'){throw 'Invalid Microsoft signature'}
    } @($n.patchPath,$script:c.patchUrl,$script:c.sha256)
}
function AGHealth($n){
    $rows=@(Query $n "SELECT ag.name, ar.replica_server_name, rs.role_desc, rs.connected_state_desc, rs.synchronization_health_desc, ar.availability_mode_desc FROM sys.availability_groups ag JOIN sys.availability_replicas ar ON ag.group_id=ar.group_id JOIN sys.dm_hadr_availability_replica_states rs ON ar.replica_id=rs.replica_id")
    if($rows.Count -ne 2 -or @($rows | Where-Object {$_.name -ne $script:c.agName -or $_.connected_state_desc -ne 'CONNECTED' -or $_.synchronization_health_desc -ne 'HEALTHY' -or $_.availability_mode_desc -ne 'SYNCHRONOUS_COMMIT'}).Count){throw 'Unsupported or unhealthy AG'}
    $bad=Query $n "SELECT database_id FROM sys.dm_hadr_database_replica_states WHERE synchronization_state_desc <> 'SYNCHRONIZED' OR is_suspended=1"
    if(@($bad | Where-Object {$_}).Count){throw 'AG databases not synchronized'}
    HostRun $n {Import-Module FailoverClusters; if(@(Get-ClusterNode | Where-Object State -ne 'Up').Count){throw 'Cluster node not up'}; Get-ClusterQuorum | Out-Null}
}
function Validate($n){
    $deadline=(Get-Date).AddMinutes(10)
    do {try{$i=Inventory $n;break}catch{if((Get-Date) -ge $deadline){throw};Start-Sleep 10}}while($true)
    if([version]$i.build -ne [version]$script:c.targetBuild){throw "Unexpected build $($i.build)"}
    $bad=Query $n "SELECT name FROM sys.databases WHERE state_desc<>'ONLINE' AND database_id<>2"
    if(@($bad | Where-Object {$_}).Count){throw 'Database not online'}
    Query $n 'SELECT 1 AS smoke' | Out-Null
    if($script:c.checkDb){foreach($d in (Query $n "SELECT name FROM sys.databases WHERE database_id<>2 AND source_database_id IS NULL AND (replica_id IS NULL OR sys.fn_hadr_is_primary_replica(name)=1)")){ $id=Ident $d.name; Query $n "DBCC CHECKDB ($id) WITH NO_INFOMSGS, ALL_ERRORMSGS" -Timeout 7200 | Out-Null }}
}
function InstallNode($n){
    $i=Inventory $n
    if([version]$i.build -eq [version]$script:c.targetBuild){Validate $n;Audit 'SKIPPED' $n.id;return}
    if([DateTime]::UtcNow -ge [DateTime]::Parse($script:c.windowEndUtc).ToUniversalTime()){throw 'Maintenance window expired'}
    Preflight $n; Stage $n
    Audit 'INSTALLING' $n.id
    $script:mutated=$true
    $exit=HostRun $n {param($path,$instance,$hash) if((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ne $hash){throw 'Installer changed'}; (Start-Process -FilePath $path -ArgumentList @('/quiet','/action=Patch',"/instancename=$instance",'/IAcceptSQLServerLicenseTerms') -Wait -PassThru).ExitCode} @($n.patchPath,$n.instanceName,$script:c.sha256)
    if($exit -in @(3010,1641)){throw "Reboot required ($exit); manual recovery gate"}
    if($exit -ne 0){throw "Setup exit $exit"}
    Validate $n; Audit 'NODE_VALIDATED' $n.id
}
function Invoke-SQLGuard {
    [CmdletBinding()]param([string]$Config,[switch]$Live,[string]$Approval,[ValidateSet("Diagnostics","Backup","Validate","Patch")][string]$Mode="Diagnostics")
    if ($Live) {
    if ($Mode -notin @('Diagnostics','Patch')) {
        throw 'Live cannot be combined with this mode'
    }
    $Mode = 'Patch'
}
$Live = ($Mode -eq 'Patch')
$script:c=Get-Content -LiteralPath $Config -Raw | ConvertFrom-Json
    $script:mutated=$false; $script:preflightBlocked=$false
    $root=Join-Path $PSScriptRoot 'runs'; New-Item -ItemType Directory -Path $root -Force | Out-Null
    $lock=[IO.File]::Open((Join-Path $root 'agent.lock'),'OpenOrCreate','ReadWrite','None')
    try {
        $script:run=Join-Path $root ([guid]::NewGuid().ToString());New-Item -ItemType Directory $script:run | Out-Null
        Audit 'DISCOVERY' @{live=[bool]$Live;mode=$Mode;target=$script:c.targetBuild}
        Import-Module SqlServer -MinimumVersion 22.0
        $nodes=@($script:c.nodes)
        if($script:c.topology -notin @('standalone','ag')){throw 'FCI and other topologies require manual runbook'}
        if(($script:c.topology -eq 'standalone' -and $nodes.Count -ne 1) -or ($script:c.topology -eq 'ag' -and $nodes.Count -ne 2)){throw 'Invalid node count'}
        foreach($n in $nodes){
            if($n.id -notmatch '^[a-zA-Z0-9_-]+$' -or $n.instanceName -notmatch '^[a-zA-Z0-9_]+$'){throw 'Invalid node identifier'}
            $i=Inventory $n
            if($i.fci -eq 1){throw 'FCI detected: manual runbook required'}
            if($script:c.topology -eq 'standalone' -and $i.hadr -eq 1){throw 'HADR enabled: standalone blocked'}
            if([version]$i.build -gt [version]$script:c.targetBuild -or ([version]$i.build).Major -ne ([version]$script:c.targetBuild).Major){throw 'Downgrade or major upgrade blocked'}
            Preflight $n -DiagnosticOnly:(!$Live) -BackupOnly:($Mode -eq "Backup");Baseline $n $i
        }
        if($script:c.topology -eq 'ag'){
            $primary=@($nodes | Where-Object { (Query $_ "SELECT sys.fn_hadr_is_primary_replica($(Literal $script:c.agProbeDatabase)) AS p").p -eq 1 })
            if($primary.Count -ne 1){throw 'Cannot establish unique primary'}
            $primary=$primary[0];$secondary=@($nodes | Where-Object id -ne $primary.id)[0];AGHealth $primary
        }
        if ($Mode -eq 'Backup') {
            if ($script:c.topology -ne 'standalone') {
                throw 'Independent backup currently supports standalone only'
            }

            if ($Approval -cne 'BACKUP') {
                throw 'Explicit BACKUP approval required'
            }

            if ($script:preflightBlocked) {
                throw 'Backup blocked by preflight warnings'
            }

            Audit 'BACKUP_STARTED' 'Starting database backups'

            foreach ($n in $nodes) {
                Backup $n
            }

            Audit 'BACKUP_COMPLETE' 'All selected backups verified'
            return
        }

        if ($Mode -eq 'Validate') {
            Audit 'VALIDATION_STARTED' 'Checking database health'

            foreach ($n in $nodes) {
                $i = Inventory $n

                $bad = @(Query $n "
                    SELECT name FROM sys.databases
                    WHERE state_desc <> 'ONLINE'
                    AND database_id <> 2
                ")

                if ($bad.Count -gt 0) {
                    throw 'Non-online databases detected'
                }

                Query $n 'SELECT 1 AS smoke' | Out-Null

                if ($script:c.checkDb) {
                    $dbs = @(Query $n "
                        SELECT name FROM sys.databases
                        WHERE database_id <> 2
                        AND source_database_id IS NULL
                        AND (replica_id IS NULL
                        OR sys.fn_hadr_is_primary_replica(name)=1)
                    ")

                    foreach ($db in $dbs) {
                        $id = Ident $db.name

                        Audit 'CHECKDB_STARTED' @{
                            node = $n.id
                            database = [string]$db.name
                        }

                        Query $n "DBCC CHECKDB ($id) WITH NO_INFOMSGS, ALL_ERRORMSGS" -Timeout 7200 | Out-Null

                        Audit 'CHECKDB_PASSED' @{
                            node = $n.id
                            database = [string]$db.name
                        }
                    }
                }

                Audit 'HEALTH_VALIDATED' @{
                    node = $n.id
                    build = [string]$i.build
                    targetMatches = (
                        [version]$i.build -eq
                        [version]$script:c.targetBuild
                    )
                }
            }

            Audit 'VALIDATION_COMPLETE' @{
                patchReadinessBlocked = $script:preflightBlocked
                integrityChecksEnabled = $script:c.checkDb
            }

            return
        }

        if(!$Live){if($script:preflightBlocked){Audit 'DRY_RUN_BLOCKED' 'Diagnostics completed; live patching unsafe'}else{Audit 'DRY_RUN_COMPLETE' 'No database or installer changes'};return}
        if($Approval -cne "PATCH $($script:c.targetBuild)"){throw 'Explicit approval required'}
        if([DateTime]::UtcNow -ge [DateTime]::Parse($script:c.windowEndUtc).ToUniversalTime()){throw 'Maintenance window expired'}
        foreach($n in $nodes){Stage $n;Backup $n}
        if($script:c.topology -eq 'ag'){
            InstallNode $secondary;AGHealth $primary
            if([DateTime]::UtcNow -ge [DateTime]::Parse($script:c.windowEndUtc).ToUniversalTime()){throw 'Window expired before failover'}
            Audit 'FAILOVER' $secondary.id;$script:mutated=$true
            Query $secondary "ALTER AVAILABILITY GROUP $(Ident $script:c.agName) FAILOVER" | Out-Null
            Start-Sleep 15;AGHealth $secondary
            if((Query $secondary "SELECT sys.fn_hadr_is_primary_replica($(Literal $script:c.agProbeDatabase)) AS p").p -ne 1){throw 'Failover not confirmed'}
            InstallNode $primary;AGHealth $secondary
        }else{InstallNode $nodes[0]}
        Audit 'COMPLETED' 'All configured nodes validated'
    }catch{if($script:mutated){Audit 'RECOVERY_REQUIRED' $_.Exception.Message}else{Audit 'ABORTED' $_.Exception.Message};throw}finally{$lock.Dispose()}
}
Export-ModuleMember -Function Invoke-SQLGuard








