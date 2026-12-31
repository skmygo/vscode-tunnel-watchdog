#!/usr/bin/env bash
#
# update-cli.sh 的測試：真的走一遍「停 → 換 → 起」，但全部用假的東西，不碰正式的 tunnel —
#   service   systemd user 的臨時 unit（放在 $XDG_RUNTIME_DIR，跑完就移除），名稱每次不同
#   HOME      暫存目錄
#   CLI       tests/fake-code.c 編出來的假 binary（需要 gcc）
#   下載／sudo／chattr +i   PATH 前面的假 curl、sudo、lsattr
#
# 用法：tests/test-update-cli.sh        各情境同時跑，約 20 秒
#
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUN_UNITS="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/systemd/user"
WORK="$(mktemp -d)"
OLD=$(printf 'a%.0s' {1..40})
NEW=$(printf 'b%.0s' {1..40})
NEWER=$(printf 'c%.0s' {1..40})
BAD=$(printf 'd%.0s' {1..40})

for c in $OLD:1 $NEW:1 $NEWER:1 $BAD:0; do
	gcc -O1 -DCOMMIT="\"${c%:*}\"" -DCONNECTED="${c#*:}" -o "$WORK/${c%:*}" "$REPO/tests/fake-code.c" || exit 2
done

fail() { echo "  ✗ $*"; return 1; }
prop() { systemctl --user show "$CODE_TUNNEL_UNIT" -p "$1" --value; }
exe() { readlink "/proc/$(prop MainPID)/exe"; }
commit_of() { "$1" --version | grep -oE '[0-9a-f]{40}'; }
publish() { # 「最新版」換成 $1
	mkdir -p "$HOME/dl" && cp "$WORK/$1" "$HOME/dl/code" && tar -czf "$HOME/dl/cli.tar.gz" -C "$HOME/dl" code && echo "$1" >"$HOME/dl/latest"
}
update() { "$REPO/bin/update-cli.sh" "$@" >"$HOME/out.log" 2>&1; }
token_of() { cat "$HOME/.vscode/cli/token.json"; }
login() { ! update && update --login; } # 切換前要做一次的登入：第一次更新只放好新版，接著登入

