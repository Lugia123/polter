#ifndef POLTER_WEB_DEBUGGER_MACOS_PEER_SIGNATURE_H
#define POLTER_WEB_DEBUGGER_MACOS_PEER_SIGNATURE_H

#ifdef __cplusplus
extern "C" {
#endif

enum polter_web_debugger_peer_role {
    POLTER_WEB_DEBUGGER_PEER_APP,
    POLTER_WEB_DEBUGGER_PEER_HOST,
};

enum polter_web_debugger_peer_signature {
    POLTER_WEB_DEBUGGER_SIGNATURE_REJECTED = 0,
    POLTER_WEB_DEBUGGER_SIGNATURE_MATCHED,
    POLTER_WEB_DEBUGGER_SIGNATURE_UNCONFIGURED,
};

// Call with a connected Unix stream whose descriptor is exclusively owned
// and stays open throughout the check. The caller selects the expected role
// from its local protocol role. Only MATCHED passes the signature gate.
// The caller must still verify the user-selected instance on this same
// connection before permitting any Web Debugger messages.
enum polter_web_debugger_peer_signature polter_web_debugger_check_peer_signature(
    int socket_fd, enum polter_web_debugger_peer_role expected_role);

#ifdef __cplusplus
}
#endif

#endif
