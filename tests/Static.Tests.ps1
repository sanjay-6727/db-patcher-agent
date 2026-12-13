Describe 'SQLGuard source' {
    It 'Parses all PowerShell files' {
        Get-ChildItem "$PSScriptRoot/.." -Recurse -Include *.ps1,*.psm1 | ForEach-Object {
            $tokens=$null;$errors=$null
            [System.Management.Automation.Language.Parser]::ParseFile($_.FullName,[ref]$tokens,[ref]$errors)|Out-Null
            $errors.Count | Should -Be 0
        }
    }
    It 'Ships with an expired maintenance window' {
        $c=Get-Content "$PSScriptRoot/../config.json" -Raw|ConvertFrom-Json
        [DateTime]::Parse($c.windowEndUtc).ToUniversalTime() | Should -BeLessThan ([DateTime]::UtcNow)
    }
}
