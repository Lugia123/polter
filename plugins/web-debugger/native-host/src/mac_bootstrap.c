// The Chrome process never supplies a service name, socket path or proof.
#ifdef POLTER_WEB_DEBUGGER_USE_RELEASE_HEADER
#include <polter-web-debugger-release.h>
#endif
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdbool.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>
#include <dispatch/dispatch.h>
#include <pthread.h>
#include "../control/mach_control.h"

#ifndef POLTER_WEB_DEBUGGER_NATIVE_DEBUG
#define POLTER_WEB_DEBUGGER_NATIVE_DEBUG 0
#endif
#ifndef POLTER_WEB_DEBUGGER_NATIVE_ATTACH
#define POLTER_WEB_DEBUGGER_NATIVE_ATTACH 0
#endif
#ifndef POLTER_WEB_DEBUGGER_ATTACH_HOST_REQUIREMENT
#define POLTER_WEB_DEBUGGER_ATTACH_HOST_REQUIREMENT ""
#endif
#ifndef POLTER_WEB_DEBUGGER_DEBUG_HOST_REQUIREMENT
#define POLTER_WEB_DEBUGGER_DEBUG_HOST_REQUIREMENT ""
#endif
#if POLTER_WEB_DEBUGGER_NATIVE_ATTACH
#undef POLTER_WEB_DEBUGGER_HOST_REQUIREMENT
#define POLTER_WEB_DEBUGGER_HOST_REQUIREMENT POLTER_WEB_DEBUGGER_ATTACH_HOST_REQUIREMENT
#define HOST_ROLE POLTER_WEB_CONTROL_ATTACH
#elif POLTER_WEB_DEBUGGER_NATIVE_DEBUG
#undef POLTER_WEB_DEBUGGER_HOST_REQUIREMENT
#define POLTER_WEB_DEBUGGER_HOST_REQUIREMENT POLTER_WEB_DEBUGGER_DEBUG_HOST_REQUIREMENT
#define HOST_ROLE POLTER_WEB_CONTROL_DEBUG
#else
#define HOST_ROLE POLTER_WEB_CONTROL_COUNT
#endif
#include "../../platform/macos/peer_signature.c"

enum { pending = -2, failed = -1, proof_size = 32 };
static const uint64_t second = 1000000000ULL;

struct bootstrap {
    pthread_mutex_t lock;
    struct polter_web_control_client *control;
    uint64_t deadline;
    uint64_t handoff_deadline;
    atomic_int result;
    atomic_uint refs;
};

static uint64_t uptime_ns(void)
{
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

static bool live(struct bootstrap *s, uint64_t deadline)
{
    return atomic_load(&s->result) == pending && uptime_ns() < deadline;
}

static bool control_live(struct bootstrap *s, uint64_t deadline)
{
    if (!live(s, deadline)) return false;
    struct polter_web_control_message unexpected;
    pthread_mutex_lock(&s->lock);
    const bool active = s->control && polter_web_control_poll(s->control, &unexpected) == 0;
    pthread_mutex_unlock(&s->lock);
    return active && live(s, deadline);
}

static void release(struct bootstrap *s)
{
    if (atomic_fetch_sub(&s->refs, 1) == 1) {
        pthread_mutex_destroy(&s->lock);
        free(s);
    }
}

static bool wait_fd(struct bootstrap *s, int fd, short events, uint64_t deadline)
{
    while (control_live(s, deadline)) {
        struct pollfd descriptor = {.fd = fd, .events = events};
        // Check cancellation and the absolute deadline even on silent sockets.
        int n = poll(&descriptor, 1, 10);
        if (n > 0) return control_live(s, deadline) && (descriptor.revents & events) != 0;
        if (n < 0 && errno != EINTR) return false;
    }
    return false;
}

static bool transfer(struct bootstrap *s, int fd, bool output, void *bytes,
                     size_t length, uint64_t deadline)
{
    char *cursor = bytes;
    while (length && wait_fd(s, fd, output ? POLLOUT : POLLIN, deadline)) {
        ssize_t n = output ? send(fd, cursor, length, 0) : recv(fd, cursor, length, 0);
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) continue;
        if (n <= 0) return false;
        cursor += n;
        length -= (size_t)n;
    }
    return length == 0 && control_live(s, deadline);
}

static bool equal_proof(const unsigned char *a, const unsigned char *b)
{
    volatile unsigned char difference = 0;
    for (size_t i = 0; i < proof_size; i++) difference |= a[i] ^ b[i];
    return difference == 0;
}

static bool receive_proofs(struct bootstrap *s, int fd,
                           const struct polter_web_control_message *reply, uint64_t deadline)
{
    const unsigned char *app = reply->app_proof;
    const unsigned char *host = reply->host_proof;
    const unsigned char zero[proof_size] = {0};
    if (equal_proof(app, host) || equal_proof(app, zero) || equal_proof(host, zero))
        return false;

    unsigned char incoming[proof_size];
    bool matches = transfer(s, fd, false, incoming, sizeof incoming, deadline) &&
                   equal_proof(incoming, app);
    volatile unsigned char *clear = incoming;
    for (size_t i = 0; i < sizeof incoming; i++) clear[i] = 0;
    if (!matches) return false;
    unsigned char ack = 0;
    return transfer(s, fd, true, (void *)host, proof_size, deadline) &&
           transfer(s, fd, false, &ack, sizeof ack, deadline) && ack == 1;
}

