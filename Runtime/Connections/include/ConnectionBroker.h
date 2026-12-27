#pragma once

#include <mach/mach.h>
#include <stdbool.h>
#include <stdint.h>

// The one named way into the manager. A launcher asks here for its private link,
// a socket that comes back inside the answer. Docs/Design/Admission.md explains it.

typedef struct {
    // From the kernel, never from the message.
    audit_token_t peer;
    uint32_t kind;
    // Answers once. Give it to player_connections_answer or deallocate it, which
    // tells the other side that it was refused.
    mach_port_t reply;
} PlayerConnectionRequest;

// Registers the name in this login session. The name goes with the port.
mach_port_t player_connections_open(const char *name);
void player_connections_close(mach_port_t port);

// Takes the next request without waiting. Anything malformed, and anything from
// another user, is dropped with its rights. Returns false if nothing is left.
bool player_connections_next(mach_port_t port, PlayerConnectionRequest *request);

// Passes the socket on and uses up the reply right. The caller still has to
// close its own descriptor.
bool player_connections_answer(mach_port_t reply, int descriptor);

// Asks for a link and waits until the manager answers, refuses or exits, or the
// time is over. Returns a descriptor that child processes don't inherit, -1 or
// PLAYER_CONNECTIONS_TIMED_OUT. Check `manager`, the process that answered,
// before using it.
#define PLAYER_CONNECTIONS_TIMED_OUT (-2)
int player_connections_ask(const char *name, uint32_t kind, uint32_t timeout_ms,
                           audit_token_t *manager);
