#!/bin/bash
# 把本 repo 的 settings.json 部署到 Windows Terminal LocalState（會保留本機的 WSL profile）。
# 用法：bash apply.sh [--dry-run] [--force] [--no-cmd]
#   --dry-run  只顯示會做什麼（含合併時會補哪些 WSL guid），不實際寫檔
#   --force    略過工作樹乾淨檢查（外部呼叫者用，本腳本不檢查）
#   --no-cmd   不安裝 /wt-sync slash command 到 ~/.claude/commands/

set -euo pipefail

# ---- 參數 ----
DRY_RUN=0
INSTALL_CMD=1
for arg in "$@"; do
    case "$arg" in
        --dry-run) DRY_RUN=1 ;;
        --force)   ;;  # 由外部呼叫者解讀，本腳本不用
        --no-cmd)  INSTALL_CMD=0 ;;
        -h|--help)
            grep -E '^#( |!)' "$0" | sed 's/^# \?//' | head -6
            exit 0
            ;;
        *) echo "未知參數：$arg" >&2; exit 2 ;;
    esac
done

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$REPO_DIR/settings.json"

# ---- 共用函式 ----

# 挑可用的 Python：有些電腦的 python 是 WindowsApps 假捷徑（exit 49），
# 所以要實際跑 --version 成功才算數。找不到時 PY 留空，由呼叫端決定退回哪種做法。
PY=""
pick_python() {
    local cand
    for cand in py python3 python; do
        if command -v "$cand" >/dev/null 2>&1 && PYTHONUTF8=1 "$cand" --version >/dev/null 2>&1; then
            PY="$cand"
            return 0
        fi
    done
    return 1
}

# 驗證 JSON 檔是否合法；沒有直譯器時回 2，讓呼叫端只警告不中斷
validate_json() {
    local json_file="$1"
    if [ -z "$PY" ]; then
        return 2
    fi
    PYTHONUTF8=1 "$PY" -m json.tool < "$json_file" > /dev/null 2>&1
}

# 已安裝的 WSL distro 名稱（一行一個）。
# wsl -l -q 在 Windows 是 UTF-16LE 輸出，需要 iconv 轉，否則 Git Bash 會看到亂碼
get_wsl_distros() {
    if command -v wsl >/dev/null 2>&1; then
        wsl -l -q 2>/dev/null \
            | iconv -f UTF-16LE -t UTF-8 2>/dev/null \
            | tr -d '\r' \
            | grep -v '^$' || true
    fi
}

