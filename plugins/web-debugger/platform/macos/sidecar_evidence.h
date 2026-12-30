#ifndef POLTER_WEB_DEBUGGER_MACOS_SIDECAR_EVIDENCE_H
#define POLTER_WEB_DEBUGGER_MACOS_SIDECAR_EVIDENCE_H

#include <stdint.h>
#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

struct polter_macos_process_identity {
    pid_t pid;
    int pid_version;
    uint64_t start_seconds;
    uint64_t start_microseconds;
};

struct polter_macos_sidecar_evidence {
    struct polter_macos_process_identity sidecar;
    struct polter_macos_process_identity parent;
};

enum polter_macos_sidecar_result {
    POLTER_MACOS_SIDECAR_UNAVAILABLE = 0,
    POLTER_MACOS_SIDECAR_REJECTED,
    POLTER_MACOS_SIDECAR_CANDIDATE,
};

// The caller owns the exact connected Unix stream throughout collection.
// managed_parent is one unambiguous, independently verified, live launch
// record from the trusted launcher after exec, never an IPC-supplied value.
// CANDIDATE is a point-in-time observation. Revalidate the launch and stream
// before using it. This API does not establish conversation or session identity.
// On failure, evidence is cleared. The caller serializes the launch record
// with its own lifecycle and must supply stable storage for both arguments.
enum polter_macos_sidecar_result polter_macos_collect_sidecar_evidence(
    int socket_fd,
    const struct polter_macos_process_identity *managed_parent,
    struct polter_macos_sidecar_evidence *evidence);

#ifdef POLTER_MACOS_SIDECAR_TEST
// Checks the fail-closed public entry with no live peer or publisher trust.
int polter_macos_sidecar_negative_test(void);
#endif

#ifdef __cplusplus
}
#endif

#endif
