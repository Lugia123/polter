#include "mach_internal.h"
#include <dispatch/dispatch.h>
#include <mach/notify.h>
#include <stddef.h>
#include <pthread.h>
#include <servers/bootstrap.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/un.h>

#ifndef POLTER_WEB_DEBUGGER_AGENT_PLIST_NAME
#define POLTER_WEB_DEBUGGER_AGENT_PLIST_NAME ""
#endif

const char *polter_web_control_agent_plist_name(void)
{
    static const char name[] = POLTER_WEB_DEBUGGER_AGENT_PLIST_NAME;
    if (!name[0] || !POLTER_WEB_DEBUGGER_BROKER_REQUIREMENT[0] ||
        !POLTER_WEB_DEBUGGER_APP_MACH_SERVICE[0] || !POLTER_WEB_DEBUGGER_HOST_MACH_SERVICE[0])
        return NULL;
    return name;
}

enum { message_id = 0x50574431, client_limit = 8, inbox_limit = 4 };
_Static_assert(sizeof(audit_token_t) == POLTER_WEB_CONTROL_TOKEN_SIZE, "Unexpected audit token ABI");
_Static_assert(sizeof(((struct sockaddr_un *)0)->sun_path) == POLTER_WEB_CONTROL_PATH_CAPACITY,
               "Unexpected Darwin Unix path ABI");

struct wire_packet {
    mach_msg_header_t header;
    struct polter_web_control_message message;
};

bool polter_mach_get_session(struct polter_mach_session *session)
{
    audit_token_t token = {0};
    mach_msg_type_number_t count = TASK_AUDIT_TOKEN_COUNT;
    if (task_info(mach_task_self(), TASK_AUDIT_TOKEN, (task_info_t)&token, &count) != KERN_SUCCESS ||
        count != TASK_AUDIT_TOKEN_COUNT) return false;
    session->uid = audit_token_to_euid(token);
    session->asid = audit_token_to_asid(token);
    return session->uid != 0 && session->asid != 0 && session->asid != (au_asid_t)AU_ASSIGN_ASID;
}

bool polter_mach_same_session(struct polter_mach_session session, audit_token_t token)
{
    return audit_token_to_euid(token) == session.uid && audit_token_to_asid(token) == session.asid &&
           audit_token_to_pid(token) > 0 && audit_token_to_pidversion(token) != 0;
}

SecRequirementRef polter_mach_requirement(const char *text)
{
    if (!text[0]) return NULL;
    CFStringRef source = CFStringCreateWithCString(NULL, text, kCFStringEncodingUTF8);
    if (!source) return NULL;
    SecRequirementRef requirement = NULL;
    OSStatus status = SecRequirementCreateWithString(source, kSecCSDefaultFlags, &requirement);
    CFRelease(source);
    return status == errSecSuccess ? requirement : NULL;
}

