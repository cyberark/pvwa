[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]  [string]$Region,
    [Parameter(Mandatory = $true)]  [string]$LogGroup,
    [Parameter(Mandatory = $true)]  [string]$UserDataLogStream,
    [Parameter(Mandatory = $true)]  [string]$PVWAConfigurationLogStream,
    [Parameter(Mandatory = $true)]  [string]$PVWARegistrationLogStream,
    [Parameter(Mandatory = $true)]  [string]$VaultAdminUser,
    [Parameter(Mandatory = $false)] [string]$SSMAdminPassParameterID,
    [Parameter(Mandatory = $false)] [string]$VaultPrivateIP,
    [Parameter(Mandatory = $true)]  [string]$ComponentHostname,
    [Parameter(Mandatory = $false)] [string]$StackName
)

# Configure logging
. "$PSScriptRoot\Common.ps1"
$LogFile = "C:\CyberArk\Deployment\Logs\UserData.log"

# Ensure userdata is running first time
if (Test-Path -Path $LogFile) {
    Write-Output "Userdata already ran, exiting."
    exit 0
}

# Ensure AmazonSSMAgent is enabled and running
try {
    Set-Service AmazonSSMAgent -StartupType Automatic
    Start-Service AmazonSSMAgent
    WriteLog -LogFile $LogFile -LogLevel "INFO" -Log "AmazonSSMAgent state verified successfully"
} catch {
    WriteLog -LogFile $LogFile -LogLevel "ERROR" -Log "Failed to start AmazonSSMAgent: $_"
    exit 1
}

# Execute configCW commands
try {
    & $PSScriptRoot\CloudWatch.ps1 -LogGroup $LogGroup `
        -UserDataLogStream $UserDataLogStream `
        -PVWAConfigurationLogStream $PVWAConfigurationLogStream `
        -PVWARegistrationLogStream $PVWARegistrationLogStream `
        -Region $Region
    ChildScriptErrorHandler -LogFile $LogFile -ScriptName "CloudWatch"
    WriteLog -LogFile $LogFile -LogLevel "INFO" -Log "CloudWatch configuration completed successfully"
} catch {
    WriteLog -LogFile $LogFile -LogLevel "ERROR" -Log "Failed to configure CloudWatch: $_"
    exit 1
}

WriteLog -LogFile $LogFile -LogLevel "INFO" -Log "Getting Admin password from ssm"
$SecuredAdminPassword = ConvertTo-SecureString -AsPlainText (Get-SSMParameterValue -Name "$SSMAdminPassParameterID" -WithDecryption $true).Parameters.Value -Force

