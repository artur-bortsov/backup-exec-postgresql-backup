<#
.SYNOPSIS
    Notification Manager module for the PostgreSQL backup pipeline.

.DESCRIPTION
    Exposes Send-BackupNotification, a thin wrapper around Send-MailMessage that
    reads all SMTP settings from a configuration hashtable (derived from config.json).
    Sending can be globally disabled by setting Notification.Enabled to false.
#>


function Send-BackupNotification {
    <#
    .SYNOPSIS
        Sends an email notification about a backup event.

    .PARAMETER Subject
        The email subject line.

    .PARAMETER Body
        The plain-text message body.

    .PARAMETER NotificationConfig
        Hashtable with SMTP and addressing settings.
        Expected keys: Enabled, SMTPServer, SMTPPort, UseSSL, From, MailTo.

    .PARAMETER SmtpCredential
        Optional PSCredential for SMTP authentication.
        Pass $null for anonymous/relay senders.

    .EXAMPLE
        Send-BackupNotification -Subject "Backup failed" -Body "Error details..." `
            -NotificationConfig $cfg -SmtpCredential $cred
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory = $true)]
        [string]$Subject,

        [Parameter(Mandatory = $true)]
        [string]$Body,

        [Parameter(Mandatory = $true)]
        [hashtable]$NotificationConfig,

        [Parameter(Mandatory = $false)]
        [System.Management.Automation.PSCredential]$SmtpCredential = $null
    )

    if (-not $NotificationConfig.Enabled) {
        Write-Verbose "Notifications are disabled in configuration. Skipping email."
        return
    }

    $mailParams = @{
        SmtpServer  = $NotificationConfig.SMTPServer
        Port        = $NotificationConfig.SMTPPort
        From        = $NotificationConfig.From
        To          = $NotificationConfig.MailTo
        Subject     = $Subject
        Body        = $Body
        UseSsl      = $NotificationConfig.UseSSL
    }

    if ($SmtpCredential) {
        $mailParams.Credential = $SmtpCredential
    }

    try {
        Send-MailMessage @mailParams
        Write-Verbose "Notification sent: [$Subject]"
    }
    catch {
        # Notification failures are non-fatal; log a warning and continue
        Write-Warning "Failed to send email notification: $_"
    }
}


Export-ModuleMember -Function Send-BackupNotification