SecCodeRef polter_mach_guest(audit_token_t token)
{
    CFDataRef data = CFDataCreate(NULL, (const UInt8 *)&token, sizeof token);
    if (!data) return NULL;
    const void *key = kSecGuestAttributeAudit;
    const void *value = data;
    CFDictionaryRef attributes = CFDictionaryCreate(NULL, &key, &value, 1,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFRelease(data);
    if (!attributes) return NULL;
    SecCodeRef guest = NULL;
    OSStatus status = SecCodeCopyGuestWithAttributes(NULL, attributes, kSecCSDefaultFlags, &guest);
    CFRelease(attributes);
    return status == errSecSuccess ? guest : NULL;
}

bool polter_mach_verify(audit_token_t token, SecRequirementRef requirement)
{
    SecCodeRef guest = polter_mach_guest(token);
    if (!guest) return false;
    const bool valid = SecCodeCheckValidity(guest, kSecCSNoNetworkAccess, requirement) == errSecSuccess;
    CFRelease(guest);
    return valid;
}

int polter_mach_receive(mach_port_t endpoint, mach_port_t no_senders,
                        mach_msg_timeout_t timeout, struct polter_mach_packet *out)
{
    union {
        mach_msg_header_t header;
        unsigned char bytes[sizeof(struct wire_packet) + MAX_TRAILER_SIZE];
    } storage = {0};
    const mach_msg_return_t result = mach_msg(&storage.header,
        MACH_RCV_MSG | MACH_RCV_TIMEOUT | MACH_RCV_TRAILER_TYPE(MACH_MSG_TRAILER_FORMAT_0) |
            MACH_RCV_TRAILER_ELEMENTS(MACH_RCV_TRAILER_AUDIT),
        0, sizeof storage, endpoint, timeout, MACH_PORT_NULL);
    if (result == MACH_RCV_TIMED_OUT || result == MACH_RCV_INTERRUPTED ||
        result == MACH_RCV_TOO_LARGE) return 0;
    if (result != MACH_MSG_SUCCESS) return -1;

    mach_msg_header_t *header = &storage.header;
    const size_t end = (header->msgh_size + 3u) & ~(size_t)3u;
    mach_msg_audit_trailer_t trailer;
    if (end > sizeof storage - sizeof trailer) goto drop;
    memcpy(&trailer, storage.bytes + end, sizeof trailer);
    if (trailer.msgh_trailer_type != MACH_MSG_TRAILER_FORMAT_0 ||
        trailer.msgh_trailer_size < sizeof trailer ||
        trailer.msgh_trailer_size > sizeof storage - end) goto drop;
    if (no_senders != MACH_PORT_NULL && header->msgh_local_port == no_senders) {
        const bool kernel = header->msgh_id == MACH_NOTIFY_NO_SENDERS &&
            header->msgh_size == offsetof(mach_no_senders_notification_t, trailer) &&
            !(header->msgh_bits & MACH_MSGH_BITS_COMPLEX) &&
            header->msgh_remote_port == MACH_PORT_NULL && audit_token_to_pid(trailer.msgh_audit) == 0;
        mach_msg_destroy(header);
        return kernel ? -2 : 0;
    }
    if (header->msgh_id != message_id || header->msgh_size != sizeof(struct wire_packet) ||
        header->msgh_bits & MACH_MSGH_BITS_COMPLEX || header->msgh_voucher_port != MACH_PORT_NULL ||
        (header->msgh_remote_port != MACH_PORT_NULL &&
         MACH_MSGH_BITS_REMOTE(header->msgh_bits) != MACH_MSG_TYPE_PORT_SEND)) goto drop;
    memcpy(&out->message, storage.bytes + offsetof(struct wire_packet, message), sizeof out->message);
    if (out->message.version != POLTER_WEB_CONTROL_VERSION) goto drop;
    out->source = header->msgh_remote_port;
    out->destination = header->msgh_local_port;
    out->token = trailer.msgh_audit;
    header->msgh_remote_port = MACH_PORT_NULL;
    return 1;
drop:
    mach_msg_destroy(header);
    return 0;
}

bool polter_mach_send(mach_port_t destination, mach_port_t reply,
                      const struct polter_web_control_message *message)
{
    struct wire_packet packet = {
        .header = {
            .msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND,
                                      reply == MACH_PORT_NULL ? 0 : MACH_MSG_TYPE_MAKE_SEND),
            .msgh_size = sizeof packet,
            .msgh_remote_port = destination,
            .msgh_local_port = reply,
            .msgh_id = message_id,
        },
        .message = *message,
    };
    return mach_msg(&packet.header, MACH_SEND_MSG | MACH_SEND_TIMEOUT,
        sizeof packet, 0, MACH_PORT_NULL, 0, MACH_PORT_NULL) == MACH_MSG_SUCCESS;
}

struct polter_web_control_client {
    pthread_mutex_t lock;
    mach_port_t receive;
    mach_port_t notice;
    mach_port_t set;
    bool app;
    bool closed;
    bool failed;
    uint32_t request_op;
    bool outbound;
    struct polter_web_control_message out;
    struct polter_web_control_message inbox[inbox_limit];
    size_t first;
    size_t count;
};

static atomic_uint active_clients;

static void release_ports(struct polter_web_control_client *client)
{
    const mach_port_t task = mach_task_self();
    if (client->set) mach_port_mod_refs(task, client->set, MACH_PORT_RIGHT_PORT_SET, -1);
    if (client->receive) mach_port_mod_refs(task, client->receive, MACH_PORT_RIGHT_RECEIVE, -1);
    if (client->notice) mach_port_mod_refs(task, client->notice, MACH_PORT_RIGHT_RECEIVE, -1);
    client->set = client->receive = client->notice = MACH_PORT_NULL;
}

