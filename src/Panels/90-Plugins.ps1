<#
    Whatever else runs on this machine, in its own words.

    The maintenance side contributes nothing to this panel but the frame. Each plugin's
    briefingPanel hook returns tiles, cards and a table, and they are rendered exactly as
    handed over. That is what keeps game-server knowledge out of the PC-health tool: the
    thing that knows what a player is, is the thing that reports on players.
#>

@{
    Id    = 'plugins'
    Title = 'Registered services'

    Build = {
        param($ctx)

        if ($ctx.NoPlugins) { return $null }

        $plugins = @(Get-MaintPlugin)
        if (-not $plugins.Count) { return $null }

        $tiles = New-Object System.Collections.Generic.List[object]
        $cards = New-Object System.Collections.Generic.List[object]
        $rows  = New-Object System.Collections.Generic.List[object]

        foreach ($r in (Invoke-MaintPluginHook -Name 'briefingPanel' -TimeoutSeconds 60)) {
            if (-not $r.Ok) {
                $cards.Add(@{
                    Severity = 'warning'
                    Title    = "$($r.Plugin) could not report"
                    Detail   = $r.Error
                })
                continue
            }
            if (-not $r.Value) { continue }

            foreach ($t in @(Get-ConfigValue $r.Value 'Tiles' @())) { $tiles.Add($t) }
            foreach ($c in @(Get-ConfigValue $r.Value 'Cards' @())) { $cards.Add($c) }
            foreach ($row in @(Get-ConfigValue $r.Value 'Rows'  @())) { $rows.Add($row) }
        }

        if (-not $tiles.Count -and -not $cards.Count -and -not $rows.Count) {
            return @{
                Status = 'ok'
                Note   = '{0} plugin(s) registered; none reported anything this morning.' -f $plugins.Count
                Tiles  = @(@{ Label = 'Registered'; Value = $plugins.Count })
            }
        }

        $table = $null
        if ($rows.Count) {
            # Column order comes from the first row the plugin supplied. The renderer
            # does not know or care what the columns mean.
            $first = $rows[0]
            $cols  = if ($first -is [hashtable] -or $first -is [System.Collections.Specialized.OrderedDictionary]) {
                @($first.Keys)
            } else {
                @($first.PSObject.Properties.Name)
            }
            $table = @{ Columns = $cols; Rows = $rows.ToArray() }
        }

        return @{
            Status = 'ok'
            Tiles  = $tiles.ToArray()
            Cards  = $cards.ToArray()
            Table  = $table
        }
    }
}
