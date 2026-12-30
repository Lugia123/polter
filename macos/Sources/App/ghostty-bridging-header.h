// C imports here are exposed to Swift.

#import "ObjCExceptionCatcher.h"
#import "VibrantLayer.h"
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// Main-thread interface to the independent DOM consent in the embedded core.
size_t ghostty_app_dom_debugger_pending(void *app, char *buf, size_t cap);
uint32_t ghostty_app_dom_debugger_status(void *app, uint64_t request);
bool ghostty_app_dom_debugger_confirm(void *app, uint64_t request, uint64_t candidate);
bool ghostty_app_dom_debugger_revoke(void *app, uint64_t request);
