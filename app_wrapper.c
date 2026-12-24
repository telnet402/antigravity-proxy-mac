/**
 * antigravity-proxy-mac — 通用原生 Mach-O 启动器 (App Wrapper)
 *
 * 作用：替换应用包内的主入口二进制（原程序备份为 <Name>.real），
 *       在 Dock / Spotlight / Finder 直接打开应用时，自动读取代理配置、
 *       设置代理环境变量与 DYLD_INSERT_LIBRARIES，再通过 execv 拉起原程序。
 *       （直接 execv 不会经过 LaunchServices 二次过滤，可完整保留 DYLD_* 注入）
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <limits.h>
#include <pwd.h>
#include <mach-o/dyld.h>

typedef struct {
    char type[16];
    char host[256];
    int  port;
} WrapperConfig;

static const char *get_home_dir(void) {
    const char *home = getenv("HOME");
    if (home && home[0] != '\0') return home;
    struct passwd *pw = getpwuid(getuid());
    return pw ? pw->pw_dir : "/tmp";
}

static void extract_json_str(const char *line, const char *key,
                             char *out, size_t out_size) {
    char *pos = strstr(line, key);
    if (!pos) return;
    char *colon = strchr(pos + strlen(key), ':');
    if (!colon) return;
    char *start = strchr(colon, '"');
    if (!start) return;
    start++;
    char *end = strchr(start, '"');
    if (!end) return;
    size_t len = (size_t)(end - start);
    if (len > 0 && len < out_size) {
        memcpy(out, start, len);
        out[len] = '\0';
    }
}

static void load_wrapper_config(WrapperConfig *cfg, const char *home) {
    strncpy(cfg->type, "socks5", sizeof(cfg->type) - 1);
    strncpy(cfg->host, "127.0.0.1", sizeof(cfg->host) - 1);
    cfg->port = 7890;

    char cfg_path[PATH_MAX];
    snprintf(cfg_path, sizeof(cfg_path),
             "%s/Library/Application Support/antigravity-proxy/config.json", home);

    FILE *fp = fopen(cfg_path, "r");
    if (fp) {
        char line[512];
        while (fgets(line, sizeof(line), fp)) {
            extract_json_str(line, "\"type\"", cfg->type, sizeof(cfg->type));
            extract_json_str(line, "\"host\"", cfg->host, sizeof(cfg->host));
            char *port_pos = strstr(line, "\"port\"");
            if (port_pos) {
                char *colon = strchr(port_pos + 6, ':');
                if (colon) {
                    int p = atoi(colon + 1);
                    if (p > 0 && p <= 65535) cfg->port = p;
                }
            }
        }
        fclose(fp);
    }

    const char *env_type = getenv("AGY_PROXY_TYPE");
    const char *env_host = getenv("AGY_PROXY_HOST");
    const char *env_port = getenv("AGY_PROXY_PORT");
    if (env_type && env_type[0]) {
        strncpy(cfg->type, env_type, sizeof(cfg->type) - 1);
        cfg->type[sizeof(cfg->type) - 1] = '\0';
    }
    if (env_host && env_host[0]) {
        strncpy(cfg->host, env_host, sizeof(cfg->host) - 1);
        cfg->host[sizeof(cfg->host) - 1] = '\0';
    }
    if (env_port && env_port[0]) {
        int p = atoi(env_port);
        if (p > 0 && p <= 65535) cfg->port = p;
    }
}

static int is_electron_or_chromium_app(const char *exec_name) {
    return (strcmp(exec_name, "Electron") == 0 ||
            strcmp(exec_name, "Antigravity") == 0);
}

int main(int argc, char *argv[]) {
    char raw_path[PATH_MAX];
    uint32_t size = sizeof(raw_path);
    if (_NSGetExecutablePath(raw_path, &size) != 0) {
        fprintf(stderr, "[antigravity-proxy] 无法获取可执行文件路径\n");
        return 1;
    }

    char self_path[PATH_MAX];
    if (!realpath(raw_path, self_path)) {
        strncpy(self_path, raw_path, sizeof(self_path) - 1);
        self_path[sizeof(self_path) - 1] = '\0';
    }

    char real_path[PATH_MAX];
    snprintf(real_path, sizeof(real_path), "%s.real", self_path);
    if (access(real_path, X_OK) != 0) {
        fprintf(stderr, "[antigravity-proxy] 未找到真实二进制: %s\n", real_path);
        return 1;
    }

    const char *home = get_home_dir();
    WrapperConfig cfg;
    load_wrapper_config(&cfg, home);

    char proxy_url[320];
    char http_url[320];
    char port_str[16];
    snprintf(proxy_url, sizeof(proxy_url), "%s://%s:%d", cfg.type, cfg.host, cfg.port);
    snprintf(http_url, sizeof(http_url), "http://%s:%d", cfg.host, cfg.port);
    snprintf(port_str, sizeof(port_str), "%d", cfg.port);

    /* 设置标准代理环境变量 */
    setenv("ALL_PROXY", proxy_url, 1);
    setenv("all_proxy", proxy_url, 1);
    setenv("HTTP_PROXY", http_url, 1);
    setenv("http_proxy", http_url, 1);
    setenv("HTTPS_PROXY", http_url, 1);
    setenv("https_proxy", http_url, 1);
    setenv("GRPC_PROXY", proxy_url, 1);
    setenv("grpc_proxy", proxy_url, 1);
    setenv("NO_PROXY", "localhost,127.0.0.1,::1", 1);
    setenv("no_proxy", "localhost,127.0.0.1,::1", 1);
    setenv("NODE_TLS_REJECT_UNAUTHORIZED", "0", 1);

    /* 设置 Hook dylib 环境变量 */
    char dylib_path[PATH_MAX];
    snprintf(dylib_path, sizeof(dylib_path),
             "%s/Library/Application Support/antigravity-proxy/antigravity_proxy.dylib",
             home);
    if (access(dylib_path, R_OK) == 0) {
        setenv("DYLD_INSERT_LIBRARIES", dylib_path, 1);
        setenv("AGY_PROXY_TYPE", cfg.type, 1);
        setenv("AGY_PROXY_HOST", cfg.host, 1);
        setenv("AGY_PROXY_PORT", port_str, 1);
    }

    /* 获取可执行文件 basename */
    const char *base = strrchr(self_path, '/');
    base = base ? (base + 1) : self_path;

    /* 若为 Electron/Chromium 类应用且未传 --proxy-server，自动追加代理参数 */
    if (is_electron_or_chromium_app(base)) {
        int has_proxy_arg = 0;
        for (int i = 1; i < argc; i++) {
            if (strncmp(argv[i], "--proxy-server=", 15) == 0) {
                has_proxy_arg = 1;
                break;
            }
        }
        if (!has_proxy_arg) {
            char proxy_arg[360];
            snprintf(proxy_arg, sizeof(proxy_arg), "--proxy-server=%s", proxy_url);

            char **new_argv = (char **)malloc(sizeof(char *) * (size_t)(argc + 3));
            if (new_argv) {
                for (int i = 0; i < argc; i++) new_argv[i] = argv[i];
                new_argv[argc]     = proxy_arg;
                new_argv[argc + 1] = "--proxy-bypass-list=localhost;127.0.0.1;::1";
                new_argv[argc + 2] = NULL;
                execv(real_path, new_argv);
                free(new_argv);
            }
        }
    }

    execv(real_path, argv);
    perror("[antigravity-proxy] execv 失败");
    return 1;
}
