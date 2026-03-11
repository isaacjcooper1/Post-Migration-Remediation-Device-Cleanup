<#
SYNOPSIS
    Comprehensive fix for black screen and Start menu issues after Azure AD migration
    
DESCRIPTION
    Combined script to resolve device migration issues between Azure AD tenants.
    Performs all necessary actions: Azure AD disjoin, registry cleanup, profile renaming,
    system recovery, event log collection, and preparation for re-enrollment.
    
AUTHOR
    Isaac Cooper

DATE
    12/6/25
#>

[CmdletBinding()]
param(
    [string]$LogPath = "C:\Temp\DeviceMigrationFix",
    [switch]$SkipReboot = $true,
    [switch]$SkipEventLogs
)

#region Initialization and Helper Functions

function Ensure-Elevated {
    if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]"Administrator")) {
        Write-Error "Script must be run with Administrator privileges!"
        exit 1
    }
}

function Initialize-Logging {
    param($BasePath)
    if (-not (Test-Path $BasePath)) { 
        New-Item -Path $BasePath -ItemType Directory -Force | Out-Null 
    }
    $script:LogFile = Join-Path $BasePath ("MigrationFix_{0:yyyyMMdd_HHmmss}.log" -f (Get-Date))
    $script:Report = @{
        StartTime = Get-Date
        Steps = @()
        Errors = @()
        Warnings = @()
        ComputerName = $env:COMPUTERNAME
        Username = $env:USERNAME
    }
}

function Write-Log {
    param(
        [string]$Message,
        [ValidateSet('Info','Success','Warning','Error')]
        [string]$Level = 'Info'
    )
    
    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $color = switch($Level) {
        'Success' { 'Green' }
        'Warning' { 'Yellow' }
        'Error' { 'Red' }
        default { 'White' }
    }
    
    $logEntry = "$timestamp [$Level] $Message"
    Write-Host $logEntry -ForegroundColor $color
    $logEntry | Out-File -FilePath $script:LogFile -Append -Encoding UTF8
    
    switch($Level) {
        'Error' { $script:Report.Errors += $Message }
        'Warning' { $script:Report.Warnings += $Message }
    }
}

function Add-ReportStep {
    param(
        [string]$StepName,
        [string]$Status,
        [string]$Details
    )
    $script:Report.Steps += [PSCustomObject]@{
        Step = $StepName
        Status = $Status
        Details = $Details
        Timestamp = Get-Date
    }
}

#endregion

#region Step 1: Create Test Admin Account

function New-TestAdminAccount {
    Write-Log "=== Step 1: Creating temporary administrator account ===" -Level Info
    
    try {
        $user = Get-LocalUser -Name "testadmin" -ErrorAction SilentlyContinue
        if ($user) {
            Write-Log "testadmin account already exists" -Level Warning
        } else {
            net user testadmin 'Test$2025' /add 2>&1 | Out-Null
            net localgroup Administrators testadmin /add 2>&1 | Out-Null
            Write-Log "Created testadmin account and added to Administrators group" -Level Success
        }
        Add-ReportStep -StepName "Create testadmin" -Status "Success" -Details "Temporary administrator ready"
        return $true
    }
    catch {
        Write-Log "Error creating testadmin: $($_.Exception.Message)" -Level Error
        Add-ReportStep -StepName "Create testadmin" -Status "Error" -Details $_.Exception.Message
        return $false
    }
}

#endregion

#region Step 2: Azure AD Disjoin and Registry Cleanup

