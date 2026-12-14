---
description: 從 GitHub 拉最新 wt-settings 並套用到本機 Windows Terminal
argument-hint: "[--dry-run] [--force] [--regen-lnk]"
---

# /wt-sync

從 `chenghyang2001/wt-settings` GitHub repo 同步最新 Windows Terminal 設定到本機 LocalState。
適用於：(1) 新 PC 第一次設定 (2) 已有 repo 的日常更新。

## 參數解析（從 $ARGUMENTS 讀）

- `--dry-run`：只顯示會發生什麼（含合併時會補入哪些 WSL guid），不實際寫檔（傳給 apply.sh）
- `--force`：忽略本機 repo 工作樹的未 commit 改動，強制 git pull
- `--regen-lnk`：apply.sh 跑完後額外執行 regen-lnk.ps1

## 工作流程

### Step 1：檢查 repo 是否存在

```bash
test -d ~/workspace/wt-settings && echo "EXISTS" || echo "MISSING"
```

- **MISSING**：詢問使用者「要從 GitHub clone 嗎？(y/N)」
  - 同意：先試 `gh repo clone chenghyang2001/wt-settings ~/workspace/wt-settings`
    若 gh 失敗，fallback `git clone https://github.com/chenghyang2001/wt-settings.git ~/workspace/wt-settings`
  - 拒絕：結束
- **EXISTS**：進 Step 2

### Step 2：檢查 git 工作樹

```bash
cd ~/workspace/wt-settings && git status --porcelain
```

- 有輸出（有未 commit 改動）+ 無 `--force`：
  - 顯示變更檔案清單
  - 詢問：「[a] 暫存改動後 pull / [b] 強制覆蓋（--force）/ [c] 取消」
- 乾淨或 `--force`：執行 `git -C ~/workspace/wt-settings pull --ff-only`
  - 若 `pull --ff-only` 失敗（divergent history）：警告並要求使用者手動處理

### Step 3：跑 apply.sh

```bash
bash ~/workspace/wt-settings/apply.sh [--dry-run]
```

apply.sh 會自動：

- 偵測 WT stable / preview 路徑
- 備份舊 settings.json（保留最近 5 份，超過自動清理）
- 驗證來源 JSON 合法
- **合併本機 WSL profile**：以 repo 版 settings.json 為底，把本機有、repo 沒列出的 WSL profile 補進 `profiles.list`
  - 本機 LocalState settings.json 中 `source` 為 `Microsoft.WSL`／`Windows.Terminal.Wsl` 的項目原樣保留
  - `%LOCALAPPDATA%\Microsoft\Windows Terminal\Fragments\Microsoft.WSL\*.json` 的 profile guid，本機沒有就補成 `{"guid": ..., "hidden": false, "source": "Microsoft.WSL"}`
  - fragment 用 `updates`＋`hidden: true` 藏起來的舊 guid 不補
- 顯示 diff（和「合併後結果」比，不是和 repo 原檔比，所以本機 WSL 項目不會每次都被當成差異）
- 寫入 LocalState（同目錄暫存檔再 mv，避免 hot-reload 讀到寫一半的檔）
- 驗證部署結果 JSON 合法
- 檢查 CaskaydiaCove Nerd Font 是否已安裝
- 列出潛在的孤兒 profile（依賴外部 source 如 WSL/Azure）
- 安裝 /wt-sync slash command 到 `~/.claude/commands/`（首次安裝後續本機就能直接用）

### Step 4（可選）：重建 .lnk

若使用者傳了 `--regen-lnk`：

```bash
powershell -ExecutionPolicy Bypass -File ~/workspace/wt-settings/regen-lnk.ps1
```

### Step 4.5：驗證「開 WT 自動檢查 Claude Code 更新」

repo 的 `settings.json` 讓預設 cmd profile 以 `cmd /k` 呼叫 `bin/claude-update-check.ps1`
（`claude --version` → `claude update`，失敗或逾時 90 秒都不卡、照樣進提示字元）。套用後驗證：

```bash
powershell -NoProfile -ExecutionPolicy Bypass -File "$(cygpath -w ~/workspace/wt-settings/bin/claude-update-check.ps1)"
```

應看到版本號與 `Claude Code is up to date`（或更新訊息），exit code 0。
不需要另外設定登錄檔；**不要**改用 `HKCU\Software\Microsoft\Command Processor\AutoRun`（會影響所有 `cmd /c`）。

### Step 5：回報

把 apply.sh 的關鍵輸出整理給使用者：

- WT 版本（stable / preview）
- 是否有變更（or「已同步無變更」）
- 備份路徑
- 字體狀態
- 孤兒 profile 警告（若有）
- Repo commit hash + commit message
- 提醒：WT 自動 hot-reload，切回 WT 視窗即可看到效果

## 失敗處理

| 情境 | 處理 |
| --- | --- |
| WT 未安裝 | apply.sh 自己會印 `winget install Microsoft.WindowsTerminal` 提示後 exit 1 |
| gh CLI 未登入 | fallback 到 `git clone`（HTTPS 公開 repo 不需要憑證） |
| `pull --ff-only` 失敗 | 不嘗試 merge，要求使用者手動 `cd ~/workspace/wt-settings && git status` |
| apply.sh exit != 0 | 顯示其 stderr，停止後續步驟 |

## 注意事項

- WT settings.json 的 hot-reload 是即時的，不需要重啟 WT
- 第一次新 PC 設定完後額外要做：
  - 從 nerdfonts.com 下載 **CaskaydiaCove Nerd Font** 並「為所有使用者安裝」
  - 若要工作列釘選：`/wt-sync --regen-lnk`
- profile GUID 跨機器可能不一致 — repo 裡的 WSL/Azure profile 在新 PC 上若 source 還沒裝，會以灰色顯示在 dropdown，apply.sh 會列出來提醒
- **WSL profile（例如 Ubuntu-24.04）不寫死在 repo**：每台 guid 不同，由 apply.sh 套用時從本機合併。
  WT 把 `state.json` 的 `generatedProfiles` 裡有、但 settings.json 沒列出的動態 profile 當成「使用者刪掉」而隱藏；
  合併後 settings.json 會列出該 guid，WT 就把它當使用者 profile，不再隱藏。不需要、也不會修改 `state.json`，hot-reload 即生效
- Python 直譯器自動挑選（依序 `py` → `python3` → `python`，以 `--version` 成功者為準）；找不到時退回直接 cp 並印警告
