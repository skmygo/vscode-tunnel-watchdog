#!/usr/bin/env bash
#
# 受控更新 VS Code CLI。
#
# 為什麼需要這支：CLI 平常會在執行中就地把 ~/code 換掉，常駐行程卻還跑著
# 記憶體裡的舊映像，等 respawn 時新舊版對撞就形成雙 host 僵局
# （見 README 事故紀錄）。這支把更新改成 **先停 → 再換 → 再起**：
# 舊映像在新 binary 落地之前就已經結束，僵局在物理上不可能形成。
#
# 搭配「釘住」使用 — CLI 自己換不動，更新就只會從這支走，
# 時機由你決定而不是隨機發生在你連線的當下。釘住有兩種（見 tunnel-state.sh）：
#   ~/code ＋ chattr +i     有免密碼 sudo 的機器，更新時自動解開、換檔、再釘回去
#   專用目錄 ＋ 目錄唯讀     不需要 root。~/code 被 chattr +i 釘住、又拿不到免密碼 sudo 時，
#                           這支會把新版裝進專用目錄、用 drop-in 讓 service 改跑那一份；
#                           ~/code 完全不碰，失敗就拿掉 drop-in 回到它。之後的更新都在專用目錄裡做
#
# 用法：
#   update-cli.sh            有新版才更新，沒有就直接結束
#   update-cli.sh --check    只比對版本，不動任何東西
#   update-cli.sh --force    不比對版本，直接重裝目前 stable
#   update-cli.sh --login    切換到專用目錄之前要做一次的登入（要真人），不碰服務
#
# 由 code-tunnel-update.timer 每週凌晨自動叫一次。
#
set -uo pipefail

# shellcheck source=bin/tunnel-state.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/tunnel-state.sh"

STATE_DIR="$HOME/.vscode/cli"
BACKUP="$STATE_DIR/code.prev"
LOCK="$STATE_DIR/update-cli.lock"

# CLI 存的登入憑證是用執行檔的實際路徑加密的：同一個路徑換新版照樣讀得到，
# 換到別的路徑（~/code → 專用目錄）就讀不到，會停在等人登入。所以切換前要用新路徑登入一次。
# 那一份先放在 LOGIN_DIR，停了服務才換上，在那之前正在跑的 ~/code 用的憑證不受影響。
TOKEN="$STATE_DIR/token.json"
TOKEN_PREV="$TOKEN.prev"
LOGIN_DIR="$STATE_DIR/managed-login"

MODE=update
case "${1:-}" in
	--check) MODE=check ;;
	--force) MODE=force ;;
	--login) MODE=login ;;
	"") ;;
	*)
		echo "未知參數：$1（可用：--check / --force / --login）" >&2
		exit 2
		;;
esac

log() { printf '%s\n' "$*"; }

# 微軟的下載端點會限流（短時間內多打幾次就回 429），curl --retry 認得這類
# 暫時性錯誤，會自己退讓重試 — 每週自動跑時撞上就不必等下一週。
CURL=(curl -fsSL --retry 4 --retry-delay 15 --retry-max-time 180)

# 憑證驗證失敗（curl 60）不在 curl --retry 的範圍內，只連一次就放棄。公司防火牆偶爾會攔截
# 這個連線、換上自己的憑證，約一分鐘內恢復，所以隔一段時間再試；憑證檢查不關掉。
CERT_TRIES=5
CERT_WAIT="${CODE_TUNNEL_CERT_WAIT:-30}" # 秒（測試會調小）

fetch() {
	local try out rc
	for ((try = 1; ; try++)); do
		out=$("${CURL[@]}" "$@") # 失敗時 -w 也會輸出，只留最後一次的
		rc=$?
		((rc == 60 && try < CERT_TRIES)) || break
		log "憑證驗證失敗（第 $try/$CERT_TRIES 次），$CERT_WAIT 秒後再試" >&2
		sleep "$CERT_WAIT"
	done
	printf '%s' "$out"
	return "$rc"
}

