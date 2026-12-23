# This repository has moved

Staged-Reboot now lives in [gab_scripts/Staged-Reboot](https://github.com/glasergabriel/gab_scripts/tree/main/Staged-Reboot), with its history. New versions are published only there.

To update a host, follow step A0 of [test-plan.txt](https://github.com/glasergabriel/gab_scripts/blob/main/Staged-Reboot/test-plan.txt): install into `C:\Scripts\gab_scripts`, copy over your wave CSVs, `expected_builds.csv`, `Staged-Reboot.settings.psd1` and `*.cred` files, then register the scheduled tasks again. `Update-FromGitHub.ps1` from this repository keeps downloading the old version.
