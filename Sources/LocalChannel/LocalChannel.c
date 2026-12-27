#include "LocalChannel.h"
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/stat.h>
#include <sys/file.h>
#include <libproc.h>
#include <poll.h>
#include <unistd.h>
#include <string.h>
#include <arpa/inet.h>
#include <time.h>

// Только процессы того же пользователя из того же исполняемого файла.
static int trusted(int fd) {
    uid_t uid; gid_t gid;
    pid_t pid = 0;
    socklen_t length = sizeof(pid);
    if (getpeereid(fd, &uid, &gid) || uid != geteuid() ||
        getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) || pid <= 0) return 0;
    char peer[PROC_PIDPATHINFO_MAXSIZE], self[PROC_PIDPATHINFO_MAXSIZE];
    return proc_pidpath(pid, peer, sizeof(peer)) > 0 &&
           proc_pidpath(getpid(), self, sizeof(self)) > 0 && strcmp(peer, self) == 0;
}

static int setup(int fd) {
    struct timeval wait = { .tv_sec = 3 };
    int yes = 1;
    if (fd < 0) return -1;
    if (fcntl(fd, F_SETFD, FD_CLOEXEC) ||
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes)) ||
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, sizeof(wait)) ||
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &wait, sizeof(wait))) {
        close(fd);
        return -1;
    }
    return fd;
}

static int same_user(int fd) {
    uid_t uid;
    gid_t gid;
    return getpeereid(fd, &uid, &gid) == 0 && uid == geteuid();
}

static int channel(const char *path, int server, int turn_only) {
    struct sockaddr_un address = { .sun_len = sizeof(address), .sun_family = AF_UNIX };
    if (strlcpy(address.sun_path, path, sizeof(address.sun_path)) >= sizeof(address.sun_path)) return -1;
    int fd = setup(socket(AF_UNIX, SOCK_STREAM, 0));
    if (fd < 0) return -1;
    struct sockaddr *addr = (struct sockaddr *)&address;
    if (server) {
        // Удаление оставшегося после аварии сокета разрешено только владельцу блокировки.
        struct stat old;
        if (!lstat(path, &old) && (!S_ISSOCK(old.st_mode) || old.st_uid != geteuid() || unlink(path))) goto failed;
        if (bind(fd, addr, sizeof(address)) || chmod(path, 0600) || listen(fd, 4) ||
            fcntl(fd, F_SETFL, O_NONBLOCK)) goto failed;
    } else if (connect(fd, addr, sizeof(address)) || !(turn_only ? same_user(fd) : trusted(fd))) goto failed;
    return fd;
failed:
    close(fd);
    return -1;
}

int sv_listen(const char *path) { return channel(path, 1, 0); }
int sv_connect(const char *path) { return channel(path, 0, 0); }
// Второй сокет принимает только отпечаток Stop. Команды на нём не разбираются.
int sv_connect_turn(const char *path) { return channel(path, 0, 1); }
static int accept_peer(int listener, int turn_only) {
    int fd = setup(accept(listener, NULL, NULL));
    if (fd < 0) return -1;
    if (fcntl(fd, F_SETFL, 0) || !(turn_only ? same_user(fd) : trusted(fd))) { close(fd); return -1; }
    return fd;
}

int sv_accept(int listener) { return accept_peer(listener, 0); }
int sv_accept_turn(int listener) { return accept_peer(listener, 1); }

int sv_send(int fd, const void *bytes, int length) {
    uint32_t size = htonl(length);
    if (length <= 0 || length > 8192 || send(fd, &size, sizeof(size), 0) != sizeof(size)) return -1;
    return send(fd, bytes, length, 0) == length ? 0 : -1;
}

int sv_receive(int fd, void *bytes, int capacity) {
    uint32_t size;
    if (recv(fd, &size, sizeof(size), MSG_WAITALL) != sizeof(size)) return -1;
    size = ntohl(size);
    if (!size || size > capacity || recv(fd, bytes, size, MSG_WAITALL) != size) return -1;
    return (int)size;
}

int sv_input(void *bytes, int capacity) {
    struct pollfd input = { .fd = STDIN_FILENO, .events = POLLIN };
    int count = 0;
    uint64_t deadline = clock_gettime_nsec_np(CLOCK_MONOTONIC) + 500000000;
    while (count < capacity) {
        uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC);
        if (now >= deadline || poll(&input, 1, (int)((deadline - now) / 1000000)) <= 0) return -1;
        ssize_t n = read(STDIN_FILENO, (char *)bytes + count, capacity - count);
        if (!n) return count;
        if (n < 0) return -1;
        count += (int)n;
    }
    return -1;
}

#include <termios.h>
#include <signal.h>

static volatile sig_atomic_t monitor_done;
static void monitor_interrupt(int signum) { monitor_done = 1; }

// Только отдельный CLI-клиент. Возвращаем терминал в обычный режим даже при Ctrl+C.
void sv_monitor_interrupts(void) {
    signal(SIGINT, monitor_interrupt);
    signal(SIGTERM, monitor_interrupt);
    signal(SIGHUP, monitor_interrupt);
}

// Only change the controlling terminal while waiting for a key, never during IPC.
int sv_monitor_key(void) {
    if (monitor_done) return -1;
    struct termios saved, raw;
    sigset_t blocked, original;
    sigemptyset(&blocked);
    sigaddset(&blocked, SIGINT);
    sigaddset(&blocked, SIGTERM);
    sigaddset(&blocked, SIGHUP);
    sigaddset(&blocked, SIGTSTP);
    if (sigprocmask(SIG_BLOCK, &blocked, &original)) return -1;
    int result = -1;
    if (tcgetattr(STDIN_FILENO, &saved) == 0) {
        raw = saved;
        raw.c_lflag &= ~(ECHO | ICANON);
        raw.c_cc[VMIN] = 0;
        raw.c_cc[VTIME] = 2;
        if (tcsetattr(STDIN_FILENO, TCSANOW, &raw) == 0) {
            unsigned char c;
            ssize_t n = read(STDIN_FILENO, &c, 1);
            if (tcsetattr(STDIN_FILENO, TCSANOW, &saved) == 0)
                result = n < 0 ? -1 : n == 0 ? 0 : c;
        }
    }
    sigprocmask(SIG_SETMASK, &original, NULL);
    return result;
}
