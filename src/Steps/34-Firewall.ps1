<#
    Firewall profile state and volume encryption status.
#>

@{
    Key      = 'firewall'
    Title    = 'Firewall and encryption'
    DeepOnly = $false

    Action = {
        param($ctx)

        $rows = New-Object System.Collections.Generic.List[object]

        try {
            foreach ($p in (Get-NetFirewallProfile -ErrorAction Stop)) {
                $rows.Add([pscustomobject]@{
                    Profile  = $p.Name
                    Enabled  = $p.Enabled
                    Inbound  = $p.DefaultInboundAction
                    Outbound = $p.DefaultOutboundAction
                })

                if (-not $p.Enabled) {
                    # Deliberately says nothing about what this machine runs. If a
                    # listening service makes the exposure worse, the plugin that owns
                    # that service is the thing that knows so.
                    Add-MaintFinding -Title "Firewall profile '$($p.Name)' is disabled" `
                        -Detail 'With the profile off, every listening service on this machine is reachable from that network, not just the ports deliberately opened.' `
                        -Severity 'Critical' -Source 'firewall' `
                        -Command "Set-NetFirewallProfile -Name $($p.Name) -Enabled True"
                }
            }
        } catch {
            Write-MaintLog "  firewall state unreadable: $($_.Exception.Message)" 'WARN'
        }

        try {
            foreach ($v in (Get-BitLockerVolume -ErrorAction Stop)) {
                $rows.Add([pscustomobject]@{
                    Profile  = "BitLocker $($v.MountPoint)"
                    Enabled  = $v.ProtectionStatus
                    Inbound  = $v.VolumeStatus
                    Outbound = ''
                })
            }
        } catch { }

        Add-MaintSection -Title 'Firewall and encryption' `
            -Body $(if ($rows.Count) { $rows.ToArray() } else { 'No firewall or encryption information available.' })
    }
}
