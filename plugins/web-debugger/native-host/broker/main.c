// Single-login-session rendezvous for the independent Web Debugger hosts.
#include "../control/mach_internal.h"
#include <dispatch/dispatch.h>
#include <servers/bootstrap.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <time.h>

#ifndef POLTER_WEB_DEBUGGER_APP_REQUIREMENT
#define POLTER_WEB_DEBUGGER_APP_REQUIREMENT ""
#endif
#ifndef POLTER_WEB_DEBUGGER_HOST_REQUIREMENT
#define POLTER_WEB_DEBUGGER_HOST_REQUIREMENT ""
#endif
#ifndef POLTER_WEB_DEBUGGER_DEBUG_HOST_REQUIREMENT
#define POLTER_WEB_DEBUGGER_DEBUG_HOST_REQUIREMENT ""
#endif
#ifndef POLTER_WEB_DEBUGGER_ATTACH_HOST_REQUIREMENT
#define POLTER_WEB_DEBUGGER_ATTACH_HOST_REQUIREMENT ""
#endif
enum { proof_size = 32, peer_limit = 24, auth_limit = 6 };
_Static_assert(sizeof(audit_token_t) == 32, "Unexpected audit token ABI");
static const uint64_t approval_ns = 30ULL * NSEC_PER_SEC;

enum role { app_role, count_role, debug_role, attach_role, broker_role, role_count };
_Static_assert((int)count_role == POLTER_WEB_CONTROL_COUNT && (int)debug_role == POLTER_WEB_CONTROL_DEBUG &&
               (int)attach_role == POLTER_WEB_CONTROL_ATTACH, "Role enum mismatch");
static const char *const role_requirements[role_count] = {
    [app_role] = POLTER_WEB_DEBUGGER_APP_REQUIREMENT,
    [count_role] = POLTER_WEB_DEBUGGER_HOST_REQUIREMENT,
    [debug_role] = POLTER_WEB_DEBUGGER_DEBUG_HOST_REQUIREMENT,
    [attach_role] = POLTER_WEB_DEBUGGER_ATTACH_HOST_REQUIREMENT,
    [broker_role] = POLTER_WEB_DEBUGGER_BROKER_REQUIREMENT,
};

struct peer {
    uint64_t serial;
    mach_port_t port;
    bool app_channel;
    audit_token_t token;
    enum role role;
    uint64_t last_generation;
    uint64_t generation;
    char socket_path[sizeof(((struct sockaddr_un *)0)->sun_path)];
};

enum phase { vacant, offered, selected, delivered };
struct selection {
    enum phase phase;
    uint64_t deadline;
    uint64_t host_serial;
    uint64_t app_serial;
    uint64_t generation;
    enum role role;
    audit_token_t host_token;

    unsigned char request[proof_size];
    unsigned char app_proof[proof_size];
    unsigned char host_proof[proof_size];
};

static struct peer peers[peer_limit];
static struct selection grant;
static uint64_t next_serial;
static unsigned active_auth;
static struct polter_mach_session session;
static SecRequirementRef requirements[role_count];
static mach_port_t app_service;
static mach_port_t host_service;
static mach_port_t services;

