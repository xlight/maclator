// Maclator 的外壳启动器：一个极小的 AppKit 程序，唯一职责是“把 maclator 拉起来并盯住它”。
//
// 为什么需要它，而不是让系统直接打开 arm64 原包：见 design D13。极简地说，只有宿主架构的
// 外壳被 LaunchServices 打开时，系统才把进程归属到外壳条目，arm64 原包才不会被画上
// “不能在本机执行”的覆盖层。
//
// 它必须自己活着直到 maclator 退出（D26）：只有这样才能同时做到
//   1) 把 maclator 的 stdout/stderr 接进日志；
//   2) maclator 启动失败时弹窗，而不是静默退出；
//   3) 应用运行期间 Dock 上一直是带角标的外壳图标。
// 所以这里用 fork/exec + waitpid，而不是 exec 把自己替换掉。
//
// 配置全部从外壳自己的 Info.plist 读（D16），不读 ~/.maclator/state.json：
// 状态文件坏了、版本不兼容、被别人改过，都不该让用户的应用打不开。

#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>

#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <signal.h>
#include <spawn.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char **environ;

static pid_t g_child = 0;

// Info.plist 里的键。名字统一带 Maclator 前缀，避免和原应用自己的键撞上。
static NSString *const kKeyTarget   = @"MaclatorTargetApp";   // 受管存储里的原包路径
static NSString *const kKeyBinary   = @"MaclatorBinary";      // maclator 的绝对路径（不走 PATH）
static NSString *const kKeySysroot  = @"MaclatorSysroot";     // 可为空
static NSString *const kKeyDyld     = @"MaclatorDyld";        // 可为空，空则用宿主 /usr/lib/dyld
static NSString *const kKeyLogBase  = @"MaclatorLogBase";     // 日志文件基名（与 bundle id 无关）

// ~/.maclator 必须和 installer-tool.sh 指向同一个地方。NSHomeDirectory() 会**忽略** $HOME
// （实测：HOME=/tmp/x 时它仍返回 /Users/xlight），而工具侧用的是 $HOME，两边会不一致。
// 所以优先认 $HOME，没有才退回 NSHomeDirectory()。
static NSString *user_home(void) {
    const char *home = getenv("HOME");
    if (home && *home) return [NSString stringWithUTF8String:home];
    return NSHomeDirectory();
}

static NSString *log_directory(void) {
    return [user_home() stringByAppendingPathComponent:@".maclator/logs"];
}

// 每次启动一个独立日志文件：同一应用并发启动时互不覆盖（D14）。基名由安装器用原包路径的
// 哈希算出，所以不依赖 bundle id（D24）。
static NSString *log_path_for(NSString *base) {
    time_t now = time(NULL);
    struct tm tm;
    localtime_r(&now, &tm);
    char stamp[32];
    strftime(stamp, sizeof stamp, "%Y%m%d-%H%M%S", &tm);
    NSString *name = [NSString stringWithFormat:@"%@-%s-%d.log", base, stamp, (int)getpid()];
    return [log_directory() stringByAppendingPathComponent:name];
}

// 日志保留（D14）：每次启动一个新文件，不清理就会无限增长。策略两条：
//   1. 同一个应用只留最近 kMaxLogsPerApp 个；
//   2. 整个 logs/ 目录超上限时，从最旧的开始删（含其它应用的日志——目的是“别让磁盘被吃光”）。
// 必须在**新日志文件创建之后**调用，并且跳过它，避免删到正在写的那个；
// 任何失败都只是“没清成”，不能阻止启动（与 D14 “写失败不阻止启动”同原则）。
static const int kMaxLogsPerApp = 5;
static const unsigned long long kMaxLogDirBytes = 200ull * 1024 * 1024;

