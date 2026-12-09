# Copy to Staged-Reboot.settings.psd1 (same folder as Staged-Reboot.ps1)
# and fill in the real values. That file is LOCAL: it is in .gitignore and
# must never be committed (public repository).
@{
    DomainSuffix   = '.corp.example'    # AD DNS domain of the servers; leading dot optional; -DomainSuffix overrides it
    SiteServer     = 'sccm01'           # SCCM server with the SMS Provider (Update-ExpectedBuilds.ps1, Invoke-TestPlan.ps1 D1); -SiteServer overrides it
    # ExpectedBuildsPath = 'C:\Scripts\stage-reboot\expected_builds.csv'   # written by Update-ExpectedBuilds.ps1, read by Staged-Reboot.ps1; default: next to the scripts

    # -Debug: mail the debug bundle files at the end of the run (only when the
    # leak check is CLEAN). Leave these out if you do not use -Debug.
    MailSmtpServer = 'relay.corp.example'           # internal relay that accepts mail from this host
    MailFrom       = 'staged-reboot@corp.example'
    MailTo         = 'you@example.com'              # one address, or @('a@example.com', 'b@example.com')
    # MailPort     = 25
    # MailUseSsl   = $false
}