# 產生「repo 版＋本機 WSL 替身」的合併結果到 $1。
# 為什麼要合併：WSL profile 的 guid 每台電腦不同，repo 不能寫死；但 settings.json 若沒列出
# 某個已產生過的 WSL guid，WT 會當成使用者刪掉而隱藏（DisableDeletedProfiles）。
# 把本機的 WSL guid 補回 profiles.list，WT 就會把它當使用者 profile，不再隱藏。
# 回傳：0＝成功、非 0＝失敗（呼叫端退回直接用 repo 原檔）
build_merged_settings() {
    local out_file="$1"
    local frag_dir="$LAD/Microsoft/Windows Terminal/Fragments/Microsoft.WSL"
    PYTHONUTF8=1 \
    REPO_SETTINGS="$(cygpath -w "$SRC" 2>/dev/null || echo "$SRC")" \
    LOCAL_SETTINGS="$(cygpath -w "$DST" 2>/dev/null || echo "$DST")" \
    FRAG_DIR="$(cygpath -w "$frag_dir" 2>/dev/null || echo "$frag_dir")" \
    OUT_PATH="$(cygpath -w "$out_file" 2>/dev/null || echo "$out_file")" \
    "$PY" - <<'PYEOF'
"""把本機 WSL profile 合併進 repo 版 settings.json，寫到 OUT_PATH。

來源 (a)：本機 LocalState settings.json 中 source 為 Microsoft.WSL / Windows.Terminal.Wsl 的項目，原樣保留。
來源 (b)：Fragments\\Microsoft.WSL\\*.json 內各 profile 的 guid，(a) 沒有的補成最小替身。
fragment 中帶 updates＋hidden:true 的項目是用來藏舊 profile 的，它指到的舊 guid 不補。
"""
import json
import os
import re
import shutil
import sys
from pathlib import Path

WSL_SOURCES = {"microsoft.wsl", "windows.terminal.wsl"}
GUID_RE = re.compile(r"^\{?[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}\}?$")


def normalize_guid(raw):
    """統一成 {小寫} 格式；不是 guid 就回 None"""
    if not isinstance(raw, str) or not GUID_RE.match(raw.strip()):
        return None
    return "{" + raw.strip().strip("{}").lower() + "}"


def load_json(path):
    # utf-8-sig：容忍有 BOM 的檔案
    with open(path, encoding="utf-8-sig") as f:
        return json.load(f)


def get_profile_list(settings):
    """取出 profiles 清單（支援 {"list": [...]} 與舊式陣列）；格式不明回 None"""
    if not isinstance(settings, dict):
        return None
    profiles = settings.get("profiles")
    if isinstance(profiles, dict):
        lst = profiles.setdefault("list", [])
        return lst if isinstance(lst, list) else None
    return profiles if isinstance(profiles, list) else None


def collect_local_wsl_profiles(local_path):
    """來源 (a)：本機 settings.json 裡的 WSL 項目"""
    if not Path(local_path).is_file():
        return []
    try:
        local_list = get_profile_list(load_json(local_path)) or []
    except (OSError, ValueError) as e:
        print(f"  警告：本機 settings.json 無法解析，略過保留本機 WSL 項目：{e}")
        return []
    return [p for p in local_list
            if isinstance(p, dict) and str(p.get("source", "")).lower() in WSL_SOURCES]


def collect_fragment_profiles(frag_dir):
    """來源 (b)：回傳 [(guid 原字串, 名稱)]，已排除被 updates＋hidden 藏起來的舊 guid"""
    candidates, hidden_targets = [], set()
    folder = Path(frag_dir)
    if not folder.is_dir():
        return candidates
    for frag_file in sorted(folder.glob("*.json")):
        try:
            frag = load_json(frag_file)
        except (OSError, ValueError) as e:
            print(f"  警告：略過無法解析的 fragment {frag_file.name}：{e}")
            continue
        profiles = frag.get("profiles", []) if isinstance(frag, dict) else []
        for prof in profiles if isinstance(profiles, list) else []:
            if not isinstance(prof, dict):
                continue
            if "updates" in prof and prof.get("hidden") is True:
                target = normalize_guid(prof.get("updates"))
                if target is not None:
                    hidden_targets.add(target)
            if normalize_guid(prof.get("guid")) is not None:
                candidates.append((prof["guid"], prof.get("name", frag_file.name)))
    return [(g, n) for g, n in candidates if normalize_guid(g) not in hidden_targets]


def merge_profiles(profile_list, local_profiles, fragment_profiles):
    """把 (a)(b) 中 repo 沒列出的 guid 依序補到清單尾端；回傳補入數"""
    seen = {normalize_guid(p.get("guid")) for p in profile_list if isinstance(p, dict)}
    seen.discard(None)
    added = 0
    for prof in local_profiles:
        g = normalize_guid(prof.get("guid"))
        if g is not None and g not in seen:
            profile_list.append(prof)
            seen.add(g)
            added += 1
            print(f"  補入（保留本機項目）：{prof['guid']}  {prof.get('name', '')}")
    for raw_guid, name in fragment_profiles:
        g = normalize_guid(raw_guid)
        if g not in seen:
            profile_list.append({"guid": raw_guid, "hidden": False, "source": "Microsoft.WSL"})
            seen.add(g)
            added += 1
            print(f"  補入（WSL fragment）：{raw_guid}  {name}")
    return added


def write_atomic(out_path, writer):
    """先寫同目錄暫存檔再 os.replace，失敗時清掉暫存檔"""
    tmp_path = f"{out_path}.tmp-{os.getpid()}"
    try:
        writer(tmp_path)
        os.replace(tmp_path, out_path)
    finally:
        if os.path.exists(tmp_path):
            os.remove(tmp_path)


def main():
    repo_path, out_path = os.environ["REPO_SETTINGS"], os.environ["OUT_PATH"]
    try:
        settings = load_json(repo_path)
    except (OSError, ValueError) as e:
        print(f"  警告：repo settings.json 無法解析：{e}")
        return 1
    profile_list = get_profile_list(settings)
    if profile_list is None:
        print("  警告：repo settings.json 的 profiles 格式不明，不做合併")
        return 1

    added = merge_profiles(profile_list,
                           collect_local_wsl_profiles(os.environ["LOCAL_SETTINGS"]),
                           collect_fragment_profiles(os.environ.get("FRAG_DIR", "")))
    try:
        if added == 0:
            # 沒東西要補就原樣複製，保留 repo 檔的排版，diff 才不會無中生有
            write_atomic(out_path, lambda tmp: shutil.copyfile(repo_path, tmp))
            print("  WSL 合併：沒有需要補入的 profile")
        else:
            def dump(tmp):
                with open(tmp, "w", encoding="utf-8", newline="\n") as f:
                    json.dump(settings, f, indent=4, ensure_ascii=False)
                    f.write("\n")
            write_atomic(out_path, dump)
            print(f"  WSL 合併：共補入 {added} 個 profile")
    except OSError as e:
        print(f"  警告：寫出合併結果失敗：{e}")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
PYEOF
}

