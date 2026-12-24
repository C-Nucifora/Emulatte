#pragma once

#include <stdint.h>

/// Swift cannot import Darwin's variadic shm_open directly.
int player_open_frames(const char *name);

/// Reads the producer's aligned, little-endian AtomicU64 sequence number.
uint64_t player_frame_sequence(const void *counter);

#include "SurfaceBroker.h"