# 重啟後等 relay 連上，每 2 秒看一次、最多看幾次（測試會調小）
CONNECT_TRIES="${CODE_TUNNEL_CONNECT_TRIES:-20}"

service_stopped=0
restore_needed=0
switched=0
token_swapped=0
was_pinned=no
tmp=""

cleanup() {
	[[ -n "$tmp" && -d "$tmp" ]] && rm -rf -- "$tmp"
}
trap cleanup EXIT

pin() {
	if cli_managed; then chmod a-w -- "$MANAGED_DIR"; else sudo -n chattr +i -- "$CLI" 2>/dev/null; fi
}
unpin() {
	if cli_managed; then chmod u+w -- "$MANAGED_DIR"; else sudo -n chattr -i -- "$CLI" 2>/dev/null; fi
}

# 用專用目錄那一份 CLI 操作 LOGIN_DIR 裡的登入（指定存檔案，不要動到系統 keyring 裡的舊憑證）
managed_user() {
	VSCODE_CLI_USE_FILE_KEYCHAIN=1 "$MANAGED_CLI" --cli-data-dir "$LOGIN_DIR" tunnel user "$@"
}

# 把一個 binary 放到 $2：同目錄先落地再 rename，換檔是原子的
put_binary() {
	cp -- "$1" "$2.new" && chmod 755 "$2.new" && mv -f -- "$2.new" "$2"
}

# drop-in 的內容：沿用 unit 檔裡的 ExecStart，只把 ~/code 換成專用目錄那一份。
# 參數不自己寫死 — `code tunnel service install` 哪天改了參數，下次更新就會跟上。
dropin_content() {
	local line
	line=$(grep -m1 '^ExecStart=' "$UNIT_DIR/$UNIT" 2>/dev/null)
	[[ "$line" == "ExecStart=$HOME_CLI "* ]] || return 1
	printf '# 由 %s 產生：binary 放在唯讀的專用目錄，更新不需要 sudo\n' "update-cli.sh"
	printf '[Service]\nExecStart=\nExecStart=%s %s\n' "$MANAGED_CLI" "${line#"ExecStart=$HOME_CLI "}"
}

# 出錯時盡力把機器留在「連得進去」的狀態：能還原就還原舊 binary，
# 至少也要把服務拉回來 — 寧可停在舊版，不要停在沒有服務。
die() {
	log "錯誤：$*"
	if ((service_stopped == 1)); then
		# 可能是新版起來之後才發現不對：先停掉，正在執行的 binary 蓋不掉（Text file busy），
		# 而且不停的話下面的 start 什麼都不會做、繼續跑新版
		systemctl --user stop "$UNIT"
	fi
	if ((switched == 1)); then
		log "拿掉 $DROPIN，改回 $HOME_CLI"
		rm -f -- "$DROPIN"
		systemctl --user daemon-reload
		if ((token_swapped == 1)); then
			if [[ -f "$TOKEN_PREV" ]]; then mv -f -- "$TOKEN_PREV" "$TOKEN"; else rm -f -- "$TOKEN"; fi
		fi
	elif ((restore_needed == 1)) && [[ -f "$BACKUP" ]]; then
		log "還原舊 binary：$BACKUP → $CLI"
		unpin
		put_binary "$BACKUP" "$CLI" && log "已還原"
	fi
	[[ "$was_pinned" == yes ]] && pin
	if ((service_stopped == 1)); then
		log "重新啟動 $UNIT"
		systemctl --user start "$UNIT"
	fi
	exit 1
}

mkdir -p -- "$STATE_DIR"
exec 9>"$LOCK"
if ! flock -n 9; then
	log "已有另一個更新在進行中，本次結束"
	exit 0
fi

# --- 0. 切換到專用目錄之前的登入 ------------------------------------------

