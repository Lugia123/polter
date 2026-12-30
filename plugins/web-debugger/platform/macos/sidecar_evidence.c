#include "sidecar_evidence.h"

#include <CoreFoundation/CoreFoundation.h>
#include <Security/SecCode.h>
#include <Security/SecRequirement.h>
#include <bsm/libbsm.h>
#include <libproc.h>
#include <mach/mach.h>
#include <stdbool.h>
#include <string.h>
#include <sys/proc.h>
#include <sys/proc_info.h>
#include <sys/socket.h>
#include <sys/un.h>

// A trusted publisher build supplies the exact sidecar signing identifier
// and publisher constraints as a C string literal. Link Security,
// CoreFoundation and libbsm. The default build cannot emit candidates.
#ifndef POLTER_WEB_DEBUGGER_SIDECAR_REQUIREMENT
#define POLTER_WEB_DEBUGGER_SIDECAR_REQUIREMENT ""
#endif

struct process_sample {
    struct polter_macos_process_identity identity;
    pid_t parent_pid;
    audit_token_t token;
};

static bool same_identity(const struct polter_macos_process_identity *a,
                          const struct polter_macos_process_identity *b)
{
    return a->pid == b->pid && a->pid_version == b->pid_version &&
        a->start_seconds == b->start_seconds &&
        a->start_microseconds == b->start_microseconds;
}

static bool started_before(const struct polter_macos_process_identity *a,
                           const struct polter_macos_process_identity *b)
{
    return a->start_seconds < b->start_seconds ||
        (a->start_seconds == b->start_seconds && a->start_microseconds < b->start_microseconds);
}

static bool read_socket_token(int fd, audit_token_t *token)
{
    struct sockaddr_storage remote = {0};
    socklen_t remote_size = sizeof(remote);
    int type = 0;
    socklen_t type_size = sizeof(type);
    socklen_t token_size = sizeof(*token);
    return getpeername(fd, (struct sockaddr *)&remote, &remote_size) == 0 &&
        remote.ss_family == AF_UNIX &&
        getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &type_size) == 0 &&
        type_size == sizeof(type) && type == SOCK_STREAM &&
        getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, token, &token_size) == 0 &&
        token_size == sizeof(*token) && audit_token_to_pid(*token) > 0 &&
        audit_token_to_pidversion(*token) > 0;
}

static bool read_task_token(mach_port_t task, audit_token_t *token)
{
    mach_msg_type_number_t count = TASK_AUDIT_TOKEN_COUNT;
    return task_info(task, TASK_AUDIT_TOKEN, (task_info_t)token, &count) == KERN_SUCCESS &&
        count == TASK_AUDIT_TOKEN_COUNT;
}

// Bracket the PID-indexed BSD lookup with audit tokens from the same task
// name right. Never fall back to PID-only lookup if task access is denied.
static bool sample_process(pid_t pid, struct process_sample *sample)
{
    mach_port_name_t task = MACH_PORT_NULL;
    if (task_name_for_pid(mach_task_self(), pid, &task) != KERN_SUCCESS ||
        !MACH_PORT_VALID(task)) return false;

    struct proc_bsdinfo info;
    audit_token_t before, after;
    const bool valid = read_task_token(task, &before) &&
        audit_token_to_pid(before) == pid && audit_token_to_pidversion(before) > 0 &&
        proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) == sizeof(info) &&
        info.pbi_pid == (uint32_t)pid && info.pbi_status != SZOMB &&
        info.pbi_start_tvsec != 0 && info.pbi_start_tvusec < 1000000 &&
        read_task_token(task, &after) && memcmp(&before, &after, sizeof(before)) == 0;
    mach_port_deallocate(mach_task_self(), task);
    if (!valid) return false;

    *sample = (struct process_sample){
        .identity = {pid, audit_token_to_pidversion(before),
                     info.pbi_start_tvsec, info.pbi_start_tvusec},
        .parent_pid = (pid_t)info.pbi_ppid,
        .token = before,
    };
    return true;
}

static SecRequirementRef sidecar_requirement(void)
{
    const char text[] = POLTER_WEB_DEBUGGER_SIDECAR_REQUIREMENT;
    if (text[0] == '\0') return NULL;
    CFStringRef source = CFStringCreateWithCString(NULL, text, kCFStringEncodingUTF8);
    if (source == NULL) return NULL;
    SecRequirementRef requirement = NULL;
    OSStatus status = SecRequirementCreateWithString(source, kSecCSDefaultFlags, &requirement);
    CFRelease(source);
    return status == errSecSuccess ? requirement : NULL;
}

