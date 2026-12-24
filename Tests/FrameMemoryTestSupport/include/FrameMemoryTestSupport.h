#pragma once

#include <mach/mach.h>
#include <stdbool.h>
#include <stdint.h>

int player_create_test_frames(const char *name);

// Sends one message of `size` bytes, up to 1024, with any ID. `inbox` is a port
// from player_broker_open. The message can carry a reply right made from it,
// and an extra send right to it in a descriptor, which needs at least 40 bytes.
kern_return_t player_send_test_message(mach_port_t port, mach_port_t inbox, int32_t id,
                                       uint32_t size, bool reply, bool descriptor);

// Counts every user reference to a port right in this process, so a leaked
// reference to a right that is already here shows up too.
uint64_t player_count_port_references(void);
