#include "FrameMemoryTestSupport.h"

#include <fcntl.h>
#include <sys/mman.h>

int player_create_test_frames(const char *name) {
    return shm_open(name, O_RDWR | O_CREAT | O_EXCL, 0600);
}

kern_return_t player_send_test_message(mach_port_t port, mach_port_t inbox, int32_t id,
                                       uint32_t size, bool reply, bool descriptor) {
    union {
        struct {
            mach_msg_header_t header;
            mach_msg_body_t body;
            mach_msg_port_descriptor_t port;
        } parts;
        uint8_t bytes[1024];
    } message = {0};
    mach_msg_header_t *h = &message.parts.header;
    if (size < sizeof(*h) || size > sizeof(message) || (descriptor && size < sizeof(message.parts)))
        return KERN_INVALID_ARGUMENT;
    h->msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, reply ? MACH_MSG_TYPE_MAKE_SEND_ONCE : 0);
    h->msgh_remote_port = port;
    h->msgh_local_port = reply ? inbox : MACH_PORT_NULL;
    h->msgh_size = size;
    h->msgh_id = id;
    if (descriptor) {
        h->msgh_bits |= MACH_MSGH_BITS_COMPLEX;
        message.parts.body.msgh_descriptor_count = 1;
        message.parts.port.name = inbox;
        message.parts.port.disposition = MACH_MSG_TYPE_COPY_SEND;
        message.parts.port.type = MACH_MSG_PORT_DESCRIPTOR;
    }
    // The receiver drains the queue, which holds five messages.
    return mach_msg(h, MACH_SEND_MSG | MACH_SEND_TIMEOUT, size, 0, MACH_PORT_NULL, 5000,
                    MACH_PORT_NULL);
}

uint64_t player_count_port_references(void) {
    mach_port_name_array_t names = NULL;
    mach_port_type_array_t types = NULL;
    mach_msg_type_number_t name_count = 0, type_count = 0;
    if (mach_port_names(mach_task_self(), &names, &name_count, &types, &type_count) != KERN_SUCCESS)
        return 0;
    const mach_port_right_t rights[] = {
        MACH_PORT_RIGHT_SEND, MACH_PORT_RIGHT_RECEIVE, MACH_PORT_RIGHT_SEND_ONCE,
        MACH_PORT_RIGHT_DEAD_NAME
    };
    uint64_t total = 0;
    for (mach_msg_type_number_t i = 0; i < name_count; i++) {
        for (size_t r = 0; r < sizeof(rights) / sizeof(rights[0]); r++) {
            mach_port_urefs_t references = 0;
            if ((types[i] & MACH_PORT_TYPE(rights[r])) &&
                mach_port_get_refs(mach_task_self(), names[i], rights[r], &references) == KERN_SUCCESS)
                total += references;
        }
    }
    vm_deallocate(mach_task_self(), (vm_address_t)names, name_count * sizeof(*names));
    vm_deallocate(mach_task_self(), (vm_address_t)types, type_count * sizeof(*types));
    return total;
}