# PVWA registration block
try {
    & $PSScriptRoot\PVWAComponentRegistration.ps1 -VaultIpAddress $VaultPrivateIP `
        -VaultAdminUser $VaultAdminUser `
        -VaultPort 1858 `
        -AdminPassword $SecuredAdminPassword
    ChildScriptErrorHandler -LogFile $LogFile -ScriptName "PVWAComponentRegistration"
    WriteLog -LogFile $LogFile -LogLevel "INFO" -Log "PVWA component registration completed successfully"
} catch {
    WriteLog -LogFile $LogFile -LogLevel "ERROR" -Log "Failed to register PVWA component: $_"
    exit 1
}

# Generate and apply a new self-signed certificate to the existing HTTPS binding on Default Web Site
try {
    & $PSScriptRoot\CreateSelfCertAndBind.ps1 -CertificateDnsName "pvwa"
    ChildScriptErrorHandler -LogFile $LogFile -ScriptName "CreateSelfCertAndBind"
    WriteLog -LogFile $LogFile -LogLevel "INFO" -Log "New self-signed certificate created successfully."
} catch {
    WriteLog -LogFile $LogFile -LogLevel "ERROR" -Log "Failed to execute self-signed certificate configuration: $_"
    exit 1
}

# Execute CyberArk Scheduled Tasks service commands
try {
    & sc.exe config "CyberArk Scheduled Tasks" start=auto
    WriteLog -LogFile $LogFile -LogLevel "INFO" -Log "CyberArk Scheduled Tasks service configuration completed successfully"
} catch {
    WriteLog -LogFile $LogFile -LogLevel "ERROR" -Log "Failed to execute CyberArk Scheduled Tasks service configuration: $_"
    exit 1
}

# Execute configHostname commands
try {
    Rename-Computer -NewName $ComponentHostname -Force
    WriteLog -LogFile $LogFile -LogLevel "INFO" -Log "Hostname configuration completed successfully"
} catch {
    WriteLog -LogFile $LogFile -LogLevel "ERROR" -Log "Failed to configure hostname: $_"
    exit 1
}

# Configure a completion signal scheduled task
$ResourceName = "PVWAMachine"
$scriptBlock = @"
    # Configure logging
    . "$PSScriptRoot\Common.ps1"
    # Signal completion to CloudFormation
    if ("$StackName" -ne "") {
        `$cfn_signal_output = cfn-signal.exe --stack $StackName --success true --resource $ResourceName --region $Region 2>&1
        if (`$LastExitCode -ne 0) {
            WriteLog -LogFile $LogFile -LogLevel "ERROR" -Log "Failed to signal CloudFormation: `$cfn_signal_output"
            Unregister-ScheduledTask -TaskName "SignalSuccess" -Confirm:`$false
            exit 1
        }
        WriteLog -LogFile $LogFile -LogLevel "INFO" -Log "Signaled CloudFormation completion successfully"
    }
    WriteLog -LogFile $LogFile -LogLevel "INFO" -Log "$ResourceName deployment process completed successfully"
    Unregister-ScheduledTask -TaskName "SignalSuccess" -Confirm:`$false
"@
# Convert script block to a Base64 encoded string to pass it to the scheduled task
$encodedCommand = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($scriptBlock))
# Creating the scheduled task
$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-EncodedCommand $encodedCommand"
$trigger = New-ScheduledTaskTrigger -AtStartup
Register-ScheduledTask `
    -Action $action `
    -Trigger $trigger `
    -User "NT AUTHORITY\SYSTEM" `
    -RunLevel "Highest" `
    -TaskName "SignalSuccess" `
    -Description "Signal completion after reboot"

# Reboot to apply hostname change
try {
    WriteLog -LogFile $LogFile -LogLevel "INFO" -Log "Host will now be restarted to apply hostname change"
    Restart-Computer -Force
} catch {
    WriteLog -LogFile $LogFile -LogLevel "ERROR" -Log "Failed to restart computer: $_"
    exit 1
}

# SIG # Begin signature block
# MIIv1gYJKoZIhvcNAQcCoIIvxzCCL8MCAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCDKFiVsdtFzuTi3
# j3/hcDqLssCU+KHWxUqDJJmiGS3+J6CCDhUwggawMIIEmKADAgECAhAIrUCyYNKc
# TJ9ezam9k67ZMA0GCSqGSIb3DQEBDAUAMGIxCzAJBgNVBAYTAlVTMRUwEwYDVQQK
# EwxEaWdpQ2VydCBJbmMxGTAXBgNVBAsTEHd3dy5kaWdpY2VydC5jb20xITAfBgNV
# BAMTGERpZ2lDZXJ0IFRydXN0ZWQgUm9vdCBHNDAeFw0yMTA0MjkwMDAwMDBaFw0z
# NjA0MjgyMzU5NTlaMGkxCzAJBgNVBAYTAlVTMRcwFQYDVQQKEw5EaWdpQ2VydCwg
# SW5jLjFBMD8GA1UEAxM4RGlnaUNlcnQgVHJ1c3RlZCBHNCBDb2RlIFNpZ25pbmcg
# UlNBNDA5NiBTSEEzODQgMjAyMSBDQTEwggIiMA0GCSqGSIb3DQEBAQUAA4ICDwAw
# ggIKAoICAQDVtC9C0CiteLdd1TlZG7GIQvUzjOs9gZdwxbvEhSYwn6SOaNhc9es0
# JAfhS0/TeEP0F9ce2vnS1WcaUk8OoVf8iJnBkcyBAz5NcCRks43iCH00fUyAVxJr
# Q5qZ8sU7H/Lvy0daE6ZMswEgJfMQ04uy+wjwiuCdCcBlp/qYgEk1hz1RGeiQIXhF
# LqGfLOEYwhrMxe6TSXBCMo/7xuoc82VokaJNTIIRSFJo3hC9FFdd6BgTZcV/sk+F
# LEikVoQ11vkunKoAFdE3/hoGlMJ8yOobMubKwvSnowMOdKWvObarYBLj6Na59zHh
# 3K3kGKDYwSNHR7OhD26jq22YBoMbt2pnLdK9RBqSEIGPsDsJ18ebMlrC/2pgVItJ
# wZPt4bRc4G/rJvmM1bL5OBDm6s6R9b7T+2+TYTRcvJNFKIM2KmYoX7BzzosmJQay
# g9Rc9hUZTO1i4F4z8ujo7AqnsAMrkbI2eb73rQgedaZlzLvjSFDzd5Ea/ttQokbI
# YViY9XwCFjyDKK05huzUtw1T0PhH5nUwjewwk3YUpltLXXRhTT8SkXbev1jLchAp
# QfDVxW0mdmgRQRNYmtwmKwH0iU1Z23jPgUo+QEdfyYFQc4UQIyFZYIpkVMHMIRro
# OBl8ZhzNeDhFMJlP/2NPTLuqDQhTQXxYPUez+rbsjDIJAsxsPAxWEQIDAQABo4IB
# WTCCAVUwEgYDVR0TAQH/BAgwBgEB/wIBADAdBgNVHQ4EFgQUaDfg67Y7+F8Rhvv+
# YXsIiGX0TkIwHwYDVR0jBBgwFoAU7NfjgtJxXWRM3y5nP+e6mK4cD08wDgYDVR0P
# AQH/BAQDAgGGMBMGA1UdJQQMMAoGCCsGAQUFBwMDMHcGCCsGAQUFBwEBBGswaTAk
# BggrBgEFBQcwAYYYaHR0cDovL29jc3AuZGlnaWNlcnQuY29tMEEGCCsGAQUFBzAC
# hjVodHRwOi8vY2FjZXJ0cy5kaWdpY2VydC5jb20vRGlnaUNlcnRUcnVzdGVkUm9v
# dEc0LmNydDBDBgNVHR8EPDA6MDigNqA0hjJodHRwOi8vY3JsMy5kaWdpY2VydC5j
# b20vRGlnaUNlcnRUcnVzdGVkUm9vdEc0LmNybDAcBgNVHSAEFTATMAcGBWeBDAED
# MAgGBmeBDAEEATANBgkqhkiG9w0BAQwFAAOCAgEAOiNEPY0Idu6PvDqZ01bgAhql
# +Eg08yy25nRm95RysQDKr2wwJxMSnpBEn0v9nqN8JtU3vDpdSG2V1T9J9Ce7FoFF
# UP2cvbaF4HZ+N3HLIvdaqpDP9ZNq4+sg0dVQeYiaiorBtr2hSBh+3NiAGhEZGM1h
# mYFW9snjdufE5BtfQ/g+lP92OT2e1JnPSt0o618moZVYSNUa/tcnP/2Q0XaG3Ryw
# YFzzDaju4ImhvTnhOE7abrs2nfvlIVNaw8rpavGiPttDuDPITzgUkpn13c5Ubdld
# AhQfQDN8A+KVssIhdXNSy0bYxDQcoqVLjc1vdjcshT8azibpGL6QB7BDf5WIIIJw
# 8MzK7/0pNVwfiThV9zeKiwmhywvpMRr/LhlcOXHhvpynCgbWJme3kuZOX956rEnP
# LqR0kq3bPKSchh/jwVYbKyP/j7XqiHtwa+aguv06P0WmxOgWkVKLQcBIhEuWTatE
# QOON8BUozu3xGFYHKi8QxAwIZDwzj64ojDzLj4gLDb879M4ee47vtevLt/B3E+bn
# KD+sEq6lLyJsQfmCXBVmzGwOysWGw/YmMwwHS6DTBwJqakAwSEs0qFEgu60bhQji
# WQ1tygVQK+pKHJ6l/aCnHwZ05/LWUpD9r4VIIflXO7ScA+2GRfS0YW6/aOImYIbq
# yK+p/pQd52MbOoZWeE4wggddMIIFRaADAgECAhAIXCuJa6PqvCFZ7vwNLiEIMA0G
# CSqGSIb3DQEBCwUAMGkxCzAJBgNVBAYTAlVTMRcwFQYDVQQKEw5EaWdpQ2VydCwg
# SW5jLjFBMD8GA1UEAxM4RGlnaUNlcnQgVHJ1c3RlZCBHNCBDb2RlIFNpZ25pbmcg
# UlNBNDA5NiBTSEEzODQgMjAyMSBDQTEwHhcNMjYwNTIwMDAwMDAwWhcNMjcwNTE5
# MjM1OTU5WjBlMQswCQYDVQQGEwJJTDEUMBIGA1UEBxMLUGV0YWggVGlrdmExHzAd
# BgNVBAoTFkN5YmVyQXJrIFNvZnR3YXJlIEx0ZC4xHzAdBgNVBAMTFkN5YmVyQXJr
# IFNvZnR3YXJlIEx0ZC4wggIiMA0GCSqGSIb3DQEBAQUAA4ICDwAwggIKAoICAQCX
# PEicac3uZNpTT6ePy++u8YAd0By9j06LLj5i7XFOf3pCh9F2ch22fowLFaDu86aH
# /KDe7zKLmj1sm1vbuADTJ4W2QaQHt3d+kZqNhg9PzioKCDOCmxv3PZ0FSIXO00FT
# 1lPO8CZBr3XgjRY1fCRjngEFehUjpLFIxiMyOvRsOkDRO9vPFXOWYvmUVx10iAMg
# ok+q01Bzx8WV6WPBSaVp1IZabCZChjmIovpKAw8c1ub+csg1DyTtL8KGpf0lf3Jd
# yTYJXLuemLs5R+/aQ1Owz/gyk6HGnZhbdoYwzUYbHlcoCaZpSWjo4uuGtO87u7fr
# u2gWbi9wVcR8x2cyLyx4/0tgZZLGFjy4ogabKjgJ2FfgjkVTc4/kmhsxDblrh9tZ
# qmWCiqbVof8Mu9yCmtBVywXKS79n8m6GeudlUmBB7ty55ONxeA7yYdDYciiCnP1N
# B5EVp79LQHKe5VXmXZounS5ei83GWvZsTFRi+wMfVZzdvMtxAk7d4y1+VgmwN6le
# HOmvOge9iZXdhHNWqKPCyd4A9bnhY+h1W5eabddqcOGfMT5YktZ599xYnrpD+Kfd
# 57LXThsk4dhpcD2hJ3Ty6cPPSW9OlmpqmVP2HlF3IUnCiJARe8xK2Z8jA3joaAPE
# MOHf8nVOsIJkVc4fDBCSCiTj6KdsVnOEEzbAq2/jQwIDAQABo4ICAzCCAf8wHwYD
# VR0jBBgwFoAUaDfg67Y7+F8Rhvv+YXsIiGX0TkIwHQYDVR0OBBYEFAZmqvDmL7Wh
# O//xrI4u0KXAZm7GMD4GA1UdIAQ3MDUwMwYGZ4EMAQQBMCkwJwYIKwYBBQUHAgEW
# G2h0dHA6Ly93d3cuZGlnaWNlcnQuY29tL0NQUzAOBgNVHQ8BAf8EBAMCB4AwEwYD
# VR0lBAwwCgYIKwYBBQUHAwMwgbUGA1UdHwSBrTCBqjBToFGgT4ZNaHR0cDovL2Ny
# bDMuZGlnaWNlcnQuY29tL0RpZ2lDZXJ0VHJ1c3RlZEc0Q29kZVNpZ25pbmdSU0E0
# MDk2U0hBMzg0MjAyMUNBMS5jcmwwU6BRoE+GTWh0dHA6Ly9jcmw0LmRpZ2ljZXJ0
# LmNvbS9EaWdpQ2VydFRydXN0ZWRHNENvZGVTaWduaW5nUlNBNDA5NlNIQTM4NDIw
# MjFDQTEuY3JsMIGUBggrBgEFBQcBAQSBhzCBhDAkBggrBgEFBQcwAYYYaHR0cDov
# L29jc3AuZGlnaWNlcnQuY29tMFwGCCsGAQUFBzAChlBodHRwOi8vY2FjZXJ0cy5k
# aWdpY2VydC5jb20vRGlnaUNlcnRUcnVzdGVkRzRDb2RlU2lnbmluZ1JTQTQwOTZT
# SEEzODQyMDIxQ0ExLmNydDAJBgNVHRMEAjAAMA0GCSqGSIb3DQEBCwUAA4ICAQAY
# YHL5R9wNEBAbRVqhT83kd6zb9bZzCQ51dINGkoAFzjRMZkw3Ta/g47gSxLblkilJ
# EOMSQIIc9V9c+/eH553JJ6prDmwoTkiHwLKNsEaXXk8vLFrq2CkyClviSK0Zij8Y
# 6AJZfCv9Bfm9KyMHQ040sAq1+OiHWLq0scJo74okZ1iTw9RlobcLiMrhSvgUN58K
# R/Z9V4ukbR6gQU4gXQREoH7404F/V7eQiZMGzDB8jCGZY9oUCPMi0i5P2u/cVcB5
# USIfXQCyChov7taRaNDG99REessGLCL4HmjIKOywhNjERZgz3JA5ROQYOPpkg1zc
# j7XnOmg86mRCdWh8zpakDTPjdWu5YvFzU7DSW7lipkv1mh/unWFq+bwS4MRST6gN
# haq35Z5IYXDFLZunbQSqM8gF9OXt2SfvxIPsOov+D/2vCQ7Xkv2NXU4iGROKGlO9
# V1SwCqSTk9EuARjw2QDa6TdScXe5nPyN0Ax0cjJ1+jwVT4cXts0Rnu2DmgbFQ8/K
# otNskaHAQN7/8cs314DEDipp80wEGoXKBQW1COBZoKPt5CTKgCEgnlrhz0/JCF5Z
# rd3Prc+oOnEUXAAL1k7tMZt6P63vz6vrrlxbL5qL5BpB02iEt4JofQxk6VR//22a
# /PmPS9DUCFzR16g04gut8GTu/iJMSSngWIIxWU409DGCIRcwgiETAgEBMH0waTEL
# MAkGA1UEBhMCVVMxFzAVBgNVBAoTDkRpZ2lDZXJ0LCBJbmMuMUEwPwYDVQQDEzhE
# aWdpQ2VydCBUcnVzdGVkIEc0IENvZGUgU2lnbmluZyBSU0E0MDk2IFNIQTM4NCAy
# MDIxIENBMQIQCFwriWuj6rwhWe78DS4hCDANBglghkgBZQMEAgEFAKB8MBAGCisG
# AQQBgjcCAQwxAjAAMBkGCSqGSIb3DQEJAzEMBgorBgEEAYI3AgEEMBwGCisGAQQB
# gjcCAQsxDjAMBgorBgEEAYI3AgEVMC8GCSqGSIb3DQEJBDEiBCAkuZlqgP5WO+/6
# E0zR9gX/vOoxW7DIwhxcnipMPAixfDANBgkqhkiG9w0BAQEFAASCAgBV0a6scGWY
# dVusX6/xHAJL948b3YYI5quhImL3UTzkloX7AM5Hj4Rpci37Ncw67n9qtfIJJRzA
# 1jqYjW3BeKpzXOI/BHBOw6VPC9iAj01WIFqTWCGznGhEA33gLD1M5GgbvDQNEkdg
# TEV+v/5/ALd6yyoKS6cKs9wL1Dc5UJdTibRJ4ruNuyd438MS0NlYn+GKtTLVZOj0
# MxJUOWR4hP2BK9XNYlXZuLV6i3rxb5P0cehWP119ruk4AwWL5cAZk/hOHzOujaF/
# cndwx8oulmwliPozn9z0tLITXXF5vHc3rYIpgSUsaoGW/T2c+GpVovHQxXxZjsjX
# 21zCcJ2wkYPyQfN3j0Jtdq6phhR4YeKyoPopZ0clCaoIUBFZ5+VPDo+GuNFBz8ZZ
# 3dclknX/PIe2FrbgCkQqvVlQodOAA/9gB1gaiwo2qmM4lei5Tj0WBqY4GCR/1nqO
# ViW1lKPB+2cI6q5D0jsmES3UuajZGTyoylolXa8E/yoF2EbO1Xtj92PdFTSBNgdu
# WHQuYtXnOpxGVdWoiBNGO6PRvI51MkujQwxG20fkazvDvMhKRYhIxinQaQm88hio
# igOj8B9dJ5V3LZeHW9IPglggGjL1mo0aMumNGoL6/XVM9G059AQ8l/7GlJqRmWrF
# isDHXYMy+W8rXJNf80CSblGlutu2YaM5X6GCHe0wgh3pBgorBgEEAYI3AwMBMYId
# 2TCCHdUGCSqGSIb3DQEHAqCCHcYwgh3CAgEDMQ0wCwYJYIZIAWUDBAICMIHkBgsq
# hkiG9w0BCRABBKCB1ASB0TCBzgIBAQYLKwYBBAGgMgIDAgIwMTANBglghkgBZQME
# AgEFAAQgiI2AazgBwbnmP6QkMdxLE4rlUrfYHm4V0egipRtQ4boCFGrqSD2ZLkBo
# 7w30erVGOQZYG56YGA8yMDI2MTEyNTE1MDUwOVowAwIBAaBdpFswWTELMAkGA1UE
# BhMCQkUxGTAXBgNVBAoTEEdsb2JhbFNpZ24gbnYtc2ExLzAtBgNVBAMTJkdsb2Jh
# bHNpZ24gUjQ1IFRTQSBmb3IgQ29kZVNpZ24gMjAyNjEwoIIZYDCCBoowggRyoAMC
# AQICEQCG3WZYVapKdTc/RsEbxjZ6MA0GCSqGSIb3DQEBDAUAMF4xCzAJBgNVBAYT
# AkJFMRkwFwYDVQQKExBHbG9iYWxTaWduIG52LXNhMTQwMgYDVQQDEytHbG9iYWxT
# aWduIE9mZmxpbmUgUjQ1IFRpbWVzdGFtcGluZyBDQSAyMDI1MB4XDTI2MTAyMjA5
# MjcyOFoXDTM4MDExNzAwMDAwMFowWTELMAkGA1UEBhMCQkUxGTAXBgNVBAoTEEds
# b2JhbFNpZ24gbnYtc2ExLzAtBgNVBAMTJkdsb2JhbHNpZ24gUjQ1IFRTQSBmb3Ig
# Q29kZVNpZ24gMjAyNjEwMIIBojANBgkqhkiG9w0BAQEFAAOCAY8AMIIBigKCAYEA
# nzxR4hEuuWeayFGzH7ZDmwRdjQ1VkhYFJXVeIAi9+DGsm1N4F9dR34F5jkzEn+7o
# +51f7Zg+VzjYPDPxlOf4m119VqMBXl1pj9CqIPLbKpXtSxKfFJvSP33LCEJx9C/R
# h5rOfff2gMem7nxvM+bJUHQaILt3cfIDOUg6zAWjaqBExixi9hoY51N4UrA075kD
# c1ZXRYqbCAZPD47Yan5IRbWBkHBfvUGt+RbHdwhM0yhcvl0Z+y+xhxwr00BK0Rzn
# ccOZuAAdq5dvq/W88S5Sh2vPBNW+T0q0yK8H5WOGl6oVooftWZ0T9lfN30BR9ZGw
# xo4YRGvNFVv9Ydhy4XF8lnxZUUJNPfwfMAvVGRMAkXoSS22gnwH9cvyqjktgKOnA
# 3zxORDcVyJuijUV0z4BtQldkwWxIX5JinrXbi2j4trRBv/ufqjHJ7nDQDiWEwUOA
# OpXHVVwEGymQ93GGtR9dd2m1HbBsGiiZvLS4Z610+Br1MDW2tzbn0KKJiH5p2/zX
# AgMBAAGjggHGMIIBwjAOBgNVHQ8BAf8EBAMCB4AwFgYDVR0lAQH/BAwwCgYIKwYB
# BQUHAwgwDAYDVR0TAQH/BAIwADAdBgNVHQ4EFgQUjKas7hRqwXIt8ksnBmrcLsJe
# R8YwHwYDVR0jBBgwFoAUdwI7ATEPHnR3w0jIwwdjVYilO6IwgaUGCCsGAQUFBwEB
# BIGYMIGVMEIGCCsGAQUFBzABhjZodHRwOi8vb2NzcC5nbG9iYWxzaWduLmNvbS9n
# c29mZmxpbmVyNDV0aW1lc3RhbXBjYTIwMjUwTwYIKwYBBQUHMAKGQ2h0dHA6Ly9z
# ZWN1cmUuZ2xvYmFsc2lnbi5jb20vY2FjZXJ0L2dzb2ZmbGluZXI0NXRpbWVzdGFt
# cGNhMjAyNS5jcnQwSgYDVR0fBEMwQTA/oD2gO4Y5aHR0cDovL2NybC5nbG9iYWxz
# aWduLmNvbS9nc29mZmxpbmVyNDV0aW1lc3RhbXBjYTIwMjUuY3JsMFYGA1UdIARP
# ME0wCAYGZ4EMAQQCMEEGCSsGAQQBoDIBHjA0MDIGCCsGAQUFBwIBFiZodHRwczov
# L3d3dy5nbG9iYWxzaWduLmNvbS9yZXBvc2l0b3J5LzANBgkqhkiG9w0BAQwFAAOC
# AgEAQ/txxdv/du0QHu0mMnFYNTaerOzX+hhGFSRNDgtuiIkvwbqg/oHToAISkfl8
# eNVnn4gUkIjC4t+Wq57hkauVAKPblCbcJO4hHfTb38c9bEwijNB3rhIIx9FiOsI7
# axrIRzQvJSqs/+6v6mUfB02aChl7zGkoB1F0kPvQGVEQP5yHywIQf2vfL9f8Nl4w
# lFY1AguaaM9HlI9qnjCsc/YeF2VtHB7t+Mjg3iymS68a+ne5p9tnKFbih1SuFJKx
# TinDaGfiVAKV2qO7gSEcNDBe/eenMkQnBz59ZI1VUNRU+KgyHPBFfdgv5ieKQHpD
# r+HKOkSxPQBOst7Y7xk8bhuoRDmxO+di5dwyzgtNlDeABDsXF7AI3C5jueF6V3cn
# eCNxDYaHt+4RVo26yAv89zjGwwStKV0e5M8P2JaHAocuL80f6lMBoIUQLaDnlXXx
# 0yvIZBjs5tbEzO8G/NdkstwX+JPhzMwYX376hcPKXtyGX43AIgsRWXejiZwgbaKV
# n73g5V/2zdl1kmLgvhhcwBGtIwN6QtVi2K8mdw9SwSfOrglS4Bl2hjw6CXAFkfUR
# g5OxhYj2oBV+dFGRVHHwXs9wNpCvK6XI1rYu1MQzNByklZbee7KocNB0NZFR53qk
# cw78+QZxJU/ub5sT3asYQfrHX3sNFAZnjox2vQUrqsseqgwwggagMIIEiKADAgEC
# AhEAg9qGN7efDIQMlHuEClJ4HzANBgkqhkiG9w0BAQwFADBTMQswCQYDVQQGEwJC
# RTEZMBcGA1UEChMQR2xvYmFsU2lnbiBudi1zYTEpMCcGA1UEAxMgR2xvYmFsU2ln
# biBUaW1lc3RhbXBpbmcgUm9vdCBSNDUwHhcNMjUwNzE2MDMwNTA0WhcNNDEwNzE2
# MDAwMDAwWjBeMQswCQYDVQQGEwJCRTEZMBcGA1UEChMQR2xvYmFsU2lnbiBudi1z
# YTE0MDIGA1UEAxMrR2xvYmFsU2lnbiBPZmZsaW5lIFI0NSBUaW1lc3RhbXBpbmcg
# Q0EgMjAyNTCCAiIwDQYJKoZIhvcNAQEBBQADggIPADCCAgoCggIBAKR3FvjtfYvi
# 3QKGRWM0vuV/lmL51qBalwH4q9Ycp4VE3R+EVtQ2/sjpq0Nu+Y5bEOm86Gd5zdAj
# J3GV+BNEIaaekL8du/n5aX83jEGnA+1XIllIhd0y4ru8E9mwQkhDVJ94XxjBuDyb
# 2BbzuaOAwNYjbx4RuKEs3LaHaCX2+HPBI1WoQsPzS4swd62vjVntoGQUmmSq2jMR
# beu+sqse0XEJ42xeEdDixqL7Gbdt71OvQOQXaD8XQPc7vazPqkwbDw1VCXsWMBFV
# NBmOwSeZlFlp4sgDx1tFr+AM5ObeyNF1CIwN/tjhpK9HVQV1QQ8hHhgVa2FxHYX1
# S8LoehwRiRXSKxGOSqBpaaE/uAQUHuFwh+bL9eVKPjO9lSlozwORMd53xSQuD+RV
# tUkeqJQkmiK7Z2c3Ps4JqUsog/hnBNrnUEUB2w4u+Hp14Gs5NPpLaR2dWfKE70mk
# iERKL10i2x9ygvLhSJF7nJe1zx+2RiK5hfXheM7qKORSFJ7L1etJC6hQ8z5PlGy5
# oGQ1Aj5RRQQXoWmjb4sRMpsfTjdil3r/jHyujmQoahm6zgtsL7wBR8ipU2W1R3aj
# YrtLuWtk9QvXUk0Z8tf4cS8HMS/QVj80C8IbIsl6lMzO7g9JQ/fj2DGsVGIKFUsa
# m+MbzwolaizWmyPlrYxM2H0ND/urQUxbAgMBAAGjggFiMIIBXjAOBgNVHQ8BAf8E
# BAMCAYYwEwYDVR0lBAwwCgYIKwYBBQUHAwgwEgYDVR0TAQH/BAgwBgEB/wIBADAd
# BgNVHQ4EFgQUdwI7ATEPHnR3w0jIwwdjVYilO6IwHwYDVR0jBBgwFoAURrIcd+F7
# FfClOaFw3tHELuptst4wgY4GCCsGAQUFBwEBBIGBMH8wNwYIKwYBBQUHMAGGK2h0
# dHA6Ly9vY3NwLmdsb2JhbHNpZ24uY29tL3RpbWVzdGFtcHJvb3RyNDUwRAYIKwYB
# BQUHMAKGOGh0dHA6Ly9zZWN1cmUuZ2xvYmFsc2lnbi5jb20vY2FjZXJ0L3RpbWVz
# dGFtcHJvb3RyNDUuY3J0MD8GA1UdHwQ4MDYwNKAyoDCGLmh0dHA6Ly9jcmwuZ2xv
# YmFsc2lnbi5jb20vdGltZXN0YW1wcm9vdHI0NS5jcmwwEQYDVR0gBAowCDAGBgRV
# HSAAMA0GCSqGSIb3DQEBDAUAA4ICAQAyo+5+0W7kZjGWWF6pTD0SaEel9Z//6rlx
# i1XzqRaEfWGtOS/eMNMsAY3pchhn/pwAfgmRUO4FDndmtm6X6VvF8OQKzPmIzxH/
# ALQuBOmK9dOVNWDY5U0hEaFiSnNYZEjeZuHabGLXhcpMxUFcF+dIWCh98melXLuh
# 2tBAOaH8y6Ytoyto20Qwl2xTS4uZjtcSkXQdgMwBdH+QtNG+B93ebAjgfJ407wMG
# kzBhDHk5C1jOGfWPt1DrTqaNULsV2w6V1ZC162htuYi9Vbb48RAMuOd+J1CDQfcI
# TkYnCSUky22unzitn/9UBlhHXsFixwMxPjeaB9EKDUQC6SeSYyH3iJ7zvrEHQYnZ
# z7iyifeR04+18jLyYRWY7WxyRpRFseFICnLjSiwy11gC38EAzdg3st5E33eMsOJ0
# HZNT3LSyytxeC9p5y7/eATJKWPkX5ed6DhDeMk77cAmD/lQ7ma5LXOzWnKE1cWZy
# hpL/GtWpHJHTsEGQvovAMtVcszAF/02+Pq93OuQe3KQLatzqFIo11CYL2cXIuk1+
# /LJi9k2MtrVp/vBuJK5178thC0dl2JyhDkuDFZq0grIzOZ8Uq4IRNdFQ10GxH2vd
# 5YYpHxaCLiDSs1gy6r7vGbnJsRLn8aR4zZ50VV1/2b+SkKvKbvzEKDs+gwu+J+fj
# uW0sL0+bIDCCBqMwggSLoAMCAQICEHhKqoFzZpyQCVTkIclH68AwDQYJKoZIhvcN
# AQEMBQAwTDEgMB4GA1UECxMXR2xvYmFsU2lnbiBSb290IENBIC0gUjYxEzARBgNV
# BAoTCkdsb2JhbFNpZ24xEzARBgNVBAMTCkdsb2JhbFNpZ24wHhcNMjAxMjA5MDAw
# MDAwWhcNMzQxMjEwMDAwMDAwWjBTMQswCQYDVQQGEwJCRTEZMBcGA1UEChMQR2xv
# YmFsU2lnbiBudi1zYTEpMCcGA1UEAxMgR2xvYmFsU2lnbiBUaW1lc3RhbXBpbmcg
# Um9vdCBSNDUwggIiMA0GCSqGSIb3DQEBAQUAA4ICDwAwggIKAoICAQC6dDPsJ9wS
# OCEbxdNhKNZavE/fi8yRhEMkV7xkIbw7HB89T4ytB7fzxdcC6REUgpqqtJRyO3EN
# Gu9oa4V5jq9m6liYDbrBfHnS/82zbzFF0AV0BAByaid+uDc/Oojtl4P1qzVND59Z
# O/Uv31nFfKUydmCWyO3u+AR+GVFyqL9EQXq8ex47AJu8uuCWv5D+jZvDcosAEvgg
# OmA498HMhYr7h3kuoSsg5sughZEjtsQoB1Qo3uwQMU+K8s0UHx7dVRzqKDFM+SFq
# qM3zlmf6AUGbzQ8LaH+73vFD6hflsNxwIrNpNll0a8bliSp85QuBXas/j7jRdnLz
# fKKp4pdBv8yMRf5hyfZsBwsABOgVI0+CKi3278P6ETZIodH9ejk6NF2jLA6bd1Ag
# NEDdsQMxrV/pYodzlgNh95Sw2VxsT+cUxeHxew0jnM1wjB1q3kotiyq720IUBQeq
# +xTcMdP2H2zLvmhmRHBNbRf5cesFc46RknXraFwe9kRhGCli3RdmiOwouklv2z53
# /rkxH3UcGKKmR73Y7kiFO/2z4g8/KpjGmvqCb7GlpYYdWjr6pGx0D3dSYWp/hyne
# OZuL7rNFYDAklxUSKoUwkyaslqYt6HBtC6kyrSybKAp2QvJVYVGYlN7t9sUXbzwV
# ELAOrbDexRb0ZdHML1pWCM+ZxPBVkcIseQIDAQABo4IBeDCCAXQwDgYDVR0PAQH/
# BAQDAgGGMBMGA1UdJQQMMAoGCCsGAQUFBwMIMA8GA1UdEwEB/wQFMAMBAf8wHQYD
# VR0OBBYEFEayHHfhexXwpTmhcN7RxC7qbbLeMB8GA1UdIwQYMBaAFK5sBaOTE+Ki
# 5+LXHNbH8H/IZ1OgMHsGCCsGAQUFBwEBBG8wbTAuBggrBgEFBQcwAYYiaHR0cDov
# L29jc3AyLmdsb2JhbHNpZ24uY29tL3Jvb3RyNjA7BggrBgEFBQcwAoYvaHR0cDov
# L3NlY3VyZS5nbG9iYWxzaWduLmNvbS9jYWNlcnQvcm9vdC1yNi5jcnQwNgYDVR0f
# BC8wLTAroCmgJ4YlaHR0cDovL2NybC5nbG9iYWxzaWduLmNvbS9yb290LXI2LmNy
# bDBHBgNVHSAEQDA+MDwGBFUdIAAwNDAyBggrBgEFBQcCARYmaHR0cHM6Ly93d3cu
# Z2xvYmFsc2lnbi5jb20vcmVwb3NpdG9yeS8wDQYJKoZIhvcNAQEMBQADggIBAItI
# ujZXPHLF2nX57zL1hr3cEijjiC5PNl8mmewPASEQlpI4xnBrbfOu1A69Je+Gf+KJ
# jZWlfilEA02qmKjxt9zqKWMh3O3NiArLEGlheSlCDCO86cXvUh4vMzfVT2Z6ZqlH
# VDOx3Rby2GRxozGU5W/2TUvihGzQySVnT8hL0M5LBdY9+31B+oqxwCHgfgiw2WQr
# +eryxwr0zy4MNGDubLuS8D/xe1ISaHdZgfUcLqQ6jDkDDe3lzK9mSHlj1Um4/0vS
# JU9ITpM7k3ewmkhstqAds3SeX70iBDt8Nw2FtcOau92cWgONtA2fTHY01YWtRXu1
# n7suibusyL+SY0jGP8oXqg28ABFfi+jjQ4SKQzTN/TvAonvbH7hnyIwV3j+mf8co
# 76Fvb7JBzwIi6wH4S8jSdm8l317aaGg9e0QEwkFuSTunmFYE7dEmKwSU2+TtZo49
# gJ2kpFV5UF7j+BofwBZvkBU8iqZIoQx7uirgsamHBUab7SVVPTdpmO1GmZiFRwoe
# Ytv9nOXBQ0KOvc9v9oyR/YLkn+yt45VVBfNJL2009/9n7plAu9OagEJA2iOJYB+D
# cZK16ebKCvndx2yyWEGcZo2bKm8fb1cEQ1yDXTtpnN45+oRNNfN7G22L8W8DwSlS
# 4pS/e1SL30B6C3ACdz8viAcCAHXSr8bWIjIZozvoMIIFgzCCA2ugAwIBAgIORea7
# A4Mzw4VlSOb/RVEwDQYJKoZIhvcNAQEMBQAwTDEgMB4GA1UECxMXR2xvYmFsU2ln
# biBSb290IENBIC0gUjYxEzARBgNVBAoTCkdsb2JhbFNpZ24xEzARBgNVBAMTCkds
# b2JhbFNpZ24wHhcNMTQxMjEwMDAwMDAwWhcNMzQxMjEwMDAwMDAwWjBMMSAwHgYD
# VQQLExdHbG9iYWxTaWduIFJvb3QgQ0EgLSBSNjETMBEGA1UEChMKR2xvYmFsU2ln
# bjETMBEGA1UEAxMKR2xvYmFsU2lnbjCCAiIwDQYJKoZIhvcNAQEBBQADggIPADCC
# AgoCggIBAJUH6HPKZvnsFMp7PPcNCPG0RQssgrRIxutbPK6DuEGSMxSkb3/pKszG
# sIhrxbaJ0cay/xTOURQh7ErdG1rG1ofuTToVBu1kZguSgMpE3nOUTvOniX9PeGMI
# yBJQbUJmL025eShNUhqKGoC3GYEOfsSKvGRMIRxDaNc9PIrFsmbVkJq3MQbFvuJt
# MgamHvm566qjuL++gmNQ0PAYid/kD3n16qIfKtJwLnvnvJO7bVPiSHyMEAc4/2ay
# d2F+4OqMPKq0pPbzlUoSB239jLKJz9CgYXfIWHSw1CM69106yqLbnQneXUQtkPGB
# zVeS+n68UARjNN9rkxi+azayOeSsJDa38O+2HBNXk7besvjihbdzorg1qkXy4J02
# oW9UivFyVm4uiMVRQkQVlO6jxTiWm05OWgtH8wY2SXcwvHE35absIQh1/OZhFj93
# 1dmRl4QKbNQCTXTAFO39OfuD8l4UoQSwC+n+7o/hbguyCLNhZglqsQY6ZZZZwPA1
# /cnaKI0aEYdwgQqomnUdnjqGBQCe24DWJfncBZ4nWUx2OVvq+aWh2IMP0f/fMBH5
# hc8zSPXKbWQULHpYT9NLCEnFlWQaYw55PfWzjMpYrZxCRXluDocZXFSxZba/jJvc
# E+kNb7gu3GduyYsRtYQUigAZcIN5kZeR1BonvzceMgfYFGM8KEyvAgMBAAGjYzBh
# MA4GA1UdDwEB/wQEAwIBBjAPBgNVHRMBAf8EBTADAQH/MB0GA1UdDgQWBBSubAWj
# kxPioufi1xzWx/B/yGdToDAfBgNVHSMEGDAWgBSubAWjkxPioufi1xzWx/B/yGdT
# oDANBgkqhkiG9w0BAQwFAAOCAgEAgyXt6NH9lVLNnsAEoJFp5lzQhN7craJP6Ed4
# 1mWYqVuoPId8AorRbrcWc+ZfwFSY1XS+wc3iEZGtIxg93eFyRJa0lV7Ae46ZeBZD
# E1ZXs6KzO7V33EByrKPrmzU+sQghoefEQzd5Mr6155wsTLxDKZmOMNOsIeDjHfrY
# BzN2VAAiKrlNIC5waNrlU/yDXNOd8v9EDERm8tLjvUYAGm0CuiVdjaExUd1URhxN
# 25mW7xocBFymFe944Hn+Xds+qkxV/ZoVqW/hpvvfcDDpw+5CRu3CkwWJ+n1jez/Q
# cYF8AOiYrg54NMMl+68KnyBr3TsTjxKM4kEaSHpzoHdpx7Zcf4LIHv5YGygrqGyt
# Xm3ABdJ7t+uA/iU3/gKbaKxCXcPu9czc8FB10jZpnOZ7BN9uBmm23goJSFmH63sU
# YHpkqmlD75HHTOwY3WzvUy2MmeFe8nI+z1TIvWfspA9MRf/TuTAjB0yPEL+GltmZ
# WrSZVxykzLsViVO6LAUP5MSeGbEYNNVMnbrt9x+vJJUEeKgDu+6B5dpffItKoZB0
# JaezPkvILFa9x8jvOOJckvB595yEunQtYQEgfn7R8k8HWV+LLUNS60YMlOH1Zkd5
# d9VUWx+tJDfLRVpOoERIyNiwmcUVhAn21klJwGW45hpxbqCo8YLoRT5s1gLXCmeD
# BVrJpBAxggNhMIIDXQIBATBzMF4xCzAJBgNVBAYTAkJFMRkwFwYDVQQKExBHbG9i
# YWxTaWduIG52LXNhMTQwMgYDVQQDEytHbG9iYWxTaWduIE9mZmxpbmUgUjQ1IFRp
# bWVzdGFtcGluZyBDQSAyMDI1AhEAht1mWFWqSnU3P0bBG8Y2ejALBglghkgBZQME
# AgKgggFBMBoGCSqGSIb3DQEJAzENBgsqhkiG9w0BCRABBDArBgkqhkiG9w0BCTQx
# HjAcMAsGCWCGSAFlAwQCAqENBgkqhkiG9w0BAQwFADA/BgkqhkiG9w0BCQQxMgQw
# Pcf/UN8kM30jwIcopbbMDmrxjAyhfr9fPXJ62aIZwoaA5zX4nGuvRoTdxC/hQ3O6
# MIG0BgsqhkiG9w0BCRACLzGBpDCBoTCBnjCBmwQgoIQx7+3PL/KLMLy/o1FV2EQ1
# 4zBuNDI9Fo1gqvPDQhQwdzBipGAwXjELMAkGA1UEBhMCQkUxGTAXBgNVBAoTEEds
# b2JhbFNpZ24gbnYtc2ExNDAyBgNVBAMTK0dsb2JhbFNpZ24gT2ZmbGluZSBSNDUg
# VGltZXN0YW1waW5nIENBIDIwMjUCEQCG3WZYVapKdTc/RsEbxjZ6MA0GCSqGSIb3
# DQEBDAUABIIBgFVSHrYmy6gRrJiKw+LyP/JGs15A/zhymk9A6rHcKLzY0T3QOEwP
# jGG1466AXh1i4ULQ88PX5ENLSQYo/xhvfmuIgRb2p877kNIXdLBxpX8pSnBkkJgT
# /brbZi8u6wly6MfViC7vU8vs1NiiBNlIwI5ZHDLIyki/NTmXaPBKpX5x3mTupdhx
# hwwvVRKrm9A7aKYMsx/hq/gPpdz0J+GyyS2E+TXKxcs/wfnd789tWS+tBp7X6WcD
# yDW35VImmxu3C+0XWQTJSS12SLDS9HzCJY23LHSZNWMpPXQIwZ0HOVe2nffL3Xub
# y1Sc2zRTl4hWCGUVwq9odguI+Wo1xuH48KWMvYFFam3QQSWu/s97am/A2zGkthq7
# o12j7c1LvYsODtCOvkuDZZCeO5NJJO7b4ykuL8ygvDP4k/1NBrz19McwrO+cHv3f
# qrhftsiRA8ilQznS/M2KnGYy5su6YrHbo5Utvo482cfYLDklbshsFWWpx8m+ZnQ/
# P08p88mg0fOpYQ==
# SIG # End signature block
