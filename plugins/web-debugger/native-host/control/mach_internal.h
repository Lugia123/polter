#ifndef POLTER_WEB_DEBUGGER_MACH_INTERNAL_H
#define POLTER_WEB_DEBUGGER_MACH_INTERNAL_H

#ifdef POLTER_WEB_DEBUGGER_USE_RELEASE_HEADER
#include <polter-web-debugger-release.h>
#endif

#include "mach_control.h"
#include <Security/SecCode.h>
#include <Security/SecRequirement.h>
#include <bsm/libbsm.h>
#include <stdbool.h>

#ifndef POLTER_WEB_DEBUGGER_APP_MACH_SERVICE
#define POLTER_WEB_DEBUGGER_APP_MACH_SERVICE ""
#endif
#ifndef POLTER_WEB_DEBUGGER_HOST_MACH_SERVICE
#define POLTER_WEB_DEBUGGER_HOST_MACH_SERVICE ""
#endif
#ifndef POLTER_WEB_DEBUGGER_BROKER_REQUIREMENT
#define POLTER_WEB_DEBUGGER_BROKER_REQUIREMENT ""
#endif

enum { POLTER_MACH_HELLO = 0x100 };

struct polter_mach_session {
    uid_t uid;
    au_asid_t asid;
};

struct polter_mach_packet {
    mach_port_t source; // one received send reference, owned by the caller
    mach_port_t destination;
    audit_token_t token;
    struct polter_web_control_message message;
};

bool polter_mach_get_session(struct polter_mach_session *);
bool polter_mach_same_session(struct polter_mach_session, audit_token_t);
SecRequirementRef polter_mach_requirement(const char *);
SecCodeRef polter_mach_guest(audit_token_t);
bool polter_mach_verify(audit_token_t, SecRequirementRef);

// 1 for a control packet, 0 timeout/invalid packet, -1 transport failure,
// -2 verified kernel no-senders notification on the specified private port.
int polter_mach_receive(mach_port_t endpoint, mach_port_t no_senders,
                        mach_msg_timeout_t timeout, struct polter_mach_packet *);
bool polter_mach_send(mach_port_t destination, mach_port_t reply,
                      const struct polter_web_control_message *);

#endif
