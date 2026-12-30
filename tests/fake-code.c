/* 測試用的假 VS Code CLI：只實作 update-cli.sh 與 tunnel-state.sh 會用到的行為。
 * 編譯時用 -DCOMMIT、-DCONNECTED 決定版本與「連不連得上」。 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv) {
	if (argc > 1 && !strcmp(argv[1], "--version")) {
		printf("code 1.0.0 (commit %s)\n", COMMIT);
		return 0;
	}
	if (argc > 2 && !strcmp(argv[1], "tunnel") && !strcmp(argv[2], "status")) {
		puts(CONNECTED ? "{\"tunnel\":\"Connected\"}" : "{\"tunnel\":\"Disconnected\"}");
		return 0;
	}
	/* 當成 host 常駐。有人連線＝cgroup 裡有一個 exe 在 ~/.vscode/cli/servers/ 底下的行程 */
	const char *server = getenv("FAKE_SERVER");
	if (server && !access(server, X_OK) && fork() == 0) execl(server, "node-server", "idle", (char *)0);
	for (;;) pause();
}
