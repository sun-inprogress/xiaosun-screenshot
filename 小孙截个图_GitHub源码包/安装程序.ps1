param([string]$TestRoot = '')
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
$title = '小孙截个图安装程序'
$payload = Join-Path $PSScriptRoot '程序文件'
$testing = -not [String]::IsNullOrWhiteSpace($TestRoot)
$destination = if ($testing) { Join-Path $TestRoot 'XiaoSunScreenshot' } else { Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'XiaoSunScreenshot' }
try {
    if (-not [Environment]::Is64BitOperatingSystem) { throw '此安装包需要 64 位 Windows。' }
    if (-not (Test-Path -LiteralPath (Join-Path $payload 'Runtime\python.exe')) -or -not (Test-Path -LiteralPath (Join-Path $payload 'ScreenshotTool.ps1'))) { throw '安装文件不完整，请先完整解压安装包。' }
    $prompt = '将安装小孙截个图到当前用户目录，并创建桌面与开始菜单快捷方式。安装时会询问是否开机启动。安装文件较大，请耐心等待。'
    if (-not $testing -and [Windows.Forms.MessageBox]::Show($prompt, $title, 'OKCancel', 'Information') -ne 'OK') { return }
    if (-not $testing -and (Test-Path -LiteralPath $destination)) {
        if ([Windows.Forms.MessageBox]::Show('发现已有安装目录，是否覆盖同名程序文件并继续？截图文件不会删除。', $title, 'YesNo', 'Question') -ne 'Yes') { return }
    }
    New-Item -ItemType Directory -Path $destination -Force | Out-Null
    Copy-Item -Path (Join-Path $payload '*') -Destination $destination -Recurse -Force
    $launcher = Join-Path $destination '启动小孙截个图.vbs'
    $wscript = Join-Path $env:SystemRoot 'System32\wscript.exe'
    $shell = New-Object -ComObject WScript.Shell
    function Save-Shortcut([string]$path) {
        $link = $shell.CreateShortcut($path)
        $link.TargetPath = $wscript
        $link.Arguments = '//B //Nologo "' + $launcher + '"'
        $link.WorkingDirectory = $destination
        $link.WindowStyle = 7
        $link.Description = '小孙截个图'
        $link.Save()
    }
    if ($testing) {
        Save-Shortcut (Join-Path $TestRoot 'test-shortcut.lnk')
        Write-Output 'Installation self-test completed.'
    } else {
        Save-Shortcut (Join-Path ([Environment]::GetFolderPath('DesktopDirectory')) '小孙截个图.lnk')
        Save-Shortcut (Join-Path ([Environment]::GetFolderPath('Programs')) '小孙截个图.lnk')
        $startupLink = Join-Path ([Environment]::GetFolderPath('Startup')) '小孙截个图.lnk'
        if ([Windows.Forms.MessageBox]::Show('是否在登录 Windows 时自动启动小孙截个图？', $title, 'YesNo', 'Question') -eq 'Yes') { Save-Shortcut $startupLink }
        [Windows.Forms.MessageBox]::Show('安装完成。请双击桌面上的“小孙截个图”启动；微信运行时通常使用 Ctrl+Alt+A 截图，未运行时通常使用 Alt+A。', $title, 'OK', 'Information') | Out-Null
    }
} catch {
    if ($testing) { throw }
    [Windows.Forms.MessageBox]::Show(('安装未完成：' + $_.Exception.Message), $title, 'OK', 'Error') | Out-Null
}