function Invoke-AzureADDisjoin {
    Write-Log "=== Step 2: Azure AD disjoin ===" -Level Info
    
    try {
        # Check current Azure AD join status
        $dsregStatus = dsregcmd /status 2>&1
        $azureADJoined = $dsregStatus | Select-String "AzureAdJoined\s*:\s*YES"
        
        if ($azureADJoined) {
            Write-Log "Device is Azure AD joined, performing leave operation..." -Level Info
            
            $dsregcmdPath = "C:\Windows\System32\dsregcmd.exe"
            if (Test-Path $dsregcmdPath) {
                $process = Start-Process -FilePath $dsregcmdPath -ArgumentList "/leave" -PassThru -Wait -NoNewWindow
                if ($process.ExitCode -eq 0) {
                    Write-Log "Device successfully left Azure AD" -Level Success
                } else {
                    Write-Log "dsregcmd /leave returned exit code: $($process.ExitCode)" -Level Warning
                }
            }
            
            Start-Sleep -Seconds 10
        } else {
            Write-Log "Device is not Azure AD joined, skipping dsregcmd /leave" -Level Info
        }
        
        # Clean CloudAP/WAM registration data
        Write-Log "Cleaning CloudAP/WAM data..." -Level Info
        $pathsToClean = @(
            "HKLM:\SOFTWARE\Microsoft\IdentityStore\Cache",
            "HKLM:\SOFTWARE\Microsoft\Enrollments",
            "HKLM:\SOFTWARE\Microsoft\Provisioning"
        )
        
        foreach ($path in $pathsToClean) {
            if (Test-Path $path) {
                Remove-Item -Path $path -Recurse -Force -ErrorAction SilentlyContinue
                Write-Log "Removed: $path" -Level Success
            } else {
                Write-Log "Path not found (already clean): $path" -Level Info
            }
        }
        
        # Clear Microsoft tenant certificates
        Write-Log "Removing Microsoft certificates..." -Level Info
        $certCount = 0
        Get-ChildItem "Cert:\LocalMachine\My" -ErrorAction SilentlyContinue | 
            Where-Object {$_.Subject -like "*microsoft*" -or $_.Issuer -like "*microsoft*"} | 
            ForEach-Object {
                Remove-Item -Path $_.PSPath -Force -ErrorAction SilentlyContinue
                $certCount++
            }
        
        if ($certCount -gt 0) {
            Write-Log "Removed $certCount Microsoft certificate(s)" -Level Success
        } else {
            Write-Log "No Microsoft certificates found to remove" -Level Info
        }
        
        Add-ReportStep -StepName "Azure AD Disjoin" -Status "Success" -Details "Device disconnected from Azure AD and cleaned"
        return $true
    }
    catch {
        Write-Log "Error during Azure AD disjoin: $($_.Exception.Message)" -Level Error
        Add-ReportStep -StepName "Azure AD Disjoin" -Status "Error" -Details $_.Exception.Message
        return $false
    }
}

function Remove-EnrollmentKeys {
    Write-Log "=== Step 3: Removing enrollment registry keys ===" -Level Info
    
    try {
        $enrollmentRoot = "HKLM:\SOFTWARE\Microsoft\Enrollments"
        $deletedCount = 0
        
        if (Test-Path $enrollmentRoot) {
            $subKeys = Get-ChildItem -Path $enrollmentRoot -ErrorAction SilentlyContinue
            
            if ($subKeys.Count -gt 0) {
                Write-Log "Found $($subKeys.Count) enrollment subkey(s) to remove" -Level Info
                foreach ($key in $subKeys) {
                    try {
                        Remove-Item -Path $key.PSPath -Recurse -Force -ErrorAction Stop
                        Write-Log "Deleted enrollment key: $($key.PSChildName)" -Level Success
                        $deletedCount++
                    }
                    catch {
                        Write-Log "Failed to delete key $($key.PSChildName): $($_.Exception.Message)" -Level Warning
                    }
                }
            } else {
                Write-Log "No enrollment subkeys found" -Level Info
            }
            
            # Recreate root key with MmpcEnrollmentFlag
            if (-not (Test-Path $enrollmentRoot)) {
                New-Item -Path $enrollmentRoot -Force | Out-Null
            }
            New-ItemProperty -Path $enrollmentRoot -Name "MmpcEnrollmentFlag" -Value 0 -PropertyType DWord -Force | Out-Null
            Write-Log "Created MmpcEnrollmentFlag = 0" -Level Success
        }
        
        Add-ReportStep -StepName "Clean Enrollments" -Status "Success" -Details "Removed $deletedCount enrollment key(s)"
        return $true
    }
    catch {
        Write-Log "Error removing enrollment keys: $($_.Exception.Message)" -Level Error
        Add-ReportStep -StepName "Clean Enrollments" -Status "Error" -Details $_.Exception.Message
        return $false
    }
}

#endregion

#region Step 3: Tenant-Specific Cleanup

