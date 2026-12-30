#include <polter-web-debugger-release.h>
#include "../plugins/web-debugger/native-host/control/mach_control.h"
#include "../plugins/web-debugger/platform/macos/peer_signature.c"
#include <Security/SecStaticCode.h>

#include <errno.h>
#include <fcntl.h>
#include <time.h>

static const char *const requirements[] = {
    [0] = POLTER_WEB_DEBUGGER_APP_REQUIREMENT,
    [POLTER_WEB_CONTROL_COUNT] = POLTER_WEB_DEBUGGER_HOST_REQUIREMENT,
    [POLTER_WEB_CONTROL_DEBUG] = POLTER_WEB_DEBUGGER_DEBUG_HOST_REQUIREMENT,
    [POLTER_WEB_CONTROL_ATTACH] = POLTER_WEB_DEBUGGER_ATTACH_HOST_REQUIREMENT,
};

bool polter_app_web_control_available(void)
{
    if (!POLTER_WEB_DEBUGGER_APP_MACH_SERVICE[0] ||
        !POLTER_WEB_DEBUGGER_HOST_MACH_SERVICE[0] ||
        !POLTER_WEB_DEBUGGER_BROKER_REQUIREMENT[0] ||
        strcmp(POLTER_WEB_DEBUGGER_APP_MACH_SERVICE, POLTER_WEB_DEBUGGER_HOST_MACH_SERVICE) == 0)
        return false;
    for (size_t i = 0; i < sizeof(requirements) / sizeof(*requirements); ++i) {
        if (!requirements[i][0] || strcmp(requirements[i], POLTER_WEB_DEBUGGER_BROKER_REQUIREMENT) == 0)
            return false;
        for (size_t j = 0; j < i; ++j)
            if (strcmp(requirements[i], requirements[j]) == 0) return false;
    }
    return true;
}

// Called off the UI thread. The shared release basename alone is not
// sufficient to expose system registration controls.
const char *polter_app_web_control_release_agent(void)
{
    if (!polter_app_web_control_available()) return NULL;
    const char *name = polter_web_control_agent_plist_name();
    if (!name || !name[0] || strchr(name, '/') || strchr(name, '\\')) return NULL;
    const size_t len = strlen(name);
    if (len <= 6 || strcmp(name + len - 6, ".plist") != 0) return NULL;

    SecRequirementRef requirement = make_requirement(POLTER_WEB_DEBUGGER_APP_REQUIREMENT);
    if (!requirement) return NULL;
    SecCodeRef running = NULL;
    SecStaticCodeRef sealed = NULL;
    const bool verified = SecCodeCopySelf(kSecCSDefaultFlags, &running) == errSecSuccess &&
        SecCodeCheckValidity(running, kSecCSNoNetworkAccess, requirement) == errSecSuccess &&
        SecCodeCopyStaticCode(running, kSecCSDefaultFlags, &sealed) == errSecSuccess &&
        SecStaticCodeCheckValidity(sealed, kSecCSStrictValidate | kSecCSCheckAllArchitectures |
            kSecCSCheckNestedCode | kSecCSNoNetworkAccess, requirement) == errSecSuccess;
    if (sealed) CFRelease(sealed);
    if (running) CFRelease(running);
    CFRelease(requirement);
    return verified ? name : NULL;
}

uint64_t polter_app_web_control_uptime_ns(void)
{
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

bool polter_app_web_control_peer(int fd, uint8_t *bytes)
{
    _Static_assert(sizeof(audit_token_t) == POLTER_WEB_CONTROL_TOKEN_SIZE, "audit token ABI");
    audit_token_t token;
    if (!read_peer_token(fd, &token)) return false;
    memcpy(bytes, &token, sizeof(token));
    return true;
}

// This runs on a detached verifier using only a copy of the kernel token.
bool polter_app_web_control_verify(uint32_t role, const uint8_t *bytes)
{
    if (role < POLTER_WEB_CONTROL_COUNT || role > POLTER_WEB_CONTROL_ATTACH ||
        !polter_app_web_control_available()) return false;
    audit_token_t token;
    memcpy(&token, bytes, sizeof(token));
    SecCodeRef guest = copy_running_peer(&token);
    if (!guest) return false;
    bool matched = true;
    const SecCSFlags flags = kSecCSNoNetworkAccess;
    for (size_t i = 0; i <= sizeof(requirements) / sizeof(*requirements); ++i) {
        const char *source = i < sizeof(requirements) / sizeof(*requirements) ?
            requirements[i] : POLTER_WEB_DEBUGGER_BROKER_REQUIREMENT;
        SecRequirementRef requirement = make_requirement(source);
        if (!requirement) {
            matched = false;
            break;
        }
        const OSStatus status = SecCodeCheckValidity(guest, flags, requirement);
        CFRelease(requirement);
        if (status != (i == role ? errSecSuccess : errSecCSReqFailed)) {
            matched = false;
            break;
        }
    }
    CFRelease(guest);
    return matched;
}

// Only the connection worker may touch fd. Restore its flags for the
// business protocol. Darwin AF_UNIX does not reliably honor MSG_DONTWAIT.
int polter_app_web_control_transfer(int fd, bool output, uint8_t *bytes, size_t len)
{
    const int flags = fcntl(fd, F_GETFL);
    const int no_signal = 1;
    if (flags < 0 || (output && setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &no_signal, sizeof(no_signal)) != 0))
        return -1;
    if (!(flags & O_NONBLOCK) && fcntl(fd, F_SETFL, flags | O_NONBLOCK) != 0) return -1;
    const ssize_t amount = output ? send(fd, bytes, len, 0) : recv(fd, bytes, len, 0);
    const int saved = errno;
    if (!(flags & O_NONBLOCK) && fcntl(fd, F_SETFL, flags) != 0) return -1;
    if (amount < 0 && (saved == EAGAIN || saved == EWOULDBLOCK || saved == EINTR)) return 0;
    return amount > 0 ? (int)amount : -1;
}
