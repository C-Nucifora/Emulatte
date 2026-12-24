#pragma once

#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach.h>
#include <stdbool.h>
#include <sys/types.h>

// One endpoint per offer. A null name requests an anonymous, inheritable port.
// The caller closes it after a single handoff, including on failure.
mach_port_t player_broker_open(const char *name);
void player_broker_close(mach_port_t port);

// The engine supplies its accepted control socket and the current session and
// window from the manager, never a lease path or owner PID from the requester.
bool player_broker_send(mach_port_t port, int control, const char *session,
                        const char *support, uint64_t window, CFArrayRef surfaces);
CFArrayRef player_broker_receive(const char *name, pid_t producer) CF_RETURNS_RETAINED;
CFArrayRef player_broker_request(mach_port_t port, pid_t producer) CF_RETURNS_RETAINED;
