#include "peer_signature.h"

#include <CoreFoundation/CoreFoundation.h>
#include <Security/SecCode.h>
#include <Security/SecRequirement.h>
#include <mach/message.h>
#include <stdbool.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>

// Only the trusted publisher build may define these string literals.
// Local and ad-hoc builds have no configured trust policy.
#ifndef POLTER_WEB_DEBUGGER_APP_REQUIREMENT
#define POLTER_WEB_DEBUGGER_APP_REQUIREMENT ""
#endif
#ifndef POLTER_WEB_DEBUGGER_HOST_REQUIREMENT
#define POLTER_WEB_DEBUGGER_HOST_REQUIREMENT ""
#endif

static bool read_peer_token(int fd, audit_token_t *token)
{
    int type = 0;
    socklen_t type_size = sizeof(type);
    if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &type_size) != 0 ||
        type_size != sizeof(type) || type != SOCK_STREAM) {
        return false;
    }

    struct sockaddr_storage address = {0};
    socklen_t address_size = sizeof(address);
    if (getpeername(fd, (struct sockaddr *)&address, &address_size) != 0 ||
        address.ss_family != AF_UNIX) {
        return false;
    }

    const audit_token_t empty = {0};
    *token = empty;
    socklen_t token_size = sizeof(*token);
    return getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, token, &token_size) == 0 &&
        token_size == sizeof(*token) &&
        memcmp(token, &empty, sizeof(*token)) != 0;
}

static SecRequirementRef make_requirement(const char *text)
{
    CFStringRef source = CFStringCreateWithCString(NULL, text, kCFStringEncodingUTF8);
    if (source == NULL) return NULL;

    SecRequirementRef requirement = NULL;
    OSStatus status = SecRequirementCreateWithString(source, kSecCSDefaultFlags, &requirement);
    CFRelease(source);
    return status == errSecSuccess ? requirement : NULL;
}

static SecCodeRef copy_running_peer(const audit_token_t *token)
{
    CFDataRef data = CFDataCreate(NULL, (const UInt8 *)token, sizeof(*token));
    if (data == NULL) return NULL;

    const void *keys[] = {kSecGuestAttributeAudit};
    const void *values[] = {data};
    CFDictionaryRef attributes = CFDictionaryCreate(
        NULL, keys, values, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFRelease(data);
    if (attributes == NULL) return NULL;

    SecCodeRef guest = NULL;
    OSStatus status = SecCodeCopyGuestWithAttributes(NULL, attributes, kSecCSDefaultFlags, &guest);
    CFRelease(attributes);
    return status == errSecSuccess ? guest : NULL;
}

enum polter_web_debugger_peer_signature polter_web_debugger_check_peer_signature(
    int socket_fd, enum polter_web_debugger_peer_role expected_role)
{
    if (expected_role != POLTER_WEB_DEBUGGER_PEER_APP &&
        expected_role != POLTER_WEB_DEBUGGER_PEER_HOST) {
        return POLTER_WEB_DEBUGGER_SIGNATURE_REJECTED;
    }

    const char app_text[] = POLTER_WEB_DEBUGGER_APP_REQUIREMENT;
    const char host_text[] = POLTER_WEB_DEBUGGER_HOST_REQUIREMENT;
    if (app_text[0] == '\0' || host_text[0] == '\0' || strcmp(app_text, host_text) == 0) {
        return POLTER_WEB_DEBUGGER_SIGNATURE_UNCONFIGURED;
    }

    SecRequirementRef app = make_requirement(app_text);
    SecRequirementRef host = make_requirement(host_text);
    enum polter_web_debugger_peer_signature result = POLTER_WEB_DEBUGGER_SIGNATURE_UNCONFIGURED;
    if (app == NULL || host == NULL) goto done;

    result = POLTER_WEB_DEBUGGER_SIGNATURE_REJECTED;
    audit_token_t token;
    if (!read_peer_token(socket_fd, &token)) goto done;
    SecCodeRef guest = copy_running_peer(&token);
    if (guest == NULL) goto done;

    const bool expect_app = expected_role == POLTER_WEB_DEBUGGER_PEER_APP;
    SecRequirementRef expected = expect_app ? app : host;
    SecRequirementRef other = expect_app ? host : app;
    const SecCSFlags flags = kSecCSNoNetworkAccess;
    if (SecCodeCheckValidity(guest, flags, expected) == errSecSuccess &&
        SecCodeCheckValidity(guest, flags, other) == errSecCSReqFailed) {
        result = POLTER_WEB_DEBUGGER_SIGNATURE_MATCHED;
    }
    CFRelease(guest);

done:
    if (host != NULL) CFRelease(host);
    if (app != NULL) CFRelease(app);
    return result;
}