static void prune_logs(NSString *base, NSString *skipPath) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = log_directory();
    NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:dir error:NULL];
    if (names.count == 0) return;

    NSMutableArray<NSDictionary *> *all = [NSMutableArray array];
    for (NSString *name in names) {
        if (![name hasSuffix:@".log"]) continue;
        NSString *full = [dir stringByAppendingPathComponent:name];
        NSDictionary *attrs = [fm attributesOfItemAtPath:full error:NULL];
        if (!attrs) continue;
        [all addObject:@{
            @"path": full,
            @"mtime": attrs[NSFileModificationDate] ?: [NSDate date],
            @"size": attrs[NSFileSize] ?: @(0),
        }];
    }
    if (all.count == 0) return;

    // 1) 按应用裁剪：新的在前，只留前 kMaxLogsPerApp 个。
    NSString *prefix = [base stringByAppendingString:@"-"];
    NSMutableArray<NSDictionary *> *mine = [NSMutableArray array];
    for (NSDictionary *d in all) {
        NSString *p = d[@"path"];
        if ([p.lastPathComponent hasPrefix:prefix]) [mine addObject:d];
    }
    [mine sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [b[@"mtime"] compare:a[@"mtime"]];
    }];
    for (NSUInteger i = (NSUInteger)kMaxLogsPerApp; i < mine.count; i++) {
        NSDictionary *entry = [mine objectAtIndex:i];
        NSString *p = [entry objectForKey:@"path"];
        if (skipPath && [p isEqualToString:skipPath]) continue;
        [fm removeItemAtPath:p error:NULL];
    }

    // 2) 目录总量兼底。
    unsigned long long total = 0;
    for (NSDictionary *d in all) total += [d[@"size"] unsignedLongLongValue];
    if (total <= kMaxLogDirBytes) return;

    [all sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"mtime"] compare:b[@"mtime"]];   // 最旧的在前
    }];
    for (NSDictionary *d in all) {
        if (total <= kMaxLogDirBytes) break;
        NSString *p = [d objectForKey:@"path"];
        if (skipPath && [p isEqualToString:skipPath]) continue;
        if ([fm removeItemAtPath:p error:NULL]) total -= [[d objectForKey:@"size"] unsignedLongLongValue];
    }
}

// 失败必须看得见（D19）。外壳自己不会出现在终端里，所以除了弹窗没有别的办法通知用户。
static void report_failure(NSString *title, NSString *body) {
    NSApplication *app = [NSApplication sharedApplication];
    // 用 regular 策略：应用运行期间 Dock 上要保持带角标的外壳图标（D5/D13）。
    [app setActivationPolicy:NSApplicationActivationPolicyRegular];
    [app activateIgnoringOtherApps:YES];

    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = title;
    alert.informativeText = body;
    [alert addButtonWithTitle:@"好"];
    [alert runModal];
}

// 外壳被强制退出时，maclator 不能变成看不见的孤儿进程（D26）。收到终止请求就先带走整个
// 子进程组，再退出。
//
// 只 killpg 不够：Chromium 一类应用的 helper 会自己调 setpgid 换进程组（沙箱要求），
// 它们已经不在 maclator 的进程组里，killpg 够不着。实测：kill -TERM 外壳后两个
// chrome_crashpad_handler 与一个 Chromium Helper 存活。所以这里**在杀之前**先把 maclator
// 的所有后代 pid 记下来（死后它们会被 reparent 到 launchd，就查不到了），然后逐个收。
static void collect_descendants(pid_t root, NSMutableArray<NSNumber *> *out, int depth) {
    if (depth > 8 || root <= 0) return;
    size_t need = proc_listchildpids(root, NULL, 0);
    if (need == 0) return;
    pid_t *buf = calloc(need, sizeof(pid_t));
    if (!buf) return;
    ssize_t got = proc_listchildpids(root, buf, need);
    for (ssize_t i = 0; i < got; i++) {
        pid_t c = buf[i];
        if (c <= 0) continue;
        [out addObject:@(c)];
        collect_descendants(c, out, depth + 1);
    }
    free(buf);
}

// 受管包路径与 maclator 绝对路径：终止时用来匹配“游离在外”的 helper（见 kill_stray_guest_processes）。
static NSString *g_target_path = nil;
static NSString *g_binary_path = nil;

// 兜底清理：chrome_crashpad_handler 一类 helper 会 double-fork 成 ppid=1、自成进程组，
// 既不是我们的后代、也不在任何拿得到的进程组里，只能靠命令行匹配。
//
// 代价说清楚：若用户同时开了**同一个应用**的两个实例，这里会把另一个实例的 helper 一起收掉。
// 两害相权：残留的孤儿会一直占着 CPU 且用户再也管不到它们（Dock 图标随外壳消失），
// 比“多收一个 helper”严重，所以接受这个误差。
static void kill_stray_guest_processes(void) {
    if (g_binary_path.length == 0 || g_target_path.length == 0) return;
    FILE *fp = popen("/bin/ps -ax -o pid=,command=", "r");
    if (!fp) return;

    char line[8192];
    NSMutableArray<NSNumber *> *pids = [NSMutableArray array];
    while (fgets(line, sizeof line, fp)) {
        // 两个条件都要命中，避免误伤同名但无关的命令行
        if (!strstr(line, g_binary_path.fileSystemRepresentation)) continue;
        if (!strstr(line, g_target_path.fileSystemRepresentation)) continue;
        int pid = atoi(line);
        if (pid > 0 && pid != getpid()) [pids addObject:@(pid)];
    }
    pclose(fp);

    for (NSNumber *n in pids) kill((pid_t)n.intValue, SIGTERM);
    usleep(300 * 1000);
    for (NSNumber *n in pids) {
        pid_t p = (pid_t)n.intValue;
        if (kill(p, 0) == 0) kill(p, SIGKILL);
    }
}

