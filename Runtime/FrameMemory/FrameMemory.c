#include "FrameMemory.h"

#include <fcntl.h>
#include <stdatomic.h>
#include <sys/mman.h>

int player_open_frames(const char *name) {
    return shm_open(name, O_RDONLY);
}

uint64_t player_frame_sequence(const void *counter) {
    const _Atomic(uint64_t) *sequence = counter;
    return atomic_load_explicit(sequence, memory_order_acquire);
}