if [[ "$MODE" == login ]]; then
	if cli_managed; then
		log "已經在用 $MANAGED_CLI，不需要再登入"
		exit 0
	fi
	[[ -x "$MANAGED_CLI" ]] || die "還沒有 $MANAGED_CLI，先跑一次 update-cli.sh 讓它放好"
	mkdir -p -- "$LOGIN_DIR" && chmod 700 -- "$LOGIN_DIR" || die "建不出 $LOGIN_DIR"
	log "請用這台 tunnel 原本的 GitHub 帳號授權："
	managed_user login --provider github || die "登入沒有完成"
	managed_user show >/dev/null 2>&1 || die "登入之後讀不到憑證"
	log "登入完成，下次更新會自動切換（要現在就更新：systemctl --user start code-tunnel-update.service）"
	exit 0
fi

# --- 1. 這台要抓哪個變體 --------------------------------------------------

case "$(uname -m)" in
	x86_64) VARIANT=cli-alpine-x64 ;;
	aarch64) VARIANT=cli-alpine-arm64 ;;
	*) die "不支援的架構：$(uname -m)" ;;
esac
LATEST_URL="https://update.code.visualstudio.com/latest/$VARIANT/stable"

# --- 2. 比對版本 ----------------------------------------------------------

[[ -x "$CLI" ]] || die "找不到 $CLI"
current=$(cli_commit "$CLI")
[[ -n "$current" ]] || die "讀不到目前版本（$CLI --version 沒有輸出 commit）"

# latest 端點會 302 到帶著 commit 的實際下載位址，用它判斷最新版是哪個 commit
resolved=$(fetch -I -o /dev/null -w '%{url_effective}' "$LATEST_URL") ||
	die "查不到最新版（連不上 update.code.visualstudio.com？）"
latest=$(grep -oE '[0-9a-f]{40}' <<<"$resolved" | head -1)
[[ -n "$latest" ]] || die "最新版位址裡解不出 commit：$resolved"

log "目前 commit=$current"
log "最新 commit=$latest"

if [[ "$MODE" == check ]]; then
	if [[ "$current" == "$latest" ]]; then
		log "已是最新版"
	else
		log "有新版可更新（跑 update-cli.sh 套用）"
	fi
	exit 0
fi

if [[ "$current" == "$latest" && "$MODE" != force ]]; then
	log "已是最新版，不動作"
	exit 0
fi

# --- 3. 有人連著就改天再說 ------------------------------------------------

# 換 binary 一定要重啟服務，會踢掉 tunnel 裡所有終端機。
# 寧可這週不更新，也不要在人家做事做到一半時斷線。
scan_service
if ((session_active == 1)) && [[ "$MODE" != force ]]; then
	log "目前有連線中的 session，本次跳過更新（下次 timer 再試；要立刻更新用 --force）"
	exit 0
fi

# --- 4. 先下載驗好，再碰服務 ----------------------------------------------

# 解壓到 $HOME 底下而不是 /tmp：同一個檔案系統，換檔才是原子的 rename；
# 而且有些機器 /tmp 掛 noexec，會沒辦法先跑新 binary 驗版本。
tmp=$(mktemp -d "$STATE_DIR/update.XXXXXX") || die "建不出暫存目錄"

log "下載 $VARIANT ..."
fetch "$LATEST_URL" -o "$tmp/cli.tar.gz" || die "下載失敗"
tar -xzf "$tmp/cli.tar.gz" -C "$tmp" || die "解壓失敗（下載檔可能不完整）"
[[ -x "$tmp/code" ]] || die "解壓後找不到可執行的 code"

got=$(cli_commit "$tmp/code")
[[ "$got" == "$latest" ]] ||
	die "下載到的 binary commit 不符（預期 $latest，實際 ${got:-讀不到}）"
log "下載完成並驗證通過"

# --- 5. 停 → 換 → 起 ------------------------------------------------------