setup() { # $1 = 情境名稱
	export HOME="$WORK/home-$1" CODE_TUNNEL_UNIT="code-tunnel-test-$$-$1.service" CODE_TUNNEL_UNIT_DIR="$RUN_UNITS" CODE_TUNNEL_CONNECT_TRIES=1 CODE_TUNNEL_CERT_WAIT=0
	mkdir -p "$HOME/bin" "$HOME/.vscode/cli/servers/x" "$RUN_UNITS"
	export PATH="$HOME/bin:/usr/bin:/bin"
	cp "$WORK/$OLD" "$HOME/code"
	printf '%s' "$HOME/code" >"$HOME/.vscode/cli/token.json" # 已經用 ~/code 登入
	MANAGED="$HOME/.local/share/code-tunnel/bin/code"
	DROPIN="$RUN_UNITS/$CODE_TUNNEL_UNIT.d/10-managed-cli.conf"
	cat >"$HOME/bin/curl" <<-'S'
		#!/bin/bash
		# 憑證驗證失敗：$HOME/cert-fail-check（查版本）、cert-fail-download（下載）裡的數字是還要失敗幾次。
		# 跟真的 curl 一樣：--retry 不管這種錯誤、回 60，而且失敗時 -w 照樣有輸出
		case "$*" in *' -I '*) kind=check ;; *) kind=download ;; esac
		echo "$*" >>"$HOME/curl-$kind.log"
		left=$(cat "$HOME/cert-fail-$kind" 2>/dev/null || echo 0)
		if ((left > 0)); then
			echo $((left - 1)) >"$HOME/cert-fail-$kind"
			echo "curl: (60) SSL certificate problem: unable to get local issuer certificate" >&2
			[[ $kind == check ]] && printf '%s' "${*: -1}"
			exit 60
		fi
		case "$*" in
		*' -I '*) echo "https://example.test/stable/$(cat "$HOME/dl/latest")/cli.tar.gz" ;;
		*) while [[ "$1" != -o ]]; do shift; done; cp "$HOME/dl/cli.tar.gz" "$2" ;;
		esac
	S
	# 沒有免密碼 sudo（有 $HOME/sudo-ok 才有）；chattr ±i 用旗標檔記
	cat >"$HOME/bin/sudo" <<-'S'
		#!/bin/bash
		echo "$*" >>"$HOME/sudo.log"
		[[ -f "$HOME/sudo-ok" ]] || { echo "sudo: a password is required" >&2; exit 1; }
		case "$*" in *'chattr +i'*) touch "$HOME/immutable" ;; *'chattr -i'*) rm -f "$HOME/immutable" ;; esac
	S
	cat >"$HOME/bin/lsattr" <<-'S'
		#!/bin/bash
		[[ -f "$HOME/immutable" ]] && echo "----i---------e------- ${*: -1}" || echo "--------------e------- ${*: -1}"
	S
	chmod +x "$HOME"/bin/*
	touch "$HOME/immutable"
	cat >"$RUN_UNITS/$CODE_TUNNEL_UNIT" <<-S
		[Service]
		Environment=HOME=$HOME FAKE_SERVER=$HOME/.vscode/cli/servers/x/node
		ExecStart=$HOME/code "--verbose" "--cli-data-dir" "$HOME/.vscode/cli" "tunnel" "service" "internal-run"
	S
	systemctl --user daemon-reload
	trap teardown EXIT
}
teardown() {
	systemctl --user stop "$CODE_TUNNEL_UNIT" 2>/dev/null
	rm -rf -- "${RUN_UNITS:?}/${CODE_TUNNEL_UNIT:?}" "${RUN_UNITS:?}/${CODE_TUNNEL_UNIT:?}.d"
	systemctl --user daemon-reload
}
start() { systemctl --user start "$CODE_TUNNEL_UNIT" && sleep 0.5; }

t_switch_without_login_leaves_the_service_alone() {
	start; publish "$NEW"
	local pid; pid=$(prop MainPID)
	! update || fail "新路徑還沒登入，應該算失敗" || return
	grep -q -- '--login' "$HOME/out.log" || fail "沒有說要怎麼登入" || return
	[[ "$(prop MainPID)" == "$pid" && ! -e "$DROPIN" && "$(token_of)" == "$HOME/code" ]] || fail "不該停服務或動到憑證"
}
t_login_does_not_touch_the_running_service() {
	start; publish "$NEW"
	local pid; pid=$(prop MainPID)
	login || fail "登入應該成功" || return
	[[ "$(prop MainPID)" == "$pid" && ! -e "$DROPIN" && "$(token_of)" == "$HOME/code" ]] || fail "登入時就動到服務或正在用的憑證"
}
t_no_sudo_switches_to_the_managed_dir() {
	start; publish "$NEW"; login || fail "登入應該成功" || return
	local before; before=$(stat -c '%i %Y %s' "$HOME/code"; sha256sum <"$HOME/code")
	update || fail "更新應該成功" || return
	[[ "$(exe)" == "$MANAGED" && "$(commit_of "$MANAGED")" == "$NEW" ]] || fail "service 沒有改跑專用目錄的新版" || return
	[[ "$(stat -c '%i %Y %s' "$HOME/code"; sha256sum <"$HOME/code")" == "$before" ]] || fail "~/code 被動到了" || return
	tr '\0' ' ' <"/proc/$(prop MainPID)/cmdline" | grep -q -- "--verbose --cli-data-dir $HOME/.vscode/cli tunnel service internal-run" || fail "參數不一樣" || return
	# 保護還在：CLI 更新自己的兩個動作（同目錄寫暫存檔、rename 走舊檔）都會被擋
	! cp "$WORK/$NEWER" "$MANAGED.update" 2>/dev/null && ! mv "$MANAGED" "$HOME/old" 2>/dev/null || fail "專用目錄沒有擋住就地換檔" || return
	"$REPO/bin/tunnel-watchdog.sh" --dry-run >"$HOME/wd.log"
	grep -q "host_count=1 session_active=0 pinned=yes" "$HOME/wd.log" && grep -q '不動作：正常' "$HOME/wd.log" || fail "watchdog 判斷不正常：$(cat "$HOME/wd.log")" || return
	# 之後的每週更新：在專用目錄裡換，完全不叫 sudo
	rm -f "$HOME/sudo.log"; publish "$NEWER"
	update || fail "第二次更新應該成功" || return
	[[ "$(exe)" == "$MANAGED" && "$(commit_of "$MANAGED")" == "$NEWER" && ! -e "$HOME/sudo.log" && ! -w "${MANAGED%/*}" ]] || fail "第二次更新：版本、sudo 或釘住不對" || return
	local pid; pid=$(prop MainPID)
	update && grep -q '已是最新版' "$HOME/out.log" && [[ "$(prop MainPID)" == "$pid" ]] || fail "已是最新版時不該重啟"
}
t_failed_switch_goes_back_to_home_code() {
	start; publish "$BAD"; login || fail "登入應該成功" || return
	! update || fail "連不上的新版應該算失敗" || return
	[[ "$(exe)" == "$HOME/code" && ! -e "$DROPIN" && "$(prop ActiveState)" == active ]] || fail "沒有退回 ~/code" || return
	[[ "$(token_of)" == "$HOME/code" ]] || fail "憑證沒有一起退回" || return
	# 登入過的那份留著：下次有好的新版就直接切換，不必再登入
	publish "$NEW"; update && [[ "$(exe)" == "$MANAGED" ]] || fail "下一次更新應該成功"
}
t_failed_update_restores_the_previous_managed_binary() {
	start; publish "$NEW"; { login && update; } || fail "第一次更新應該成功" || return
	publish "$BAD"
	! update || fail "連不上的新版應該算失敗" || return
	[[ "$(exe)" == "$MANAGED" && "$(commit_of "$MANAGED")" == "$NEW" && ! -w "${MANAGED%/*}" ]] || fail "沒有還原前一版"
}
t_connected_session_is_not_interrupted() {
	cp "$WORK/$OLD" "$HOME/.vscode/cli/servers/x/node"
	start; publish "$NEW"
	local pid; pid=$(prop MainPID)
	update && grep -q '本次跳過更新' "$HOME/out.log" && [[ "$(prop MainPID)" == "$pid" && ! -e "$DROPIN" ]] || fail "有人連線時應該跳過"
}
t_with_sudo_still_updates_home_code() {
	touch "$HOME/sudo-ok"; start; publish "$NEW"
	update || fail "更新應該成功" || return
	[[ "$(exe)" == "$HOME/code" && "$(commit_of "$HOME/code")" == "$NEW" && -e "$HOME/immutable" && ! -e "$DROPIN" ]] || fail "有 sudo 的機器行為變了"
}
t_failed_update_with_sudo_restores_home_code() {
	touch "$HOME/sudo-ok"; start; publish "$BAD"
	! update || fail "連不上的新版應該算失敗" || return
	[[ "$(exe)" == "$HOME/code" && "$(commit_of "$HOME/code")" == "$OLD" && -e "$HOME/immutable" ]] || fail "沒有還原 ~/code"
}
t_certificate_failure_is_retried_until_it_recovers() {
	touch "$HOME/sudo-ok"; start; publish "$NEW"
	echo 2 >"$HOME/cert-fail-check"; echo 2 >"$HOME/cert-fail-download"
	update || fail "憑證恢復之後更新應該成功" || return
	[[ "$(exe)" == "$HOME/code" && "$(commit_of "$HOME/code")" == "$NEW" ]] || fail "沒有換上新版"
}
t_persistent_certificate_failure_leaves_the_service_alone() {
	touch "$HOME/sudo-ok"; start; publish "$NEW"
	local pid kind; pid=$(prop MainPID)
	for kind in check download; do
		echo 999 >"$HOME/cert-fail-$kind"
		! update || fail "$kind 一直憑證失敗，應該算失敗" || return
		(($(wc -l <"$HOME/curl-$kind.log") > 1)) || fail "$kind 沒有重試就放棄" || return
		! grep -qE -- '(^| )(--insecure|-[a-zA-Z]*k[a-zA-Z]*)( |$)' "$HOME/curl-$kind.log" || fail "$kind 關掉了憑證檢查" || return
		[[ "$(prop MainPID)" == "$pid" && "$(commit_of "$HOME/code")" == "$OLD" && -e "$HOME/immutable" && ! -e "$DROPIN" ]] || fail "$kind 失敗時不該動到服務或 ~/code" || return
		rm -f "$HOME/cert-fail-$kind"
	done
}

declare -A pids
for t in $(declare -F | awk '{print $3}' | grep '^t_'); do
	( setup "$t"; "$t" || { sed 's/^/    /' "$HOME/out.log"; exit 1; } ) >"$WORK/$t.log" 2>&1 &
	pids[$t]=$!
done
bad=0
for t in "${!pids[@]}"; do
	if wait "${pids[$t]}"; then echo "ok   ${t#t_}"; else echo "FAIL ${t#t_}"; cat "$WORK/$t.log"; bad=1; fi
done
chmod -R u+w "$WORK" && rm -rf -- "${WORK:?}"
exit $bad