static bool make_ports(struct polter_web_control_client *client)
{
    const mach_port_t task = mach_task_self();
    mach_port_t old = MACH_PORT_NULL;
    if (mach_port_allocate(task, MACH_PORT_RIGHT_RECEIVE, &client->receive) != KERN_SUCCESS ||
        mach_port_allocate(task, MACH_PORT_RIGHT_RECEIVE, &client->notice) != KERN_SUCCESS ||
        mach_port_allocate(task, MACH_PORT_RIGHT_PORT_SET, &client->set) != KERN_SUCCESS ||
        mach_port_move_member(task, client->receive, client->set) != KERN_SUCCESS ||
        mach_port_move_member(task, client->notice, client->set) != KERN_SUCCESS ||
        mach_port_request_notification(task, client->receive, MACH_NOTIFY_NO_SENDERS, 1,
            client->notice, MACH_MSG_TYPE_MAKE_SEND_ONCE, &old) != KERN_SUCCESS)
        return false;
    if (old) mach_port_deallocate(task, old);
    return true;
}

static bool incoming_valid(struct polter_web_control_client *client,
                           const struct polter_web_control_message *message)
{
    if (message->ok > 1) return false;
    switch (message->operation) {
    case POLTER_WEB_CONTROL_STATUS:
        return message->reply_to != 0 && message->reply_to == client->request_op;
    case POLTER_WEB_CONTROL_GRANT:
        return client->app && message->ok == 1 &&
            message->reply_to == POLTER_WEB_CONTROL_CHOOSE && client->request_op == message->reply_to;
    case POLTER_WEB_CONTROL_SELECTED:
        return !client->app && message->ok == 1 &&
            message->reply_to == POLTER_WEB_CONTROL_SELECT && client->request_op == message->reply_to;
    case POLTER_WEB_CONTROL_OFFER:
    case POLTER_WEB_CONTROL_CANCEL:
        return client->app && message->reply_to == 0 && message->ok == 0;
    default:
        return false;
    }
}

static void worker(struct polter_web_control_client *client)
{
    const char *service = client->app ? POLTER_WEB_DEBUGGER_APP_MACH_SERVICE : POLTER_WEB_DEBUGGER_HOST_MACH_SERVICE;
    const mach_port_t task = mach_task_self();
    SecRequirementRef broker = polter_mach_requirement(POLTER_WEB_DEBUGGER_BROKER_REQUIREMENT);
    struct polter_mach_session session = {0};
    mach_port_t destination = MACH_PORT_NULL;
    audit_token_t broker_token = {0};
    bool known = false;
    bool greeted = false;
    if (!broker || !polter_mach_get_session(&session) ||
        bootstrap_look_up(bootstrap_port, service, &destination) != BOOTSTRAP_SUCCESS) goto finish;
    while (true) {
        struct polter_mach_packet packet;
        pthread_mutex_lock(&client->lock);
        if (client->closed) { pthread_mutex_unlock(&client->lock); break; }
        if (!greeted) {
            const struct polter_web_control_message hello = {
                .version = POLTER_WEB_CONTROL_VERSION, .operation = POLTER_MACH_HELLO,
            };
            greeted = polter_mach_send(destination, client->receive, &hello);
            if (!greeted) { pthread_mutex_unlock(&client->lock); break; }
        }
        if (known && client->outbound) {
            bool sent = polter_mach_send(destination, client->receive, &client->out);
            client->outbound = false;
            if (!sent) { pthread_mutex_unlock(&client->lock); break; }
        }
        const int result = polter_mach_receive(client->set, client->notice, 5, &packet);
        const bool from_inbox = result == 1 && packet.destination == client->receive;
        pthread_mutex_unlock(&client->lock);
        if (result < 0) break;
        if (result == 0) continue;
        if (packet.source != MACH_PORT_NULL) mach_port_deallocate(task, packet.source);
        if (!from_inbox || packet.source != MACH_PORT_NULL ||
            !polter_mach_same_session(session, packet.token) ||
            (known && memcmp(&broker_token, &packet.token, sizeof broker_token) != 0) ||
            !polter_mach_verify(packet.token, broker)) break;
        if (!known) {
            if (packet.message.operation != POLTER_WEB_CONTROL_STATUS ||
                packet.message.reply_to != POLTER_MACH_HELLO || packet.message.ok != 1) break;
            known = true;
            broker_token = packet.token;
            continue;
        }

        pthread_mutex_lock(&client->lock);
        if (client->closed || client->count == inbox_limit || !incoming_valid(client, &packet.message)) {
            pthread_mutex_unlock(&client->lock);
            break;
        }
        if (packet.message.reply_to) client->request_op = 0;
        client->inbox[(client->first + client->count) % inbox_limit] = packet.message;
        client->count++;
        pthread_mutex_unlock(&client->lock);
    }
finish:
    if (destination) mach_port_deallocate(task, destination);
    if (broker) CFRelease(broker);
    pthread_mutex_lock(&client->lock);
    release_ports(client);
    client->failed = true;
    const bool free_now = client->closed;
    pthread_mutex_unlock(&client->lock);
    if (free_now) {
        pthread_mutex_destroy(&client->lock);
        free(client);
    }
    atomic_fetch_sub(&active_clients, 1);
}

