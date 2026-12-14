# 開 Windows Terminal「命令提示字元」分頁時自動檢查並更新 Claude Code。
# 由 settings.json 的 cmd profile commandline 以 cmd /k 呼叫：
#   %SystemRoot%\System32\cmd.exe /k powershell -NoProfile -ExecutionPolicy Bypass -File "%USERPROFILE%\workspace\wt-settings\bin\claude-update-check.ps1"
# 設計原則：任何失敗（沒網路、沒裝 claude、逾時）都只印一行警告並 exit 0，
# 讓 cmd /k 一定能回到提示字元，不會把分頁卡住。
# 停用：setx CLAUDE_UPDATE_CHECK 0
# 注意：本檔必須存成 UTF-8 with BOM，否則 Windows PowerShell 5.1 會用 cp950 讀，中文訊息變亂碼。
param(
    [int]$TimeoutSec = 90,
    # 分割窗格（Alt+Shift+D 複製 profile）會重跑本腳本；短時間內不重複連網檢查
    [int]$MinIntervalMinutes = 10
)
$ErrorActionPreference = 'Continue'
$tag = '[claude-update-check]'

if ($env:CLAUDE_UPDATE_CHECK -eq '0') { exit 0 }

$claude = Get-Command claude -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if ($null -eq $claude) {
    Write-Host "$tag 找不到 claude 指令，略過更新檢查" -ForegroundColor Yellow
    exit 0
}

try {
    & $claude.Source --version
} catch {
    Write-Host "$tag claude --version 失敗：$($_.Exception.Message)" -ForegroundColor Yellow
    exit 0
}

$stamp = Join-Path $env:LOCALAPPDATA 'claude-update-check.stamp'
if (Test-Path $stamp) {
    $age = (Get-Date) - (Get-Item $stamp).LastWriteTime
    if ($age.TotalMinutes -lt $MinIntervalMinutes) {
        Write-Host "$tag $([int]$age.TotalMinutes) 分鐘前已檢查過更新，略過" -ForegroundColor DarkGray
        exit 0
    }
}

try {
    $proc = Start-Process -FilePath $claude.Source -ArgumentList 'update' -NoNewWindow -PassThru
    $null = $proc.Handle  # 先取 Handle，否則 Windows PowerShell 5.1 拿不到 ExitCode
    if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
        $proc.Kill()
        Write-Host "$tag claude update 超過 $TimeoutSec 秒未完成，已中止（可能沒網路）" -ForegroundColor Yellow
    } elseif ($proc.ExitCode -ne 0) {
        Write-Host "$tag claude update 結束碼 $($proc.ExitCode)，略過" -ForegroundColor Yellow
    } else {
        Set-Content -Path $stamp -Value (Get-Date -Format o) -ErrorAction SilentlyContinue
    }
} catch {
    Write-Host "$tag claude update 失敗：$($_.Exception.Message)" -ForegroundColor Yellow
}
exit 0