static enum polter_macos_sidecar_result check_signature(
    const audit_token_t *token, SecRequirementRef requirement)
{
    CFDataRef data = CFDataCreate(NULL, (const UInt8 *)token, sizeof(*token));
    if (data == NULL) return POLTER_MACOS_SIDECAR_UNAVAILABLE;
    const void *keys[] = {kSecGuestAttributeAudit};
    const void *values[] = {data};
    CFDictionaryRef attributes = CFDictionaryCreate(
        NULL, keys, values, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFRelease(data);
    if (attributes == NULL) return POLTER_MACOS_SIDECAR_UNAVAILABLE;

    SecCodeRef guest = NULL;
    OSStatus status = SecCodeCopyGuestWithAttributes(NULL, attributes, kSecCSDefaultFlags, &guest);
    CFRelease(attributes);
    if (status != errSecSuccess || guest == NULL) return POLTER_MACOS_SIDECAR_UNAVAILABLE;
    status = SecCodeCheckValidity(guest, kSecCSNoNetworkAccess, requirement);
    CFRelease(guest);
    return status == errSecSuccess ? POLTER_MACOS_SIDECAR_CANDIDATE : POLTER_MACOS_SIDECAR_REJECTED;
}

enum polter_macos_sidecar_result polter_macos_collect_sidecar_evidence(
    int socket_fd,
    const struct polter_macos_process_identity *managed_parent,
    struct polter_macos_sidecar_evidence *evidence)
{
    if (evidence == NULL) return POLTER_MACOS_SIDECAR_UNAVAILABLE;
    *evidence = (struct polter_macos_sidecar_evidence){0};
    if (managed_parent == NULL || managed_parent->pid <= 1 ||
        managed_parent->pid_version <= 0 || managed_parent->start_seconds == 0 ||
        managed_parent->start_microseconds >= 1000000) return POLTER_MACOS_SIDECAR_UNAVAILABLE;

    audit_token_t peer, final_peer;
    struct process_sample parent, child, final_parent, final_child;
    if (!read_socket_token(socket_fd, &peer) ||
        !sample_process(managed_parent->pid, &parent) ||
        !sample_process(audit_token_to_pid(peer), &child)) return POLTER_MACOS_SIDECAR_UNAVAILABLE;
    if (!same_identity(managed_parent, &parent.identity) ||
        child.identity.pid == parent.identity.pid || child.parent_pid != parent.identity.pid ||
        !started_before(&parent.identity, &child.identity) ||
        memcmp(&peer, &child.token, sizeof(peer)) != 0) return POLTER_MACOS_SIDECAR_REJECTED;

    SecRequirementRef requirement = sidecar_requirement();
    if (requirement == NULL) return POLTER_MACOS_SIDECAR_UNAVAILABLE;
    enum polter_macos_sidecar_result signature = check_signature(&peer, requirement);
    CFRelease(requirement);
    if (signature != POLTER_MACOS_SIDECAR_CANDIDATE) return signature;

    // Re-sample after dynamic validation. Any observed exit, exec, PID reuse,
    // reparenting or socket identity change invalidates this observation.
    if (!sample_process(child.identity.pid, &final_child) ||
        !sample_process(parent.identity.pid, &final_parent) ||
        !read_socket_token(socket_fd, &final_peer)) return POLTER_MACOS_SIDECAR_UNAVAILABLE;
    if (!same_identity(&child.identity, &final_child.identity) ||
        !same_identity(&parent.identity, &final_parent.identity) ||
        final_child.parent_pid != final_parent.identity.pid ||
        memcmp(&parent.token, &final_parent.token, sizeof(parent.token)) != 0 ||
        memcmp(&peer, &final_child.token, sizeof(peer)) != 0 ||
        memcmp(&peer, &final_peer, sizeof(peer)) != 0) return POLTER_MACOS_SIDECAR_REJECTED;

    evidence->parent = final_parent.identity;
    evidence->sidecar = final_child.identity;
    return POLTER_MACOS_SIDECAR_CANDIDATE;
}

#ifdef POLTER_MACOS_SIDECAR_TEST
int polter_macos_sidecar_negative_test(void)
{
    const struct polter_macos_process_identity parent = {2, 1, 1, 0};
    struct polter_macos_sidecar_evidence evidence = { .sidecar = parent, .parent = parent };
    if (polter_macos_collect_sidecar_evidence(-1, NULL, &evidence) != POLTER_MACOS_SIDECAR_UNAVAILABLE ||
        evidence.sidecar.pid != 0 || evidence.parent.pid != 0) return 1;
    evidence.sidecar = parent;
    if (polter_macos_collect_sidecar_evidence(-1, &parent, &evidence) != POLTER_MACOS_SIDECAR_UNAVAILABLE ||
        evidence.sidecar.pid != 0 || evidence.parent.pid != 0) return 2;
    return 0;
}
#endif