static struct polter_web_control_client *open_client(bool app)
{
    const char *service = app ? POLTER_WEB_DEBUGGER_APP_MACH_SERVICE : POLTER_WEB_DEBUGGER_HOST_MACH_SERVICE;
    if (!service[0] || !POLTER_WEB_DEBUGGER_BROKER_REQUIREMENT[0]) return NULL;
    if (atomic_fetch_add(&active_clients, 1) >= client_limit) {
        atomic_fetch_sub(&active_clients, 1);
        return NULL;
    }
    struct polter_web_control_client *client = calloc(1, sizeof *client);
    if (!client) goto unavailable;
    if (pthread_mutex_init(&client->lock, NULL) != 0) { free(client); goto unavailable; }
    if (!make_ports(client)) {
        release_ports(client);
        pthread_mutex_destroy(&client->lock);
        free(client);
        goto unavailable;
    }
    client->app = app;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ worker(client); });
    return client;
unavailable:
    atomic_fetch_sub(&active_clients, 1);
    return NULL;
}

struct polter_web_control_client *polter_web_control_open_app(void) { return open_client(true); }
struct polter_web_control_client *polter_web_control_open_host(void) { return open_client(false); }

int polter_web_control_send(struct polter_web_control_client *client,
                            const struct polter_web_control_message *message)
{
    if (message->version != POLTER_WEB_CONTROL_VERSION || message->ok || message->reply_to ||
        (client->app ? message->operation < POLTER_WEB_CONTROL_REGISTER ||
                       message->operation > POLTER_WEB_CONTROL_CANCEL :
                       message->operation != POLTER_WEB_CONTROL_SELECT)) return -1;
    pthread_mutex_lock(&client->lock);
    int result = -1;
    if (!client->failed && !client->closed) {
        result = 0;
        if (!client->request_op) {
            client->out = *message;
            client->request_op = message->operation;
            client->outbound = true;
            result = 1;
        }
    }
    pthread_mutex_unlock(&client->lock);
    return result;
}

int polter_web_control_poll(struct polter_web_control_client *client,
                            struct polter_web_control_message *message)
{
    pthread_mutex_lock(&client->lock);
    int result = -1;
    if (!client->failed && !client->closed) {
        result = 0;
        if (client->count) {
            *message = client->inbox[client->first];
            client->first = (client->first + 1) % inbox_limit;
            client->count--;
            result = 1;
        }
    }
    pthread_mutex_unlock(&client->lock);
    return result;
}

void polter_web_control_close(struct polter_web_control_client *client)
{
    pthread_mutex_lock(&client->lock);
    client->closed = true;
    release_ports(client);
    const bool free_now = client->failed;
    pthread_mutex_unlock(&client->lock);
    if (free_now) {
        pthread_mutex_destroy(&client->lock);
        free(client);
    }
}
