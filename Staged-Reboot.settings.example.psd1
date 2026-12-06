# Copy to Staged-Reboot.settings.psd1 (same folder as Staged-Reboot.ps1)
# and put in the real AD DNS domain of the servers. That file is LOCAL:
# it is in .gitignore and must never be committed (public repository).
@{
    DomainSuffix = '.corp.example'    # leading dot optional; -DomainSuffix overrides it
}
