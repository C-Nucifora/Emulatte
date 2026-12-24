#pragma once

#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach.h>
#include <stdbool.h>
#include <stdint.h>
#include <sys/types.h>

// The usual time for one side of a handoff, from its first call to its last.
// The consumer may still be starting its broker thread when the offer arrives.
#define PLAYER_BROKER_TIMEOUT_MS 4000u

// One endpoint per offer. A null name requests an anonymous, inheritable port.
// The caller closes it after a single handoff, including on failure.
mach_port_t player_broker_open(const char *name);
void player_broker_close(mach_port_t port);

// Identifies the process at the other end of a control connection. Call this
// when the connection asks for surfaces, on the thread that owns it. A copy of
// the token stays correct after the descriptor is closed and its number reused,
// and a later process with the same ID has a different token.
bool player_broker_peer(int control, audit_token_t *peer);

// Hands three surfaces to `peer`. Requests from anyone else and malformed
// messages are dropped until the timeout. Returns false at once if the peer
// asks without holding the window's lease.
//
// The engine supplies the current session, in the canonical uppercase form, and
// the window from the manager, never a lease path or owner PID from the
// requester. Window 0 needs a lease too. The manager holds it.
bool player_broker_send(mach_port_t port, audit_token_t peer, const char *session,
                        const char *support, uint64_t window, CFArrayRef surfaces,
                        uint32_t timeout_ms);

// `producer` is the peer of the consumer's own control connection. Both calls
// block for up to the timeout, so give them a thread of their own.
CFArrayRef player_broker_receive(const char *name, audit_token_t producer,
                                 uint32_t timeout_ms) CF_RETURNS_RETAINED;
CFArrayRef player_broker_request(mach_port_t port, audit_token_t producer,
                                 uint32_t timeout_ms) CF_RETURNS_RETAINED;
