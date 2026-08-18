<#
    Largest folders per volume.

    Container folders are expanded one level rather than reported whole. "Program Files -
    412 GB" tells you nothing you did not already know; the child that accounts for most
    of it is the answer. Which folders count as containers is configuration, not code, so
    a machine that keeps its games somewhere unusual can say so without a code change.
#>

@{
    Key      = 'storage'
    Title    = 'Storage report: largest folders'
    DeepOnly = $true

    Action = {
        param($ctx)

        $expand = @(Get-MaintSetting 'storage.expandFolders' @(
            'Program Files', 'Program Files (x86)', 'Users', 'ProgramData',
            'Steam', 'SteamLibrary', 'Games', 'Servers'
        ))
        $skip = @('$Recycle.Bin', 'System Volume Information', 'Config.Msi')
        $top  = [int](Get-MaintSetting 'storage.topFoldersPerVolume' 15)

        $rows = New-Object System.Collections.Generic.List[object]

        foreach ($vol in (Get-MaintVolume)) {
            if (-not $vol.DriveLetter) { continue }
            $root = "$($vol.DriveLetter):\"

            $candidates = New-Object System.Collections.Generic.List[object]
            $tops = Get-ChildItem -LiteralPath $root -Directory -Force -ErrorAction SilentlyContinue |
                    Where-Object { $_.Name -notin $skip }

            foreach ($dir in $tops) {
                if ($dir.Name -in $expand) {
                    foreach ($kid in (Get-ChildItem -LiteralPath $dir.FullName -Directory -Force -ErrorAction SilentlyContinue)) {
                        $candidates.Add([pscustomobject]@{ Path = $kid.FullName; Bytes = (Get-MaintDirSize $kid.FullName) })
                    }
                } else {
                    $candidates.Add([pscustomobject]@{ Path = $dir.FullName; Bytes = (Get-MaintDirSize $dir.FullName) })
                }
            }

            foreach ($c in ($candidates | Sort-Object Bytes -Descending | Select-Object -First $top)) {
                $rows.Add([pscustomobject]@{
                    Drive = "$($vol.DriveLetter):"
                    Size  = Format-MaintSize $c.Bytes
                    Path  = $c.Path
                })
            }
        }

        Add-MaintSection -Title 'Largest folders' -Body $rows.ToArray() `
            -Note 'Container folders are expanded one level so the answer is the specific thing using the space, not the folder you already knew was large.'
    }
}