# ---- 1. 偵測 WT 版本路徑 ----
LAD="${LOCALAPPDATA:-$HOME/AppData/Local}"
STABLE="$LAD/Packages/Microsoft.WindowsTerminal_8wekyb3d8bbwe/LocalState"
PREVIEW="$LAD/Packages/Microsoft.WindowsTerminalPreview_8wekyb3d8bbwe/LocalState"

if [ -d "$STABLE" ]; then
    WT_DIR="$STABLE"; WT_VER="stable"
elif [ -d "$PREVIEW" ]; then
    WT_DIR="$PREVIEW"; WT_VER="preview"
else
    echo "錯誤：找不到 Windows Terminal LocalState 目錄" >&2
    echo "  請先安裝：winget install Microsoft.WindowsTerminal" >&2
    exit 1
fi
DST="$WT_DIR/settings.json"
echo "WT 版本：$WT_VER"
echo "目標：$DST"

if ! pick_python; then
    echo "警告：找不到可用的 Python（試過 py / python3 / python）"
    echo "  JSON 驗證、WSL profile 合併、孤兒檢查都會略過，改用直接 cp（Ubuntu 等 WSL profile 可能被隱藏）"
fi

# ---- 2. 驗證來源 JSON ----
src_rc=0
validate_json "$SRC" || src_rc=$?
if [ "$src_rc" = "2" ]; then
    echo "警告：沒有 Python，略過來源 JSON 驗證"
elif [ "$src_rc" != "0" ]; then
    echo "錯誤：來源 $SRC 不是合法 JSON" >&2
    exit 1
fi

# ---- 2b. 產生合併結果（repo 版＋本機 WSL profile）----
MERGED="$(mktemp "${TMPDIR:-/tmp}/wt-settings-merged.XXXXXX")"
trap 'rm -f "$MERGED"' EXIT
echo ""
if [ -z "$PY" ]; then
    cp "$SRC" "$MERGED"
elif build_merged_settings "$MERGED"; then
    :
else
    echo "警告：WSL profile 合併失敗，退回直接使用 repo 原檔"
    cp "$SRC" "$MERGED"
fi

# ---- 3. Diff（和合併後的結果比，本機 WSL 項目不會每次都被當成差異）----
NEED_APPLY=1
if [ -f "$DST" ]; then
    if diff -q "$MERGED" "$DST" > /dev/null 2>&1; then
        echo "無變更（已同步）"
        NEED_APPLY=0
    else
        echo ""
        echo "變更（dst → 合併結果）："
        diff -u "$DST" "$MERGED" 2>/dev/null | head -40 || true
    fi
else
    echo "首次部署（LocalState settings.json 不存在）"
fi

# ---- 4. Dry-run 早退 ----
if [ "$DRY_RUN" = "1" ]; then
    echo ""
    echo "=== DRY RUN — 沒有任何檔案被修改 ==="
    exit 0
fi

# ---- 5. 套用（先寫同目錄暫存檔再 mv，避免 WT hot-reload 讀到寫一半的檔）----
BAK=""
if [ "$NEED_APPLY" = "1" ]; then
    if [ -f "$DST" ]; then
        BAK="$DST.bak-$(date +%Y%m%d-%H%M%S)"
        cp "$DST" "$BAK"
        echo "備份：$BAK"
    fi

    DST_TMP="$DST.tmp-$$"
    if ! { cp "$MERGED" "$DST_TMP" && mv -f "$DST_TMP" "$DST"; }; then
        rm -f "$DST_TMP"
        echo "錯誤：寫入 $DST 失敗" >&2
        exit 1
    fi
    echo "已套用：$SRC（含本機 WSL profile）→ $DST"

    # 清理舊備份（保留最近 5 份）
    find "$WT_DIR" -maxdepth 1 -name 'settings.json.bak-*' -printf '%T@ %p\n' 2>/dev/null \
        | sort -rn \
        | tail -n +6 \
        | cut -d' ' -f2- \
        | while read -r f; do
            rm -f "$f"
            echo "清理舊備份：$(basename "$f")"
        done