static int connect_selected(struct bootstrap *s, const struct polter_web_control_message *reply)
{
    if (!control_live(s, s->deadline) || reply->operation != POLTER_WEB_CONTROL_SELECTED ||
        reply->role != HOST_ROLE || reply->deadline_uptime_ns != s->deadline || reply->ok != 1)
        return failed;
    const char *path = reply->socket_path;
    if (!memchr(path, 0, sizeof reply->socket_path)) return failed;
    struct sockaddr_un address = {.sun_family = AF_UNIX};
    if (path[0] != '/' || strlen(path) >= sizeof address.sun_path) return failed;
    memcpy(address.sun_path, path, strlen(path) + 1);
    address.sun_len = (uint8_t)(offsetof(struct sockaddr_un, sun_path) + strlen(path) + 1);

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return failed;
    int flags = fcntl(fd, F_GETFL);
    const int on = 1;
    if (flags < 0 || fcntl(fd, F_SETFD, FD_CLOEXEC) < 0 ||
        fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0 ||
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on) != 0)
        goto rejected;

    const uint64_t one_second = uptime_ns() + second;
    const uint64_t deadline = one_second < s->deadline ? one_second : s->deadline;
    s->handoff_deadline = deadline;
    if (!control_live(s, deadline)) goto rejected;
    if (connect(fd, (const struct sockaddr *)&address, address.sun_len) != 0) {
        if (errno != EINPROGRESS || !wait_fd(s, fd, POLLOUT, deadline)) goto rejected;
        int error = 0;
        socklen_t size = sizeof error;
        if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) != 0 || error != 0) goto rejected;
    }
    // Security.framework need not yield to cancellation. This worker owns
    // the FD until it finishes; the host caller never waits for the callback
    // on cancel or exit. Recheck the deadline before consuming any proof.
    if (!control_live(s, deadline) ||
        polter_web_debugger_check_peer_signature(fd, POLTER_WEB_DEBUGGER_PEER_APP) !=
            POLTER_WEB_DEBUGGER_SIGNATURE_MATCHED ||
        !control_live(s, deadline) || !receive_proofs(s, fd, reply, deadline) ||
        fcntl(fd, F_SETFL, flags) != 0 || !control_live(s, deadline))
        goto rejected;
    return fd;

rejected:
    close(fd);
    return failed;
}

static void await_selection(struct bootstrap *s)
{
    int fd = failed;
    while (live(s, s->deadline)) {
        struct polter_web_control_message reply;
        pthread_mutex_lock(&s->lock);
        const int result = s->control ? polter_web_control_poll(s->control, &reply) : -1;
        pthread_mutex_unlock(&s->lock);
        if (result < 0) break;
        if (result > 0) {
            fd = connect_selected(s, &reply);
            break;
        }
        const struct timespec interval = {.tv_nsec = 10000000L};
        nanosleep(&interval, NULL);
    }
    int expected = pending;
    if (!atomic_compare_exchange_strong(&s->result, &expected, fd) && fd >= 0) close(fd);
    release(s);
}

// The caller and proof worker each own one reference. Cancellation closes
// the control receive right even if the worker is in Security.framework.
struct bootstrap *polter_web_debugger_bootstrap_begin(uint64_t deadline)
{
    const char app[] = POLTER_WEB_DEBUGGER_APP_REQUIREMENT;
    const char host[] = POLTER_WEB_DEBUGGER_HOST_REQUIREMENT;
    if (!app[0] || !host[0] || strcmp(app, host) == 0 || deadline <= uptime_ns()) return NULL;

    struct bootstrap *s = calloc(1, sizeof *s);
    if (!s) return NULL;
    if (pthread_mutex_init(&s->lock, NULL) != 0) { free(s); return NULL; }
    s->deadline = deadline;
    atomic_init(&s->result, pending);
    atomic_init(&s->refs, 1);
    s->control = polter_web_control_open_host();
    const struct polter_web_control_message message = {
        .version = POLTER_WEB_CONTROL_VERSION,
        .operation = POLTER_WEB_CONTROL_SELECT,
        .role = HOST_ROLE,
        .deadline_uptime_ns = deadline,
    };
    if (!s->control || polter_web_control_send(s->control, &message) != 1) {
        if (s->control) polter_web_control_close(s->control);
        release(s);
        return NULL;
    }
    atomic_fetch_add(&s->refs, 1);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ await_selection(s); });
    return s;
}

int polter_web_debugger_bootstrap_poll(struct bootstrap *s)
{
    int fd = atomic_load(&s->result);
    if (fd < 0) return fd;
    fd = atomic_exchange(&s->result, failed);
    if (fd >= 0 && uptime_ns() >= s->handoff_deadline) {
        close(fd);
        return failed;
    }
    return fd;
}

void polter_web_debugger_bootstrap_finish(struct bootstrap *s)
{
    int fd = atomic_exchange(&s->result, failed);
    if (fd >= 0) close(fd);
    pthread_mutex_lock(&s->lock);
    polter_web_control_close(s->control);
    s->control = NULL;
    pthread_mutex_unlock(&s->lock);
    release(s);
}