static uint64_t uptime(void)
{
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

static struct peer *find_peer(uint64_t serial)
{
    if (serial == 0) return NULL;
    for (size_t i = 0; i < peer_limit; i++) {
        if (peers[i].serial == serial) return &peers[i];
    }
    return NULL;
}

static bool reply(struct peer *peer, struct polter_web_control_message message)
{
    message.version = POLTER_WEB_CONTROL_VERSION;
    return polter_mach_send(peer->port, MACH_PORT_NULL, &message);
}

static bool reply_status(struct peer *peer, uint32_t operation, bool ok)
{
    return reply(peer, (struct polter_web_control_message){
        .operation = POLTER_WEB_CONTROL_STATUS, .reply_to = operation, .ok = ok,
    });
}

static bool valid_generation(const struct polter_web_control_message *message,
                             uint64_t expected)
{
    return expected != 0 && message->generation == expected;
}

static bool same_request(const struct polter_web_control_message *message)
{
    return memcmp(message->request, grant.request, proof_size) == 0;
}

static void notify(struct peer *peer, uint32_t op)
{
    struct polter_web_control_message message = {
        .operation = op,
        .generation = peer->generation,
    };
    memcpy(message.request, grant.request, proof_size);
    if (op == POLTER_WEB_CONTROL_OFFER) {
        message.role = grant.role;
        message.deadline_uptime_ns = grant.deadline;
    }
    reply(peer, message);
}

static void cancel_others(uint64_t except)
{
    for (size_t i = 0; i < peer_limit; i++) {
        struct peer *peer = &peers[i];
        if (peer->generation && peer->serial != except) notify(peer, POLTER_WEB_CONTROL_CANCEL);
    }
}

static void clear_selection(void)
{
    if (grant.phase == vacant) return;
    if (grant.phase == offered) {
        cancel_others(0);
    } else {
        struct peer *chosen = find_peer(grant.app_serial);
        if (chosen && chosen->generation == grant.generation) notify(chosen, POLTER_WEB_CONTROL_CANCEL);
    }
    struct peer *host = find_peer(grant.host_serial);
    if (host && grant.phase != delivered) reply_status(host, POLTER_WEB_CONTROL_SELECT, false);
    // Erase proofs and data from a retired grant before accepting a new one.
    volatile unsigned char *bytes = (volatile unsigned char *)&grant;
    for (size_t i = 0; i < sizeof grant; i++) bytes[i] = 0;
}

static void expire(void)
{
    if (grant.phase != vacant && uptime() >= grant.deadline) clear_selection();
}

static bool registered_socket(const char *path)
{
    if (!path || path[0] != '/' || strlen(path) >= sizeof peers[0].socket_path) return false;
    struct stat info;
    return lstat(path, &info) == 0 && S_ISSOCK(info.st_mode) && info.st_uid == session.uid;
}

static bool have_registered_apps(void)
{
    for (size_t i = 0; i < peer_limit; i++) {
        if (peers[i].generation) return true;
    }
    return false;
}

static bool register_app(struct peer *peer, const struct polter_web_control_message *message)
{
    const uint64_t generation = message->generation;
    const char *path = message->socket_path;
    if (generation <= peer->last_generation || peer->generation ||
        !memchr(path, 0, POLTER_WEB_CONTROL_PATH_CAPACITY) || !registered_socket(path))
        return false;
    for (size_t i = 0; i < peer_limit; i++) {
        if (&peers[i] != peer && peers[i].generation &&
            memcmp(&peer->token, &peers[i].token, sizeof peer->token) == 0)
            return false;
    }
    peer->generation = generation;
    peer->last_generation = generation;
    memcpy(peer->socket_path, path, strlen(path) + 1);
    return true;
}

static bool select_host(struct peer *host, enum role role, const struct polter_web_control_message *message)
{
    const uint64_t deadline = message->deadline_uptime_ns;
    const uint64_t now = uptime();
    if (message->role != role || deadline <= now || deadline - now > approval_ns ||
        grant.phase != vacant || !have_registered_apps())
        return false;

    // One offer per login session. The broker never selects an App.
    grant.phase = offered;
    grant.deadline = deadline;
    grant.host_serial = host->serial;
    grant.host_token = host->token;
    grant.role = role;
    arc4random_buf(grant.request, proof_size);
    for (size_t i = 0; i < peer_limit; i++) {
        if (peers[i].generation) notify(&peers[i], POLTER_WEB_CONTROL_OFFER);
    }
    return true;
}

static bool choose_app(struct peer *peer, struct polter_web_control_message *grant_reply)
{
    if (grant.phase != offered || !find_peer(grant.host_serial) ||
        !registered_socket(peer->socket_path)) return false;
    grant.phase = selected;
    grant.app_serial = peer->serial;
    grant.generation = peer->generation;
    arc4random_buf(grant.app_proof, proof_size);
    arc4random_buf(grant.host_proof, proof_size);
    const unsigned char zero[proof_size] = {0};
    if (memcmp(grant.app_proof, zero, proof_size) == 0 ||
        memcmp(grant.host_proof, zero, proof_size) == 0 ||
        memcmp(grant.app_proof, grant.host_proof, proof_size) == 0 ||
        uptime() >= grant.deadline) {
        clear_selection();
        return false;
    }
    cancel_others(peer->serial);
    *grant_reply = (struct polter_web_control_message){
        .operation = POLTER_WEB_CONTROL_GRANT, .reply_to = POLTER_WEB_CONTROL_CHOOSE, .ok = 1,
        .role = grant.role, .generation = grant.generation, .deadline_uptime_ns = grant.deadline,
    };
    memcpy(grant_reply->request, grant.request, proof_size);
    memcpy(grant_reply->host_audit_token, &grant.host_token, sizeof grant.host_token);
    memcpy(grant_reply->app_proof, grant.app_proof, proof_size);
    memcpy(grant_reply->host_proof, grant.host_proof, proof_size);
    return true;
}

static bool arm_selection(struct peer *peer, const struct polter_web_control_message *message)
{
    struct peer *host = find_peer(grant.host_serial);
    if (grant.phase != selected || !host || grant.app_serial != peer->serial ||
        grant.generation != peer->generation || !registered_socket(peer->socket_path) ||
        uptime() >= grant.deadline || !reply_status(peer, message->operation, true)) return false;

    struct polter_web_control_message selected_reply = {
        .operation = POLTER_WEB_CONTROL_SELECTED, .reply_to = POLTER_WEB_CONTROL_SELECT,
        .ok = 1, .role = grant.role, .deadline_uptime_ns = grant.deadline,
    };
    memcpy(selected_reply.socket_path, peer->socket_path, strlen(peer->socket_path) + 1);
    memcpy(selected_reply.app_proof, grant.app_proof, proof_size);
    memcpy(selected_reply.host_proof, grant.host_proof, proof_size);
    if (uptime() >= grant.deadline || !reply(host, selected_reply)) {
        clear_selection();
        return true; // ARMED was already acknowledged. CANCEL withdraws it.
    }
    grant.phase = delivered;
    return true;
}

static void handle_message(struct peer *peer, const struct polter_web_control_message *message)
{
    expire();
    const uint32_t op = message->operation;
    bool ok = false;
    if (peer->role != app_role) {
        if (op != POLTER_WEB_CONTROL_SELECT || !select_host(peer, peer->role, message))
            reply_status(peer, op, false);
        return;
    }
    if (op == POLTER_WEB_CONTROL_REGISTER) {
        ok = register_app(peer, message);
        if (reply_status(peer, op, ok) && ok && grant.phase == offered)
            notify(peer, POLTER_WEB_CONTROL_OFFER);
        return;
    }
    if (!valid_generation(message, peer->generation)) {
        reply_status(peer, op, false);
        return;
    }
    if (op == POLTER_WEB_CONTROL_UNREGISTER) {
        if (grant.app_serial == peer->serial) clear_selection();
        peer->generation = 0;
        peer->socket_path[0] = 0;
        if (!have_registered_apps()) clear_selection();
        ok = true;
    } else if (grant.phase != vacant && same_request(message)) {
        if (op == POLTER_WEB_CONTROL_CHOOSE) {
            struct polter_web_control_message grant_reply;
            if (choose_app(peer, &grant_reply)) {
                if (!reply(peer, grant_reply)) clear_selection();
                return;
            }
        } else if (op == POLTER_WEB_CONTROL_ARMED && arm_selection(peer, message)) {
            return;
        } else if (op == POLTER_WEB_CONTROL_CANCEL && grant.app_serial == peer->serial) {
            clear_selection();
            ok = true;
        }
    }
    reply_status(peer, op, ok);
}

static enum role identity_of(SecCodeRef guest)
{
    enum role matched = role_count;
    for (enum role role = app_role; role < role_count; role++) {
        const OSStatus status = SecCodeCheckValidity(guest, kSecCSNoNetworkAccess, requirements[role]);
        if (status == errSecSuccess && matched == role_count) {
            matched = role;
        } else if (status != errSecCSReqFailed) {
            return role_count;
        }
    }
    return matched;
}

static void forget_peer(struct peer *peer)
{
    if (grant.host_serial == peer->serial || grant.app_serial == peer->serial) clear_selection();
    mach_port_deallocate(mach_task_self(), peer->port);
    memset(peer, 0, sizeof *peer);
    if (!have_registered_apps()) clear_selection();
}

static bool alive(mach_port_t port)
{
    mach_port_type_t type = 0;
    return mach_port_type(mach_task_self(), port, &type) == KERN_SUCCESS &&
           (type & MACH_PORT_TYPE_SEND) && !(type & MACH_PORT_TYPE_DEAD_NAME);
}

static struct peer *accept_authenticated(const struct polter_mach_packet *packet, enum role role)
{
    struct peer *slot = NULL;
    for (size_t i = 0; i < peer_limit; i++) {
        struct peer *peer = &peers[i];
        if (!peer->serial) {
            if (!slot) slot = peer;
            continue;
        }
        if (peer->port != packet->source) continue;
        if (peer->role != role || memcmp(&peer->token, &packet->token, sizeof peer->token) != 0)
            return NULL;
        return peer;
    }
    if (packet->message.operation != POLTER_MACH_HELLO || !slot || next_serial == UINT64_MAX) return NULL;
    if (mach_port_mod_refs(mach_task_self(), packet->source, MACH_PORT_RIGHT_SEND, 1) != KERN_SUCCESS)
        return NULL;
    slot->serial = ++next_serial;
    slot->port = packet->source;
    slot->role = role;
    slot->token = packet->token;
    return slot;
}

static bool request_valid(const struct polter_mach_packet *packet)
{
    const struct polter_web_control_message *message = &packet->message;
    if (message->reply_to || message->ok || packet->source == MACH_PORT_NULL ||
        !polter_mach_same_session(session, packet->token)) return false;
    if (message->operation == POLTER_MACH_HELLO)
        return packet->destination == app_service || packet->destination == host_service;
    if (packet->destination == app_service)
        return message->operation >= POLTER_WEB_CONTROL_REGISTER &&
               message->operation <= POLTER_WEB_CONTROL_CANCEL;
    return packet->destination == host_service && message->operation == POLTER_WEB_CONTROL_SELECT;
}

static void authenticate(struct polter_mach_packet packet)
{
    const mach_port_t task = mach_task_self();
    if (!request_valid(&packet) || active_auth == auth_limit) {
        if (packet.source) mach_port_deallocate(task, packet.source);
        return;
    }
    const bool app_channel = packet.destination == app_service;
    const uint64_t deadline = uptime() + NSEC_PER_SEC;
    active_auth++;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        SecCodeRef guest = polter_mach_guest(packet.token);
        enum role role = role_count;
        if (guest) {
            role = identity_of(guest);
            CFRelease(guest);
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            active_auth--;
            if (role != role_count && role != broker_role && app_channel == (role == app_role) &&
                uptime() < deadline && alive(packet.source)) {
                struct peer *peer = accept_authenticated(&packet, role);
                if (peer && packet.message.operation == POLTER_MACH_HELLO)
                    reply_status(peer, POLTER_MACH_HELLO, true);
                else if (peer)
                    handle_message(peer, &packet.message);
            }
            mach_port_deallocate(task, packet.source);
        });
    });
}

