@{
    Files = @('run.bat','CPU-Check.bat','cli.ps1','update.bat','update-offline.bat','update.ps1','pack.ps1','release.psd1','README.md','AGENTS.md')
    Directories = @('driver','modules','recipes','docs','assets')
    # Only the original distributed contents are retired. User-edited files remain available.
    RetiredRecipes = @{
        '03_波长域反向零阶端口.psd1' = 'c95a512f427c29ae948d1fe6062441d73ceda0e3dde2554539ce59b15ce24989'
        '20261119_候选共振细扫_共振场图导出.psd1' = 'b26d8195ca31b94ec69bc5bc796a679c74e8964f25b17d8df76076303cefdafa'
        '示例-全导出.psd1' = '2c8bbbf71fed98fe6c86f7b5a2497307f4d20bb0a95216cb3625dd3dc434b17d'
        '示例-模块.psd1' = '401771f546640ba5823c66074eb191b203d549c429bca7a23eb39c355d2448b9'
    }
    Required = @('driver/Launch.bat','driver/Start-Cli.ps1','driver/ConsoleUi.cs','driver/TerminalWindow.cs','driver/TerminalTheme.cs','driver/ConsoleUi.ps1','driver/TerminalState.ps1','driver/TerminalUpdates.ps1','driver/Submission.ps1','driver/CpuGroups.cs','driver/CpuPlacement.ps1','driver/SweepProgress.cs','driver/terminal-profile.json','driver/Invoke-BatchSolve.ps1','driver/ExportDriver.java','driver/ExportDriver.class','driver/ExportDriver$Handler.class',
        'driver/TerminalLink.cs','driver/PairedWorkspace.cs','driver/Workspace.ps1','driver/DeviceHub.ps1','driver/SoftwareLog.cs',
        'driver/LinkAccess.cs','driver/LinkRoutes.cs','driver/AgentControl.ps1','driver/AgentMcp.ps1','driver/AgentPipe.cs',
        'driver/PerformanceLog.cs','driver/ExportDriver$Job.class','driver/ExportDriver$SolUse.class','driver/ExportDriver$CsvStream.class',
        'driver/ExportDriver$SliceSink.class','driver/ExportDriver$JobFailure.class','driver/ModelArchive.ps1',
        'modules/table.psd1','modules/spectrum.psd1','modules/bigtable.psd1','modules/image.psd1',
        'modules/integral.psd1','modules/slice2d.psd1','modules/modes.psd1','modules/solverlog.psd1','docs/API.md',
        'docs/COMSOL-API.md','recipes/README.md','recipes/99_求解器历史记录导出.psd1','recipes/01_波长域通用大表.psd1',
        'recipes/02_特征频率通用大表.psd1','recipes/80_20261119_候选共振细扫_共振场图导出.psd1',
        'recipes/example_模块.psd1','recipes/example_多模块全导出.psd1','assets/banner.png','assets/screenshot.jpg','assets/progress-compact.png',
        'assets/comsol-tui.ico','assets/terminal-devices.png','assets/terminal-create.png','assets/terminal-progress.png','assets/terminal-archive.png','assets/terminal-settings.png')
}
