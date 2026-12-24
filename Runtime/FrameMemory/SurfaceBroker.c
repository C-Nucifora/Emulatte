#include "SurfaceBroker.h"

#include <IOSurface/IOSurfaceRef.h>
#include <bsm/libbsm.h>
#include <fcntl.h>
#include <servers/bootstrap.h>
#include <stdio.h>
#include <string.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

// No pixels or global IOSurface IDs cross this channel. The dedicated port
// identifies one pool. The kernel supplies the sender's audit trailer.
enum { request_v1 = 0x415601, reply_v1, handshake_ms = 4000 };

typedef struct {
    mach_msg_header_t header;
    mach_msg_body_t body;
    mach_msg_port_descriptor_t slots[3];
} PoolReply;

typedef struct {
    PoolReply message;
    mach_msg_max_trailer_t trailer;
} Envelope;

mach_port_t player_broker_open(const char *name) {
    mach_port_t port;
    if (mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &port) != KERN_SUCCESS)
        return MACH_PORT_NULL;
    if (mach_port_insert_right(mach_task_self(), port, port, MACH_MSG_TYPE_MAKE_SEND) != KERN_SUCCESS) {
        mach_port_mod_refs(mach_task_self(), port, MACH_PORT_RIGHT_RECEIVE, -1);
        return MACH_PORT_NULL;
    }
    // Unsandboxed development only. The name dies with the receive right.
    if (name) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        kern_return_t result = bootstrap_register(bootstrap_port, (char *)name, port);
#pragma clang diagnostic pop
        if (result != KERN_SUCCESS) {
            player_broker_close(port);
            return MACH_PORT_NULL;
        }
    }
    return port;
}

void player_broker_close(mach_port_t port) {
    mach_port_deallocate(mach_task_self(), port);
    mach_port_mod_refs(mach_task_self(), port, MACH_PORT_RIGHT_RECEIVE, -1);
}

static bool receive(Envelope *envelope, mach_port_t port, int id, size_t size,
                    audit_token_t *sender) {
    mach_msg_header_t *h = &envelope->message.header;
    mach_msg_option_t options = MACH_RCV_MSG | MACH_RCV_TIMEOUT |
        MACH_RCV_TRAILER_TYPE(MACH_MSG_TRAILER_FORMAT_0) |
        MACH_RCV_TRAILER_ELEMENTS(MACH_RCV_TRAILER_AUDIT);
    if (mach_msg(h, options, 0, sizeof(*envelope), port, handshake_ms, MACH_PORT_NULL))
        return false;
    if (h->msgh_id == id && h->msgh_size == size) {
        mach_msg_audit_trailer_t trailer;
        memcpy(&trailer, (char *)envelope + size, sizeof(trailer));
        if (trailer.msgh_trailer_size >= sizeof(trailer) &&
            audit_token_to_euid(trailer.msgh_audit) == geteuid()) {
            *sender = trailer.msgh_audit;
            return true;
        }
    }
    mach_msg_destroy(h);
    return false;
}

// Match DisplayLease's owner record and verify that an exclusive lock is
// still held. Session UUIDs are public and are never bearer credentials.
static bool owns_lease(const char *support, const char *session, uint64_t window, pid_t pid) {
    char path[PATH_MAX], owner[64], bytes[64];
    int length = snprintf(path, sizeof(path), "%s/Displays/%llu.lock", support, window);
    int count = snprintf(owner, sizeof(owner), "%s:%d", session, pid);
    if (length < 0 || (size_t)length >= sizeof(path) || count < 0 || (size_t)count >= sizeof(owner))
        return false;
    int fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) return false;
    struct stat st;
    bool valid = !fstat(fd, &st) && S_ISREG(st.st_mode) && st.st_uid == geteuid() &&
        !(st.st_mode & 0077) && flock(fd, LOCK_SH | LOCK_NB) == -1 && errno == EWOULDBLOCK &&
        read(fd, bytes, sizeof(bytes)) == count && !memcmp(bytes, owner, count);
    close(fd);
    return valid;
}

