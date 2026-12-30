#ifndef POLTER_WEB_DEBUGGER_MACH_CONTROL_H
#define POLTER_WEB_DEBUGGER_MACH_CONTROL_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

enum {
    POLTER_WEB_CONTROL_VERSION = 1,
    POLTER_WEB_CONTROL_TOKEN_SIZE = 32,
    POLTER_WEB_CONTROL_PATH_CAPACITY = 104, // Darwin sockaddr_un.sun_path, including NUL
};

enum polter_web_control_op {
    POLTER_WEB_CONTROL_REGISTER = 1,
    POLTER_WEB_CONTROL_CHOOSE,
    POLTER_WEB_CONTROL_ARMED,
    POLTER_WEB_CONTROL_UNREGISTER,
    POLTER_WEB_CONTROL_CANCEL,
    POLTER_WEB_CONTROL_SELECT,
    POLTER_WEB_CONTROL_STATUS,
    POLTER_WEB_CONTROL_OFFER,
    POLTER_WEB_CONTROL_GRANT,
    POLTER_WEB_CONTROL_SELECTED,
};

enum polter_web_control_role {
    POLTER_WEB_CONTROL_NONE = 0,
    POLTER_WEB_CONTROL_COUNT,
    POLTER_WEB_CONTROL_DEBUG,
    POLTER_WEB_CONTROL_ATTACH,
};

struct polter_web_control_message {
    uint32_t version;
    uint32_t operation;
    uint32_t reply_to; // request opcode for replies; zero for requests and notifications
    uint32_t ok;       // 0 or 1; zero for requests and notifications
    uint32_t role;
    uint64_t generation;
    uint64_t deadline_uptime_ns; // absolute clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    uint8_t request[POLTER_WEB_CONTROL_TOKEN_SIZE];
    uint8_t host_audit_token[POLTER_WEB_CONTROL_TOKEN_SIZE];
    uint8_t app_proof[POLTER_WEB_CONTROL_TOKEN_SIZE];
    uint8_t host_proof[POLTER_WEB_CONTROL_TOKEN_SIZE];
    char socket_path[POLTER_WEB_CONTROL_PATH_CAPACITY];
};

struct polter_web_control_client;

// Static basename from the generated release policy, or NULL without it.
// The caller verifies the signed bundle and checks SMAppService status.
const char *polter_web_control_agent_plist_name(void);

// Returns NULL if local setup fails. Missing published broker trust refuses
// even opening. Service lookup and per-message signature checks run off caller.
struct polter_web_control_client *polter_web_control_open_app(void);
struct polter_web_control_client *polter_web_control_open_host(void);

// Serialize calls on each client, preferably on an App worker. A successful
// send queues a copy (1), 0 means the bounded outbound slot is occupied,
// and -1 means the channel is closed or the supplied request is invalid.
// Await the matching reply_to before sending the next command.
int polter_web_control_send(struct polter_web_control_client *,
                            const struct polter_web_control_message *);

// Returns one authenticated message (1), no event (0), or a terminal
// failure (-1). On failure discard any unconsumed grants for this client.
int polter_web_control_poll(struct polter_web_control_client *,
                            struct polter_web_control_message *);

// Drops the receive right so the broker observes cancellation. A worker
// still inside a system signature check may finish later. Do not use the
// client pointer after close.
void polter_web_control_close(struct polter_web_control_client *);

#ifdef __cplusplus
}
#endif

#endif