cli_pinned && was_pinned=yes
cli_managed && was_pinned=yes # 專用目錄不需要 root，一律釘回去

if [[ "$CLI" == "$HOME_CLI" && "$was_pinned" == yes ]] && ! sudo -n true 2>/dev/null; then
	# ~/code 被 chattr +i 釘住又沒有免密碼 sudo：不碰它，改用專用目錄那一份。
	# 新 binary 在停服務之前就放好、釘好，停機時間只剩改 drop-in 與重啟。
	log "$HOME_CLI 被 chattr +i 釘住、沒有免密碼 sudo：改用 $MANAGED_CLI（不需要 sudo）"
	dropin=$(dropin_content) || die "看不懂 $UNIT_DIR/$UNIT 的 ExecStart（預期以 $HOME_CLI 開頭）"
	mkdir -p -- "$MANAGED_DIR" "${DROPIN%/*}" && chmod u+w -- "$MANAGED_DIR" || die "建不出 $MANAGED_DIR"
	put_binary "$tmp/code" "$MANAGED_CLI" || die "寫入新 binary 失敗"
	chmod a-w -- "$MANAGED_DIR" || die "釘不住 $MANAGED_DIR"
	managed_user show >/dev/null 2>&1 ||
		die "換到 $MANAGED_CLI 之前要先登入一次（憑證綁執行檔路徑）；服務沒有動過。請執行：$(realpath "${BASH_SOURCE[0]}") --login"

	log "停止 $UNIT"
	systemctl --user stop "$UNIT" || die "停不下 $UNIT"
	service_stopped=1

	switched=1
	printf '%s\n' "$dropin" >"$DROPIN" || die "寫不進 $DROPIN"
	systemctl --user daemon-reload || die "daemon-reload 失敗"
	if [[ -f "$TOKEN" ]]; then
		cp -p -- "$TOKEN" "$TOKEN_PREV" || die "備份登入憑證失敗"
	else
		rm -f -- "$TOKEN_PREV"
	fi
	token_swapped=1
	cp -p -- "$LOGIN_DIR/token.json" "$TOKEN.new" && mv -f -- "$TOKEN.new" "$TOKEN" || die "換上新的登入憑證失敗"
	CLI="$MANAGED_CLI"
	log "已改用 $MANAGED_CLI（$HOME_CLI 原封不動）"
else
	log "停止 $UNIT"
	systemctl --user stop "$UNIT" || die "停不下 $UNIT"
	service_stopped=1

	[[ "$was_pinned" == yes ]] && { unpin || die "解不開釘住"; }

	cp -p -- "$CLI" "$BACKUP" || die "備份舊 binary 失敗"
	restore_needed=1

	put_binary "$tmp/code" "$CLI" || die "換檔失敗"
	log "已換上新 binary（備份在 $BACKUP）"

	if [[ "$was_pinned" == yes ]]; then
		pin || log "警告：重新釘住 $CLI 失敗，CLI 之後可能會自己更新"
	fi

	if cli_managed && dropin=$(dropin_content); then
		printf '%s\n' "$dropin" >"$DROPIN" && systemctl --user daemon-reload
	fi
fi

log "啟動 $UNIT"
systemctl --user start "$UNIT" || die "啟動失敗"

# --- 6. 驗收：連上了才算數 ------------------------------------------------

connected=0
for _ in $(seq 1 "$CONNECT_TRIES"); do
	sleep 2
	if "$CLI" tunnel status 2>/dev/null | grep -q '"tunnel":"Connected"'; then
		connected=1
		break
	fi
done
((connected == 1)) || die "重啟後 $((CONNECT_TRIES * 2)) 秒內沒連上 relay"

scan_service
((host_count == 1)) || die "重啟後 host 行程數為 $host_count（預期 1）"

((switched == 1)) && rm -rf -- "${LOGIN_DIR:?}"
log "更新完成：$current → $latest，tunnel 已連線，host_count=1"
