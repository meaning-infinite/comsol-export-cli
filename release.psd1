@{
    Files = @('run.bat','CPU-Check.bat','cli.ps1','update.bat','update-offline.bat','update.ps1','pack.ps1','release.psd1','README.md','AGENTS.md')
    Directories = @('driver','modules','recipes','docs','assets')
    Required = @('driver/Start-Cli.ps1','driver/CpuGroups.cs','driver/CpuPlacement.ps1','driver/SweepProgress.cs','driver/terminal-profile.json','driver/Invoke-BatchSolve.ps1','driver/ExportDriver.java','driver/ExportDriver.class','driver/ExportDriver$Handler.class',
        'driver/ExportDriver$Job.class','driver/ExportDriver$SolUse.class','driver/ExportDriver$CsvStream.class',
        'driver/ExportDriver$SliceSink.class','driver/ExportDriver$JobFailure.class',
        'modules/table.psd1','modules/spectrum.psd1','modules/bigtable.psd1','modules/image.psd1',
        'modules/integral.psd1','modules/slice2d.psd1','modules/modes.psd1','modules/solverlog.psd1','docs/API.md',
        'docs/COMSOL-API.md','recipes/README.md','recipes/99_求解器历史记录导出.psd1','recipes/01_波长域通用大表.psd1',
        'recipes/02_特征频率通用大表.psd1','recipes/03_波长域反向零阶端口.psd1','assets/banner.png','assets/screenshot.jpg','assets/progress-compact.png')
}