static bool initialize_identity(void)
{
    if (!polter_mach_get_session(&session)) return false;
    for (enum role role = app_role; role < role_count; role++) {
        const char *text = role_requirements[role];
        for (enum role other = app_role; other < role; other++) {
            if (strcmp(text, role_requirements[other]) == 0) return false;
        }
        requirements[role] = polter_mach_requirement(text);
        if (!requirements[role]) return false;
    }

    SecCodeRef self = NULL;
    if (SecCodeCopySelf(kSecCSDefaultFlags, &self) != errSecSuccess) return false;
    const bool valid = identity_of(self) == broker_role;
    CFRelease(self);
    return valid;
}

static void reap(void)
{
    expire();
    for (size_t i = 0; i < peer_limit; i++) {
        if (peers[i].serial && !alive(peers[i].port)) forget_peer(&peers[i]);
    }
}

int main(void)
{
    const char app[] = POLTER_WEB_DEBUGGER_APP_MACH_SERVICE;
    const char host[] = POLTER_WEB_DEBUGGER_HOST_MACH_SERVICE;
    if (!app[0] || !host[0] || strcmp(app, host) == 0 || !initialize_identity())
        return EXIT_FAILURE;
    const mach_port_t task = mach_task_self();
    if (bootstrap_check_in(bootstrap_port, app, &app_service) != BOOTSTRAP_SUCCESS ||
        bootstrap_check_in(bootstrap_port, host, &host_service) != BOOTSTRAP_SUCCESS ||
        mach_port_allocate(task, MACH_PORT_RIGHT_PORT_SET, &services) != KERN_SUCCESS ||
        mach_port_move_member(task, app_service, services) != KERN_SUCCESS ||
        mach_port_move_member(task, host_service, services) != KERN_SUCCESS)
        return EXIT_FAILURE;

    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    if (!timer) return EXIT_FAILURE;
    dispatch_source_set_event_handler(timer, ^{ reap(); });
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, 25 * NSEC_PER_MSEC, 5 * NSEC_PER_MSEC);
    dispatch_activate(timer);
    dispatch_semaphore_t buffered = dispatch_semaphore_create(peer_limit);
    if (!buffered) return EXIT_FAILURE;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        while (true) {
            struct polter_mach_packet packet;
            const int result = polter_mach_receive(services, MACH_PORT_NULL, 25, &packet);
            if (result < 0) _Exit(EXIT_FAILURE);
            if (!result) continue;
            if (dispatch_semaphore_wait(buffered, DISPATCH_TIME_NOW) != 0) {
                if (packet.source) mach_port_deallocate(task, packet.source);
                continue;
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                authenticate(packet);
                dispatch_semaphore_signal(buffered);
            });
        }
    });
    dispatch_main();
}