// 把 maclator 及其所有后代收掉。可重入：重复调用时 g_child 已置 0，后代已死。
static void terminate_child(void) {
    if (g_child <= 0) return;
    pid_t child = g_child;

    NSMutableArray<NSNumber *> *desc = [NSMutableArray array];
    collect_descendants(child, desc, 0);

    // 1) 先温和地收整个进程组（maclator 自己 + 还在组里的 helper）
    killpg(child, SIGTERM);
    for (int i = 0; i < 40; i++) {          // 最多等 2 秒
        int status = 0;
        if (waitpid(child, &status, WNOHANG) == child) break;
        usleep(50 * 1000);
    }

    // 2) 再逐个收后代：它们可能已自换进程组，killpg 够不着
    for (NSNumber *n in desc) {
        pid_t p = (pid_t)n.intValue;
        if (kill(p, 0) == 0) kill(p, SIGTERM);
    }
    usleep(300 * 1000);
    for (NSNumber *n in desc) {
        pid_t p = (pid_t)n.intValue;
        if (kill(p, 0) == 0) kill(p, SIGKILL);
    }

    // 3) 还有一层：chrome_crashpad_handler 一类 helper 会 double-fork 成 ppid=1、自成进程组，
    //    既不是我们的后代、也不在任何我们拿得到的进程组里。只能按命令行匹配兜底。
    kill_stray_guest_processes();

    // 4) 最后确认 maclator 自己也走了
    killpg(child, SIGKILL);
    int status = 0;
    waitpid(child, &status, 0);
    g_child = 0;
}

// 信号处理函数只做一件事：置标志。真正的收尾在主流程里做（信号处理函数里调
// proc_listchildpids / kill 不够安全，而且会把状态搞乱）。
static volatile sig_atomic_t g_terminate = 0;
static void on_terminate(int sig) {
    (void)sig;
    g_terminate = 1;
}


