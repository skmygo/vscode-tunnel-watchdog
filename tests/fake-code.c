/* 測試用的假 VS Code CLI：只實作 update-cli.sh 與 tunnel-state.sh 會用到的行為。
 * 編譯時用 -DCOMMIT、-DCONNECTED 決定版本與「連不連得上」。
 * 登入憑證跟真的 CLI 一樣綁在執行檔的實際路徑上：換一個路徑執行就讀不到（內容就是登入時的路徑）。 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static char self[4096], token[4096];

static int logged_in(void) {
	char owner[4096] = "";
	FILE *f = fopen(token, "r");
	if (f) {
		if (!fgets(owner, sizeof owner, f)) owner[0] = 0;
		fclose(f);
	}
	return !strcmp(owner, self);
}

int main(int argc, char **argv) {
	if (readlink("/proc/self/exe", self, sizeof self - 1) < 0) return 1;
	snprintf(token, sizeof token, "%s/.vscode/cli/token.json", getenv("HOME"));
	if (argc > 5 && !strcmp(argv[1], "--cli-data-dir") && !strcmp(argv[4], "user")) {
		snprintf(token, sizeof token, "%s/token.json", argv[2]);
		if (!strcmp(argv[5], "login")) {
			FILE *f = fopen(token, "w");
			return !f || fputs(self, f) < 0 || fclose(f);
		}
		puts(logged_in() ? "logged in with provider GitHub Account" : "not logged in");
		return !logged_in();
	}
	if (argc > 1 && !strcmp(argv[1], "--version")) {
		printf("code 1.0.0 (commit %s)\n", COMMIT);
		return 0;
	}
	if (argc > 2 && !strcmp(argv[1], "tunnel") && !strcmp(argv[2], "status")) {
		puts(CONNECTED && logged_in() ? "{\"tunnel\":\"Connected\"}" : "{\"tunnel\":\"Disconnected\"}");
		return 0;
	}
	/* 當成 host 常駐。有人連線＝cgroup 裡有一個 exe 在 ~/.vscode/cli/servers/ 底下的行程 */
	const char *server = getenv("FAKE_SERVER");
	if (server && !access(server, X_OK) && fork() == 0) execl(server, "node-server", "idle", (char *)0);
	for (;;) pause();
}
