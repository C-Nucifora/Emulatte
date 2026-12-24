#include "FrameMemoryTestSupport.h"

#include <fcntl.h>
#include <sys/mman.h>

int player_create_test_frames(const char *name) {
    return shm_open(name, O_RDWR | O_CREAT | O_EXCL, 0600);
}