static void write_all(int fd, const char *text) {
    size_t len = strlen(text);
    while (len > 0) {
        ssize_t n = write(fd, text, len);
        if (n <= 0) return;
        text += n;
        len -= (size_t)n;
    }
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSBundle *bundle = [NSBundle mainBundle];
        NSString *target  = [bundle objectForInfoDictionaryKey:kKeyTarget];
        NSString *binary  = [bundle objectForInfoDictionaryKey:kKeyBinary];
        NSString *sysroot = [bundle objectForInfoDictionaryKey:kKeySysroot];
        NSString *dyld    = [bundle objectForInfoDictionaryKey:kKeyDyld];
        NSString *logbase = [bundle objectForInfoDictionaryKey:kKeyLogBase];

        // 终止时用来识别游离 helper（见 kill_stray_guest_processes）。
        g_target_path = target;
        g_binary_path = binary;

        if (target.length == 0 || binary.length == 0) {
            report_failure(@"这个外壳没有配置好",
                           @"缺少原应用或 maclator 的路径。请用 Maclator Installer 重新安装这个应用。");
            return 1;
        }
        if (logbase.length == 0) logbase = @"maclator";

        // 日志目录不可写不能阻止启动（D14）：失败就退化成“没有日志”，继续跑。
        [[NSFileManager defaultManager] createDirectoryAtPath:log_directory()
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:NULL];
        NSString *logPath = log_path_for(logbase);
        int logfd = open(logPath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND, 0644);
        prune_logs(logbase, logPath);

        // 参数卫生（D20）：访达可能追加 -psn_0_<pid>，不能把它转给 guest。
        NSMutableArray<NSString *> *forwarded = [NSMutableArray array];
        for (int i = 1; i < argc; i++) {
            if (strncmp(argv[i], "-psn_", 5) == 0) continue;
            [forwarded addObject:[NSString stringWithUTF8String:argv[i]] ?: @""];
        }

        // maclator 必须存在且可执行；缺失时说清楚去哪儿装，而不是无声退出（D19）。
        if (access(binary.fileSystemRepresentation, X_OK) != 0) {
            NSString *body = [NSString stringWithFormat:
                @"找不到可执行的 maclator：\n%@\n\n请先安装 maclator（scripts/install.sh 会装到 ~/bin）。",
                binary];
            if (logfd >= 0) {
                write_all(logfd, [[NSString stringWithFormat:@"maclator not found: %@\n", binary] UTF8String]);
                close(logfd);
            }
            report_failure(@"无法启动：maclator 缺失", body);
            return 1;
        }

        // 组装 argv：maclator [--sysroot D] [--dyld P] <原包路径> [用户参数...]
        // 传包路径而不是可执行文件路径，才能触发 app-launch 的 Chromium 自动判定（D6）。
        NSMutableArray<NSString *> *args = [NSMutableArray arrayWithObject:binary];
        if (sysroot.length > 0) {
            [args addObject:@"--sysroot"];
            [args addObject:sysroot];
        }
        if (dyld.length > 0) {
            [args addObject:@"--dyld"];
            [args addObject:dyld];
        }
        [args addObject:target];
        [args addObjectsFromArray:forwarded];

        char **child_argv = calloc(args.count + 1, sizeof(char *));
        if (!child_argv) {
            if (logfd >= 0) close(logfd);
            report_failure(@"无法启动", @"内存不足。");
            return 1;
        }
        for (NSUInteger i = 0; i < args.count; i++) {
            child_argv[i] = strdup(args[i].UTF8String ?: "");
        }

        if (logfd >= 0) {
            char header[2048];
            time_t now = time(NULL);
            struct tm tm;
            localtime_r(&now, &tm);
            char stamp[32];
            strftime(stamp, sizeof stamp, "%Y-%m-%d %H:%M:%S", &tm);
            snprintf(header, sizeof header, "=== %s\n    %s\n    %s\n\n", stamp,
                     target.fileSystemRepresentation,
                     [[args componentsJoinedByString:@" "] UTF8String]);
            write_all(logfd, header);
        }

        posix_spawn_file_actions_t actions;
        posix_spawn_file_actions_init(&actions);
        if (logfd >= 0) {
            // 子进程的 stdout/stderr 直接落到日志，且和头信息共用一个偏移。
            posix_spawn_file_actions_adddup2(&actions, logfd, STDOUT_FILENO);
            posix_spawn_file_actions_adddup2(&actions, logfd, STDERR_FILENO);
        }

        // 让 maclator 自成进程组：这样外壳被终止时可以整组带走（含它重新拉起的 guest 子进程）。
        posix_spawnattr_t attr;
        posix_spawnattr_init(&attr);
        posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP);
        posix_spawnattr_setpgroup(&attr, 0);

        // 必须用 sigaction 且 sa_flags = 0：signal() 在 macOS/Linux 上等价于带 SA_RESTART，
        // 那样 waitpid 会被自动重启、永远不返回 EINTR，下面的终止检查就成了死代码
        // （实测：装了终止处理后 kill -TERM 外壳依然毫无反应）。
        struct sigaction sa;
        memset(&sa, 0, sizeof sa);
        sa.sa_handler = on_terminate;
        sigemptyset(&sa.sa_mask);
        sa.sa_flags = 0;
        sigaction(SIGTERM, &sa, NULL);
        sigaction(SIGINT, &sa, NULL);
        sigaction(SIGHUP, &sa, NULL);
        signal(SIGPIPE, SIG_IGN);

        pid_t pid = 0;
        int rc = posix_spawn(&pid, binary.fileSystemRepresentation, &actions, &attr,
                             child_argv, environ);
        posix_spawnattr_destroy(&attr);
        posix_spawn_file_actions_destroy(&actions);
        for (NSUInteger i = 0; i < args.count; i++) free(child_argv[i]);
        free(child_argv);
        if (logfd >= 0) close(logfd);

        if (rc != 0) {
            report_failure(@"无法启动 maclator",
                           [NSString stringWithFormat:@"posix_spawn 失败（errno %d：%s）。", rc, strerror(rc)]);
            return 1;
        }

        g_child = pid;
        int status = 0;
        for (;;) {
            pid_t w = waitpid(pid, &status, WNOHANG);
            if (w == pid) break;
            if (w < 0 && errno == ECHILD) break;
            // 收到终止请求：走完整的收尾（进程组 + 后代 + 游离 helper），不再继续等。
            if (g_terminate) { terminate_child(); _exit(0); }
            usleep(50 * 1000);   // 20 次/秒轮询，即使 SA_RESTART 也能及时响应
        }
        g_child = 0;

        // maclator 正常结束一律返回 0（包括 guest 自己崩溃），所以非零只可能是它自己没能
        // 把应用拉起来（D19）。这种情况必须弹窗，否则用户只看到“双击了没反应”。
        if (WIFEXITED(status) && WEXITSTATUS(status) == 0) return 0;
        if (WIFSIGNALED(status)) return 0;   // 我们主动杀掉它（用户退出外壳），不是错误

        int code = WIFEXITED(status) ? WEXITSTATUS(status) : -1;
        report_failure(@"应用没能启动",
                       [NSString stringWithFormat:
                           @"maclator 以退出码 %d 结束。\n\n日志：%@\n\n"
                           @"常见原因：guest 用户态（sysroot）缺失或版本不符、应用包不完整。",
                           code, logPath]);
        return code == 0 ? 1 : code;
    }
}