bool player_broker_send(mach_port_t port, int control, const char *session,
                        const char *support, uint64_t window, CFArrayRef surfaces) {
    if (CFArrayGetCount(surfaces) != 3) return false;
    Envelope request = {0};
    audit_token_t sender, peer;
    if (!receive(&request, port, request_v1, sizeof(mach_msg_header_t), &sender))
        return false;
    mach_msg_header_t *h = &request.message.header;
    socklen_t length = sizeof(peer);
    bool valid = !(h->msgh_bits & MACH_MSGH_BITS_COMPLEX) &&
        MACH_MSGH_BITS_REMOTE(h->msgh_bits) == MACH_MSG_TYPE_PORT_SEND_ONCE &&
        !getsockopt(control, SOL_LOCAL, LOCAL_PEERTOKEN, &peer, &length) &&
        length == sizeof(peer) && !memcmp(&peer, &sender, sizeof(peer)) &&
        owns_lease(support, session, window, audit_token_to_pid(sender));
    if (!valid) {
        mach_msg_destroy(h);
        return false;
    }

    PoolReply reply = {0};
    reply.header.msgh_id = reply_v1;
    reply.header.msgh_bits = MACH_MSGH_BITS_COMPLEX | MACH_MSGH_BITS(MACH_MSG_TYPE_MOVE_SEND_ONCE, 0);
    reply.header.msgh_remote_port = h->msgh_remote_port;
    reply.header.msgh_size = sizeof(reply);
    for (int i = 0; i < 3; i++) {
        IOSurfaceRef surface = (IOSurfaceRef)CFArrayGetValueAtIndex(surfaces, i);
        mach_port_t right = IOSurfaceCreateMachPort(surface);
        if (!right) {
            mach_msg_destroy(&reply.header);
            return false;
        }
        reply.slots[i].name = right;
        reply.slots[i].type = MACH_MSG_PORT_DESCRIPTOR;
        reply.slots[i].disposition = MACH_MSG_TYPE_MOVE_SEND;
        reply.body.msgh_descriptor_count++;
    }
    if (mach_msg(&reply.header, MACH_SEND_MSG | MACH_SEND_TIMEOUT, sizeof(reply),
                 0, MACH_PORT_NULL, handshake_ms, MACH_PORT_NULL)) {
        mach_msg_destroy(&reply.header);
        return false;
    }
    return true;
}

CFArrayRef player_broker_request(mach_port_t port, pid_t producer) {
    mach_port_t inbox = player_broker_open(NULL);
    if (!inbox) return NULL;
    mach_msg_header_t request = {
        .msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, MACH_MSG_TYPE_MAKE_SEND_ONCE),
        .msgh_remote_port = port, .msgh_local_port = inbox,
        .msgh_size = sizeof(request), .msgh_id = request_v1
    };
    CFMutableArrayRef result = NULL;
    Envelope envelope = {0};
    PoolReply *reply = &envelope.message;
    audit_token_t sender;
    if (!mach_msg(&request, MACH_SEND_MSG | MACH_SEND_TIMEOUT, sizeof(request),
                  0, MACH_PORT_NULL, handshake_ms, MACH_PORT_NULL) &&
        receive(&envelope, inbox, reply_v1, sizeof(*reply), &sender)) {
        if (audit_token_to_pid(sender) == producer &&
            (reply->header.msgh_bits & MACH_MSGH_BITS_COMPLEX) &&
            reply->body.msgh_descriptor_count == 3) {
            result = CFArrayCreateMutable(NULL, 3, &kCFTypeArrayCallBacks);
            for (int i = 0; i < 3; i++) {
                mach_msg_port_descriptor_t d = reply->slots[i];
                if (d.type != MACH_MSG_PORT_DESCRIPTOR || d.disposition != MACH_MSG_TYPE_PORT_SEND)
                    break;
                IOSurfaceRef surface = IOSurfaceLookupFromMachPort(d.name);
                if (!surface) break;
                CFArrayAppendValue(result, surface);
                CFRelease(surface);
            }
            if (CFArrayGetCount(result) != 3) {
                CFRelease(result);
                result = NULL;
            }
        }
        mach_msg_destroy(&reply->header);
    }
    player_broker_close(inbox);
    return result;
}

CFArrayRef player_broker_receive(const char *name, pid_t producer) {
    mach_port_t port;
    if (bootstrap_look_up(bootstrap_port, name, &port) != KERN_SUCCESS) return NULL;
    CFArrayRef surfaces = player_broker_request(port, producer);
    mach_port_deallocate(mach_task_self(), port);
    return surfaces;
}
