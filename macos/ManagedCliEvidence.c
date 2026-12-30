#include "polter_managed_cli_signing.h"
#include "../plugins/web-debugger/platform/macos/sidecar_evidence.c"

// The launcher records pid and start time before it arms the reaper. Get
// the exec'd generation's audit token here, on the sidecar connection.
bool polter_macos_verify_managed_cli(int fd, int pid, uint64_t started)
{
    if (POLTER_WEB_DEBUGGER_SIDECAR_REQUIREMENT[0] == '\0' || pid <= 1) return false;
    struct process_sample parent;
    if (!sample_process(pid, &parent)) return false;
    if (parent.identity.start_seconds != started / 1000000 ||
        parent.identity.start_microseconds != started % 1000000) return false;

    struct polter_macos_sidecar_evidence evidence;
    return polter_macos_collect_sidecar_evidence(fd, &parent.identity, &evidence) ==
        POLTER_MACOS_SIDECAR_CANDIDATE;
}
