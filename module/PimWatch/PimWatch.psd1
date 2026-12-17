@{
    RootModule        = 'PimWatch.psm1'
    ModuleVersion     = '0.4.0'
    GUID              = '6d3f1c8e-2b7a-4f51-9a0e-5c4d2e7b9a13'
    Author            = 'Per-Arash Akbarpour'
    Description       = 'Just-in-time PIM status, alerts, bundles and audit log across Azure resources, Entra roles and PIM groups.'
    PowerShellVersion = '7.0'
    RequiredModules   = @('Az.Accounts')
    FunctionsToExport = @('Connect-Pim', 'Get-PimStatus', 'Show-Pim', 'Watch-Pim', 'Enable-PimRole', 'Disable-PimRole', 'Update-PimRole', 'Get-PimPrompt', 'Get-PimLog', 'Get-PimAppStatus', 'Invoke-PimAppAction', 'Start-PimWatchTray')
    AliasesToExport   = @('pim', 'pimw', 'pima', 'pimd', 'pimr')
    CmdletsToExport   = @()
    VariablesToExport = @()
}