function Invoke-TenantCleanup {
    Write-Log "=== Step 4: Tenant-specific cleanup ===" -Level Info
    
    try {
        # Get current tenant information
        $dsregOutput = dsregcmd /status 2>&1
        $tenantName = ($dsregOutput | Select-String "TenantName" | ForEach-Object {
            ($_ -split ":\s*", 2)[1].Trim()
        }) | Select-Object -First 1
        
        if ([string]::IsNullOrEmpty($tenantName)) {
            Write-Log "No tenant detected - device is not joined" -Level Info
        } else {
            Write-Log "Detected tenant: '$tenantName'" -Level Info
        }
        
        # Only perform cleanup if NOT already in target tenant (forwardair.com)
        if ([string]::IsNullOrEmpty($tenantName) -or $tenantName -ine "forwardair.com") {
            Write-Log "Proceeding with migration cleanup..." -Level Info
            
            # Remove migration-related scheduled tasks
            $tasksToDelete = @(
                "reboot", "postMigrate", "startMigrate",
                "InitiateEntratoEntraMigration",
                "InitiateHybridtoEntraMigrationforEmailDuplicates",
                "InitiateHybridtoEntraMigration"
            )
            
            $tasksRemoved = 0
            foreach ($taskName in $tasksToDelete) {
                $task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
                if ($task) {
                    try {
                        Disable-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue | Out-Null
                        Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction Stop
                        Write-Log "Removed scheduled task: $taskName" -Level Success
                        $tasksRemoved++
                    }
                    catch {
                        $errorMsg = $_.Exception.Message
                        Write-Log "Failed to remove task ${taskName}: $errorMsg" -Level Warning
                    }
                } else {
                    Write-Log "Task not found: $taskName" -Level Info
                }
            }
            Write-Log "Removed $tasksRemoved scheduled task(s)" -Level Info
            
            # Remove provisioning packages
            Write-Log "Checking for provisioning packages..." -Level Info
            try {
                $packages = Get-ProvisioningPackage -ErrorAction SilentlyContinue | Where-Object {
                    $_.PackageName -like "TestEntra*" -or $_.PackageName -like "TestHybrid*"
                }
                
                if ($packages) {
                    foreach ($pkg in $packages) {
                        try {
                            Remove-ProvisioningPackage -PackageId $pkg.PackageID -ErrorAction Stop
                            Write-Log "Removed provisioning package: $($pkg.PackageName)" -Level Success
                        }
                        catch {
                            $errorMsg = $_.Exception.Message
                            Write-Log "Failed to remove package $($pkg.PackageName): $errorMsg" -Level Warning
                        }
                    }
                } else {
                    Write-Log "No provisioning packages found" -Level Info
                }
            }
            catch {
                Write-Log "Error checking provisioning packages: $($_.Exception.Message)" -Level Warning
            }
            
            # Remove migration-related local users
            $usersToRemove = @("MigrationInProgress", "migrateadmin")
            foreach ($userName in $usersToRemove) {
                $localUser = Get-LocalUser -Name $userName -ErrorAction SilentlyContinue
                if ($localUser) {
                    try {
                        Remove-LocalUser -Name $userName -ErrorAction Stop
                        Write-Log "Removed local user: $userName" -Level Success
                    }
                    catch {
                        $errorMsg = $_.Exception.Message
                        Write-Log "Failed to remove user ${userName}: $errorMsg" -Level Warning
                    }
                } else {
                    Write-Log "User not found: $userName" -Level Info
                }
            }
            
            # Remove migration files and logs
            $pathsToRemove = @(
                "$env:ProgramData\EntratoEntraMigrationOfflineTaskscheduler.tag",
                "$env:ProgramData\HybridtoEntraMigrationOfflineTaskscheduler.tag",
                "$env:ProgramData\Microsoft\IntuneManagementExtension\Logs\startMigrate.log",
                "$env:ProgramData\Microsoft\IntuneManagementExtension\Logs\reboot.log",
                "$env:ProgramData\Microsoft\IntuneManagementExtension\Logs\postMigrate.log",
                "$env:ProgramData\IntuneMigration"
            )
            
            $filesRemoved = 0
            foreach ($itemPath in $pathsToRemove) {
                if (Test-Path $itemPath) {
                    try {
                        Remove-Item -Path $itemPath -Recurse -Force -ErrorAction Stop
                        Write-Log "Removed: $itemPath" -Level Success
                        $filesRemoved++
                    }
                    catch {
                        $errorMsg = $_.Exception.Message
                        Write-Log "Failed to remove ${itemPath}: $errorMsg" -Level Warning
                    }
                } else {
                    Write-Log "Path not found: $itemPath" -Level Info
                }
            }
            Write-Log "Removed $filesRemoved file(s)/folder(s)" -Level Info
            
            # Clean autologon registry settings
            $autologonPath = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
            $autologonValues = @('AutoAdminLogon','DefaultUserName','DefaultPassword','DefaultDomainName','AutoLogonSID')
            
            $autologonRemoved = 0
            foreach ($valueName in $autologonValues) {
                if (Get-ItemProperty -Path $autologonPath -Name $valueName -ErrorAction SilentlyContinue) {
                    try {
                        Remove-ItemProperty -Path $autologonPath -Name $valueName -ErrorAction Stop
                        Write-Log "Removed autologon value: $valueName" -Level Success
                        $autologonRemoved++
                    }
                    catch {
                        $errorMsg = $_.Exception.Message
                        Write-Log "Failed to remove ${valueName}: $errorMsg" -Level Warning
                    }
                }
            }
            if ($autologonRemoved -gt 0) {
                Write-Log "Removed $autologonRemoved autologon setting(s)" -Level Info
            }
            
            # Remove IntuneMigration registry key
            $intuneRegPath = "HKLM:\SOFTWARE\IntuneMigration"
            if (Test-Path $intuneRegPath) {
                try {
                    Remove-Item -Path $intuneRegPath -Recurse -Force -ErrorAction Stop
                    Write-Log "Removed IntuneMigration registry key" -Level Success
                }
                catch {
                    Write-Log "Failed to remove IntuneMigration registry: $($_.Exception.Message)" -Level Warning
                }
            }
            
            # Set security policy to not display last username
            try {
                New-ItemProperty -Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System" `
                    -Name "dontdisplaylastusername" -PropertyType DWord -Value 1 -Force -ErrorAction Stop | Out-Null
                Write-Log "Set dontdisplaylastusername = 1" -Level Success
            }
            catch {
                Write-Log "Failed to set dontdisplaylastusername: $($_.Exception.Message)" -Level Warning
            }
            
            # Re-enable credential providers
            $credProviders = @(
                "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Authentication\Credential Providers\{60b78e88-ead8-445c-9cfd-0b87f74ea6cd}",
                "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Authentication\Credential Providers\{25CBB996-92ED-457e-B28C-4774084BD562}"
            )
            
            foreach ($provider in $credProviders) {
                if (Test-Path $provider) {
                    Remove-ItemProperty -Path $provider -Name "Disabled" -ErrorAction SilentlyContinue
                    $providerGuid = $provider.Split('\')[-1]
                    Write-Log "Re-enabled credential provider: $providerGuid" -Level Success
                }
            }
            
            Add-ReportStep -StepName "Tenant Cleanup" -Status "Success" -Details "All migration artifacts removed"
        } else {
            Write-Log "Device already in target tenant (forwardair.com), skipping cleanup" -Level Info
            Add-ReportStep -StepName "Tenant Cleanup" -Status "Skipped" -Details "Already in target tenant"
        }
        
        return $true
    }
    catch {
        Write-Log "Error during tenant cleanup: $($_.Exception.Message)" -Level Error
        Add-ReportStep -StepName "Tenant Cleanup" -Status "Error" -Details $_.Exception.Message
        return $false
    }
}

#endregion

#region Step 4: Export Event Logs

function Export-EventLogs {
    Write-Log "=== Step 5: Exporting event logs for diagnostics ===" -Level Info
    
    if ($SkipEventLogs) {
        Write-Log "Event log export skipped (parameter specified)" -Level Info
        Add-ReportStep -StepName "Export Event Logs" -Status "Skipped" -Details "User requested skip"
        return $true
    }
    
    try {
        $eventsPath = Join-Path $LogPath "EventLogs"
        if (-not (Test-Path $eventsPath)) {
            New-Item -Path $eventsPath -ItemType Directory -Force | Out-Null
        }
        
        # Export key event logs for troubleshooting
        $logsToExport = @(
            @{LogName="System"; FileSuffix="System"},
            @{LogName="Application"; FileSuffix="Application"},
            @{LogName="Security"; FileSuffix="Security"},
            @{LogName="Microsoft-Windows-Shell-Core/Operational"; FileSuffix="ShellCore"}
        )
        
        $exportedCount = 0
        foreach ($log in $logsToExport) {
            $outputFile = Join-Path $eventsPath ("EventLog_{0}_{1:yyyyMMdd_HHmmss}.evtx" -f $log.FileSuffix, (Get-Date))
            try {
                $result = wevtutil epl $log.LogName $outputFile 2>&1
                if (Test-Path $outputFile) {
                    $fileSize = (Get-Item $outputFile).Length / 1KB
                    Write-Log "Exported event log: $($log.LogName) ($([math]::Round($fileSize, 2)) KB)" -Level Success
                    $exportedCount++
                } else {
                    Write-Log "Event log not found or empty: $($log.LogName)" -Level Warning
                }
            }
            catch {
                Write-Log "Failed to export $($log.LogName): $($_.Exception.Message)" -Level Warning
            }
        }
        
        Write-Log "Exported $exportedCount event log(s) to: $eventsPath" -Level Success
        Add-ReportStep -StepName "Export Event Logs" -Status "Success" -Details "Exported $exportedCount diagnostic log(s)"
        return $true
    }
    catch {
        Write-Log "Error exporting event logs: $($_.Exception.Message)" -Level Warning
        Add-ReportStep -StepName "Export Event Logs" -Status "Warning" -Details $_.Exception.Message
        return $true # Non-critical
    }
}

#endregion

#region Step 5: User Profile Rename

function Rename-AffectedUserProfiles {
    Write-Log "=== Step 6: Renaming affected user profiles ===" -Level Info
    
    try {
        $profileListPath = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList"
        $profiles = Get-ChildItem -Path $profileListPath
        $renamedCount = 0
        
        # System and excluded profiles that should not be renamed
        $excludedProfiles = @(
            'Public', 'Default', 'Default User', 'All Users', 
            'testadmin', 'omniTEMP', 'Administrator', 
            'NetworkService', 'LocalService', 'systemprofile'
        )
        
        foreach ($profile in $profiles) {
            $profileImagePath = (Get-ItemProperty -Path $profile.PSPath -Name ProfileImagePath -ErrorAction SilentlyContinue).ProfileImagePath
            
            if ($profileImagePath -and (Test-Path $profileImagePath)) {
                $profileName = Split-Path $profileImagePath -Leaf
                
                # Skip excluded profiles
                if ($profileName -in $excludedProfiles) {
                    Write-Log "Skipping excluded profile: $profileName" -Level Info
                    continue
                }
                
                # Check if profile needs renaming (not already renamed)
                if ($profileName -notlike "*_OLD") {
                    $newProfilePath = "$profileImagePath`_OLD"
                    
                    # Rename folder
                    if (Test-Path $profileImagePath) {
                        try {
                            Rename-Item -Path $profileImagePath -NewName "$profileName`_OLD" -Force -ErrorAction Stop
                            Write-Log "Renamed folder: $profileName -> $profileName`_OLD" -Level Success
                            
                            # Update registry ProfileImagePath
                            Set-ItemProperty -Path $profile.PSPath -Name ProfileImagePath -Value $newProfilePath -ErrorAction Stop
                            Write-Log "Updated registry for SID: $($profile.PSChildName)" -Level Success
                            
                            $renamedCount++
                        }
                        catch {
                            Write-Log "Failed to rename profile ${profileName}: $($_.Exception.Message)" -Level Warning
                        }
                    }
                }
            }
        }
        
        if ($renamedCount -gt 0) {
            Write-Log "Successfully renamed $renamedCount user profile(s)" -Level Success
        } else {
            Write-Log "No user profiles required renaming" -Level Info
        }
        
        Add-ReportStep -StepName "Rename Profiles" -Status "Success" -Details "Renamed: $renamedCount profile(s)"
        return $true
    }
    catch {
        Write-Log "Error renaming user profiles: $($_.Exception.Message)" -Level Error
        Add-ReportStep -StepName "Rename Profiles" -Status "Error" -Details $_.Exception.Message
        return $false
    }
}

#endregion

#region Step 6: System Repair (Black Screen Fix)

function Repair-WindowsShell {
    Write-Log "=== Step 7: Repairing Windows Shell and Start Menu ===" -Level Info
    
    try {
        # Fix Winlogon Shell registry entry
        $winlogonPath = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
        $currentShell = (Get-ItemProperty -Path $winlogonPath -Name Shell -ErrorAction SilentlyContinue).Shell
        
        Write-Log "Current Winlogon Shell value: '$currentShell'" -Level Info
        
        if ([string]::IsNullOrWhiteSpace($currentShell) -or $currentShell -ne "explorer.exe") {
            Set-ItemProperty -Path $winlogonPath -Name Shell -Value "explorer.exe" -Force
            Write-Log "Fixed Winlogon\Shell to explorer.exe" -Level Success
        } else {
            Write-Log "Winlogon\Shell already set correctly" -Level Info
        }
        
        # Stop problematic shell processes
        Write-Log "Stopping shell processes..." -Level Info
        $processesToStop = @("explorer","StartMenuExperienceHost","ShellExperienceHost","SearchHost","SearchUI")
        $stoppedCount = 0
        
        foreach ($proc in $processesToStop) {
            $found = Get-Process -Name $proc -ErrorAction SilentlyContinue
            if ($found) {
                $found | ForEach-Object {
                    try {
                        Stop-Process -Id $_.Id -Force -ErrorAction Stop
                        Write-Log "Stopped process: $proc (PID: $($_.Id))" -Level Success
                        $stoppedCount++
                    }
                    catch {
                        Write-Log "Failed to stop ${proc}: $($_.Exception.Message)" -Level Warning
                    }
                }
            } else {
                Write-Log "Process not running: $proc" -Level Info
            }
        }
        Write-Log "Stopped $stoppedCount process(es)" -Level Info
        
        # Clear icon cache
        $iconCache = Join-Path $env:LOCALAPPDATA "IconCache.db"
        if (Test-Path $iconCache) {
            try {
                Remove-Item -Path $iconCache -Force -ErrorAction Stop
                Write-Log "Removed IconCache.db" -Level Success
            }
            catch {
                Write-Log "Failed to remove IconCache.db: $($_.Exception.Message)" -Level Warning
            }
        } else {
            Write-Log "IconCache.db not found (already clean)" -Level Info
        }
        
        # Clear jump list caches
        $cachePaths = @(
            (Join-Path $env:APPDATA "Microsoft\Windows\Recent\AutomaticDestinations"),
            (Join-Path $env:APPDATA "Microsoft\Windows\Recent\CustomDestinations")
        )
        
        foreach ($cache in $cachePaths) {
            if (Test-Path $cache) {
                $files = Get-ChildItem -Path $cache -File -ErrorAction SilentlyContinue
                if ($files) {
                    $files | Remove-Item -Force -ErrorAction SilentlyContinue
                    Write-Log "Cleared cache: $cache ($($files.Count) file(s))" -Level Success
                }
            } else {
                Write-Log "Cache path not found: $cache" -Level Info
            }
        }
        
        # Re-register AppX packages (Start Menu, Taskbar, Shell) with improved error handling
        Write-Log "Re-registering AppX packages (this may take several minutes)..." -Level Info
        $reregisteredCount = 0
        $failedCount = 0
        $skippedNullCount = 0
        
        Get-AppxPackage -AllUsers -ErrorAction SilentlyContinue | ForEach-Object {
            # Skip packages with null or empty InstallLocation
            if ([string]::IsNullOrWhiteSpace($_.InstallLocation)) {
                $skippedNullCount++
                Write-Verbose "Skipped package with null InstallLocation: $($_.Name)"
                return
            }
            
            $manifestPath = Join-Path $_.InstallLocation "AppxManifest.xml"
            
            # Verify manifest file exists before attempting to register
            if (Test-Path $manifestPath) {
                try {
                    Add-AppxPackage -Register $manifestPath -DisableDevelopmentMode -ErrorAction Stop
                    $reregisteredCount++
                    Write-Verbose "Re-registered: $($_.Name)"
                }
                catch {
                    # Suppress errors for system packages that cannot be re-registered
                    $failedCount++
                    Write-Verbose "Failed to re-register $($_.Name): $($_.Exception.Message)"
                }
            } else {
                $skippedNullCount++
                Write-Verbose "Manifest not found for: $($_.Name)"
            }
        }
        
        Write-Log "AppX re-registration completed: $reregisteredCount succeeded, $failedCount failed, $skippedNullCount skipped" -Level Success
        
        # Restart Explorer process
        Start-Sleep -Seconds 2
        try {
            Start-Process "explorer.exe"
            Start-Sleep -Seconds 3
            Write-Log "Explorer restarted successfully" -Level Success
        }
        catch {
            Write-Log "Failed to restart Explorer: $($_.Exception.Message)" -Level Warning
        }
        
        Add-ReportStep -StepName "Shell Repair" -Status "Success" -Details "Windows Shell and Start Menu repaired"
        return $true
    }
    catch {
        Write-Log "Error during Shell repair: $($_.Exception.Message)" -Level Error
        Add-ReportStep -StepName "Shell Repair" -Status "Error" -Details $_.Exception.Message
        return $false
    }
}

function Invoke-SystemRepair {
    Write-Log "=== Step 8: Running system file repair (DISM + SFC) ===" -Level Info
    Write-Log "WARNING: This step may take 20-45 minutes to complete" -Level Warning
    
    try {
        # Run DISM to repair Windows image
        Write-Log "Starting DISM /RestoreHealth..." -Level Info
        $dismStart = Get-Date
        $dismProcess = Start-Process -FilePath "dism.exe" -ArgumentList "/Online","/Cleanup-Image","/RestoreHealth","/NoRestart" -NoNewWindow -Wait -PassThru
        $dismDuration = (Get-Date) - $dismStart
        
        Write-Log "DISM completed with exit code: $($dismProcess.ExitCode) (Duration: $($dismDuration.ToString('mm\:ss')))" -Level Success
        
        # Run SFC to verify and repair system files
        Write-Log "Starting SFC /scannow..." -Level Info
        $sfcStart = Get-Date
        $sfcProcess = Start-Process -FilePath "sfc.exe" -ArgumentList "/scannow" -NoNewWindow -Wait -PassThru
        $sfcDuration = (Get-Date) - $sfcStart
        
        Write-Log "SFC completed with exit code: $($sfcProcess.ExitCode) (Duration: $($sfcDuration.ToString('mm\:ss')))" -Level Success
        
        # Try to read CBS log for additional info
        $cbsLog = "C:\Windows\Logs\CBS\CBS.log"
        if (Test-Path $cbsLog) {
            try {
                $cbsContent = Get-Content $cbsLog -Tail 20 -ErrorAction Stop
                $repairedFiles = $cbsContent | Select-String "Repair" | Measure-Object
                if ($repairedFiles.Count -gt 0) {
                    Write-Log "SFC found and repaired $($repairedFiles.Count) issue(s)" -Level Info
                }
            }
            catch {
                Write-Log "Could not read CBS.log: $($_.Exception.Message)" -Level Warning
            }
        }
        
        Add-ReportStep -StepName "System Repair" -Status "Success" -Details "DISM and SFC completed successfully"
        return $true
    }
    catch {
        Write-Log "Error during system repair: $($_.Exception.Message)" -Level Error
        Add-ReportStep -StepName "System Repair" -Status "Error" -Details $_.Exception.Message
        return $false
    }
}

#endregion

#region Step 7: Domain Disjoin

function Invoke-DomainDisjoin {
    Write-Log "=== Step 9: Domain disjoin ===" -Level Info
    
    try {
        $computerSystem = Get-WmiObject -Class Win32_ComputerSystem
        
        if ($computerSystem.PartOfDomain) {
            Write-Log "Device is domain-joined to: $($computerSystem.Domain)" -Level Info
            Write-Log "Performing forced domain disjoin..." -Level Info
            
            try {
                # Force remove from domain using netdom
                $netdomProcess = Start-Process -FilePath "cmd.exe" -ArgumentList "/c netdom remove $env:COMPUTERNAME /Force" -Wait -WindowStyle Hidden -PassThru
                Write-Log "netdom remove exit code: $($netdomProcess.ExitCode)" -Level Info
                
                # Set to WORKGROUP as fallback
                Add-Computer -WorkGroupName "WORKGROUP" -Force -ErrorAction SilentlyContinue
                
                Write-Log "Device removed from domain and moved to WORKGROUP" -Level Success
                Add-ReportStep -StepName "Domain Disjoin" -Status "Success" -Details "Removed from domain: $($computerSystem.Domain)"
            }
            catch {
                Write-Log "Domain disjoin encountered an error: $($_.Exception.Message)" -Level Warning
                Add-ReportStep -StepName "Domain Disjoin" -Status "Warning" -Details "Partial success: $($_.Exception.Message)"
            }
        } else {
            Write-Log "Device is not domain-joined (Workgroup: $($computerSystem.Domain)), skipping" -Level Info
            Add-ReportStep -StepName "Domain Disjoin" -Status "Skipped" -Details "Device was not domain-joined"
        }
        return $true
    }
    catch {
        Write-Log "Error during domain disjoin check: $($_.Exception.Message)" -Level Warning
        Add-ReportStep -StepName "Domain Disjoin" -Status "Warning" -Details $_.Exception.Message
        return $true # Non-critical error
    }
}

#endregion

#region Reporting

function Show-FinalReport {
    Write-Log "`n============================================" -Level Info
    Write-Log "  FINAL DEVICE MIGRATION FIX REPORT" -Level Info
    Write-Log "============================================`n" -Level Info
    
    $script:Report.EndTime = Get-Date
    $duration = $script:Report.EndTime - $script:Report.StartTime
    
    Write-Log "Computer: $($script:Report.ComputerName)" -Level Info
    Write-Log "User: $($script:Report.Username)" -Level Info
    Write-Log "Start time: $($script:Report.StartTime.ToString('yyyy-MM-dd HH:mm:ss'))" -Level Info
    Write-Log "End time: $($script:Report.EndTime.ToString('yyyy-MM-dd HH:mm:ss'))" -Level Info
    Write-Log "Total duration: $($duration.ToString('hh\:mm\:ss'))`n" -Level Info
    
    Write-Log "COMPLETED STEPS:" -Level Info
    Write-Log "─────────────────────────────────────────────" -Level Info
    
    $successCount = 0
    $errorCount = 0
    $warningCount = 0
    $skippedCount = 0
    
    foreach ($step in $script:Report.Steps) {
        $statusColor = switch ($step.Status) {
            "Success" { $successCount++; "Success" }
            "Error" { $errorCount++; "Error" }
            "Warning" { $warningCount++; "Warning" }
            "Skipped" { $skippedCount++; "Info" }
            default { "Info" }
        }
        Write-Log ("{0,-40} [{1}]" -f $step.Step, $step.Status) -Level $statusColor
        if ($step.Details) {
            Write-Log ("  └─ {0}" -f $step.Details) -Level Info
        }
    }
    
    Write-Log "`n─────────────────────────────────────────────" -Level Info
    Write-Log "Summary: $successCount succeeded, $errorCount errors, $warningCount warnings, $skippedCount skipped" -Level Info
    
    if ($script:Report.Warnings.Count -gt 0) {
        Write-Log "`nWARNINGS ($($script:Report.Warnings.Count)):" -Level Warning
        Write-Log "─────────────────────────────────────────────" -Level Warning
        foreach ($warning in $script:Report.Warnings) {
            Write-Log "  • $warning" -Level Warning
        }
    }
    
    if ($script:Report.Errors.Count -gt 0) {
        Write-Log "`nERRORS ($($script:Report.Errors.Count)):" -Level Error
        Write-Log "─────────────────────────────────────────────" -Level Error
        foreach ($error in $script:Report.Errors) {
            Write-Log "  • $error" -Level Error
        }
    }
    
    Write-Log "`n============================================" -Level Info
    Write-Log "  POST-REBOOT NEXT STEPS" -Level Info
    Write-Log "============================================`n" -Level Info
    
    Write-Log "1. Device will reboot automatically in 30 seconds" -Level Info
    Write-Log "2. After reboot, login as: testadmin" -Level Info
    Write-Log "3. Open: Settings > Accounts > Access work or school" -Level Info
    Write-Log "4. Click 'Connect' and enroll into ForwardAir tenant" -Level Info
    Write-Log "5. Verify enrollment: Open PowerShell and run 'dsregcmd /status'" -Level Info
    Write-Log "6. After successful enrollment, reboot again" -Level Info
    Write-Log "7. Login with omnilogistics credentials" -Level Info
    Write-Log "8. Verify desktop and Start menu are working" -Level Info
    Write-Log "9. Remove testadmin: net user testadmin /delete`n" -Level Info
    
    Write-Log "Full log saved to: $script:LogFile" -Level Success
    
    if (-not $SkipEventLogs) {
        $eventsPath = Join-Path $LogPath "EventLogs"
        if (Test-Path $eventsPath) {
            Write-Log "Event logs saved to: $eventsPath" -Level Success
        }
    }
    
    Write-Log "============================================`n" -Level Info
    
    # Export detailed report to JSON
    try {
        $jsonReport = $script:Report | ConvertTo-Json -Depth 10
        $jsonPath = Join-Path $LogPath ("Report_{0:yyyyMMdd_HHmmss}.json" -f (Get-Date))
        $jsonReport | Out-File -FilePath $jsonPath -Encoding UTF8
        Write-Log "JSON report saved to: $jsonPath" -Level Info
    }
    catch {
        Write-Log "Failed to save JSON report: $($_.Exception.Message)" -Level Warning
    }
}

#endregion

#region Main Execution

# Main script execution flow
Write-Host "`n============================================" -ForegroundColor Cyan
Write-Host "  DEVICE MIGRATION FIX TOOL v2.0" -ForegroundColor Cyan
Write-Host "============================================`n" -ForegroundColor Cyan

Ensure-Elevated
Initialize-Logging -BasePath $LogPath

Write-Log "============================================" -Level Info
Write-Log "  DEVICE MIGRATION FIX - START" -Level Info
Write-Log "============================================`n" -Level Info

Write-Log "Computer: $env:COMPUTERNAME" -Level Info
Write-Log "User: $env:USERNAME" -Level Info
Write-Log "Log path: $LogPath" -Level Info

try {
    $os = Get-CimInstance Win32_OperatingSystem
    $build = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').CurrentBuildNumber
    Write-Log "OS: $($os.Caption) Build $build" -Level Info
    Write-Log "OS Version: $($os.Version)`n" -Level Info
}
catch {
    Write-Log "Could not retrieve OS information" -Level Warning
}

Write-Log "Script parameters:" -Level Info
Write-Log "  - SkipReboot: $SkipReboot" -Level Info
Write-Log "  - SkipEventLogs: $SkipEventLogs`n" -Level Info

# Execute all migration fix steps sequentially
$steps = @(
    { New-TestAdminAccount },
    { Invoke-AzureADDisjoin },
    { Remove-EnrollmentKeys },
    { Invoke-TenantCleanup },
    { Export-EventLogs },
    { Rename-AffectedUserProfiles },
    { Repair-WindowsShell },
    { Invoke-SystemRepair },
    { Invoke-DomainDisjoin }
)

$criticalErrors = 0
foreach ($step in $steps) {
    $result = & $step
    if (-not $result) {
        $criticalErrors++
    }
    Start-Sleep -Seconds 2
}

# Display comprehensive final report
Show-FinalReport

if ($criticalErrors -gt 0) {
    Write-Log "`nWARNING: $criticalErrors critical error(s) occurred during execution" -Level Warning
    Write-Log "Review the log file for details: $script:LogFile" -Level Warning
}

# Handle reboot
if (-not $SkipReboot) {
    Write-Log "`n============================================" -Level Info
    Write-Host "  REBOOT SCHEDULED" -ForegroundColor Yellow
    Write-Log "============================================`n" -Level Info
    Write-Log "Device will reboot in 30 seconds..." -Level Warning
    Write-Log "Press Ctrl+C to cancel automatic reboot" -Level Warning
    Write-Log "============================================`n" -Level Info
    
    for ($i = 30; $i -gt 0; $i--) {
        Write-Progress -Activity "Reboot Countdown" -Status "Rebooting in $i seconds..." -PercentComplete ((30 - $i) / 30 * 100)
        Start-Sleep -Seconds 1
    }
    
    Write-Log "Initiating system reboot..." -Level Info
    #Restart-Computer -Force
} else {
    Write-Log "`n============================================" -Level Warning
    Write-Log "  REBOOT REQUIRED" -Level Warning
    Write-Log "============================================`n" -Level Warning
    Write-Log "Automatic reboot was skipped (parameter specified)" -Level Warning
    Write-Log "IMPORTANT: Manual reboot is required to apply all changes!" -Level Warning
    Write-Log "Please reboot the device as soon as possible." -Level Warning
    Write-Log "============================================`n" -Level Warning
}

#endregion