fi

# ---- 6. 驗證部署結果 ----
dst_rc=0
validate_json "$DST" || dst_rc=$?
if [ "$dst_rc" = "2" ]; then
    echo "警告：沒有 Python，略過部署結果 JSON 驗證"
elif [ "$dst_rc" != "0" ]; then
    echo "錯誤：部署後的 $DST 是壞 JSON！請從 ${BAK:-（本次無備份）} 還原" >&2
    exit 1
fi

# ---- 7. 字體檢查（HKLM 為所有使用者 + HKCU 為當前使用者）----
echo ""
if {
    reg query "HKLM\\SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion\\Fonts" 2>/dev/null
    reg query "HKCU\\SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion\\Fonts" 2>/dev/null
} | grep -qi caskaydia; then
    echo "字體：CaskaydiaCove Nerd Font 已安裝"
else
    echo "警告：CaskaydiaCove Nerd Font 未安裝"
    echo "  下載：https://www.nerdfonts.com/font-downloads"
    echo "  挑：CascadiaCode Nerd Font → 為所有使用者安裝"
    echo "  WT 在裝好前會用 fallback 字體"
fi

# ---- 8. 孤兒 profile 偵測（精準版：實際查 WSL distro 與 Azure CLI）----
echo ""
ORPHANS=""
if [ -n "$PY" ]; then
    ORPHANS=$(
        PYTHONUTF8=1 \
        DST_PATH="$(cygpath -w "$DST" 2>/dev/null || echo "$DST")" \
        WSL_INSTALLED="$(get_wsl_distros)" \
        "$PY" <<'PYEOF' || echo "  （孤兒 profile 檢查失敗，略過）"
import json, os
with open(os.environ["DST_PATH"], encoding="utf-8") as f:
    d = json.load(f)
wsl_installed = set(os.environ.get("WSL_INSTALLED", "").splitlines())
for p in d.get("profiles", {}).get("list", []):
    src = p.get("source", "")
    name = p.get("name", "(無名)")
    # WSL profiles：name 應對應 wsl -l -q 的某個 distro
    if src.startswith("Windows.Terminal.Wsl") or src.startswith("CanonicalGroupLimited."):
        if wsl_installed and name not in wsl_installed:
            print(f"  - {name}  source={src}  (WSL distro '{name}' 未安裝)")
    # Azure：無法可靠偵測，只在無 az CLI 時提示
    elif src.startswith("Windows.Terminal.Azure"):
        if not any(os.path.exists(os.path.join(p, "az.cmd"))
                   for p in os.environ.get("PATH", "").split(os.pathsep)):
            print(f"  - {name}  source={src}  (Azure CLI 未安裝，profile 可能無作用)")
PYEOF
    )
fi
if [ -z "$PY" ]; then
    echo "Profile 檢查：沒有 Python，略過"
elif [ -n "$ORPHANS" ]; then
    echo "孤兒 profile（依賴的外部 source 未安裝）："
    echo "$ORPHANS"
    echo "  WT dropdown 中這些 profile 會無作用或顯示錯誤。"
    echo "  裝完對應 source 後 re-run apply.sh 可消除此訊息。"
else
    echo "Profile 檢查：所有依賴外部 source 的 profile 均可用"
fi

# ---- 9. 安裝 slash command ----
if [ "$INSTALL_CMD" = "1" ]; then
    CMD_SRC="$REPO_DIR/.claude/commands/wt-sync.md"
    CMD_DST="$HOME/.claude/commands/wt-sync.md"
    if [ -f "$CMD_SRC" ]; then
        mkdir -p "$(dirname "$CMD_DST")"
        cp "$CMD_SRC" "$CMD_DST"
        echo ""
        echo "Slash command 已安裝：/wt-sync → $CMD_DST"
    fi
fi

# ---- 10. 最終回報（用 cd subshell 避開 git -C 對 MSYS 路徑的不認識）----
COMMIT=$(cd "$REPO_DIR" && git rev-parse --short HEAD 2>/dev/null || echo "unknown")
COMMIT_MSG=$(cd "$REPO_DIR" && git log -1 --pretty=%s 2>/dev/null || echo "unknown")
echo ""
echo "=== 完成 ==="
echo "Repo @ $COMMIT：$COMMIT_MSG"
echo "WT 會自動 hot-reload，無需重啟"
