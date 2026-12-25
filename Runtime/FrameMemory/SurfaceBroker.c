#include "SurfaceBroker.h"

#include <IOSurface/IOSurfaceRef.h>
#include <bsm/libbsm.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <servers/bootstrap.h>
#include <stdio.h>
#include <string.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

// No pixels or global IOSurface IDs cross this channel. The dedicated port
// identifies one pool. The kernel supplies the sender's audit trailer.
enum { request_v1 = 0x415601, reply_v1 };

// O_CLOFORK, as in Runtime/FileLocks/LockFile.swift. A new process must not keep
// a copy of the shared lock below.
enum { close_on_fork = 0x08000000 };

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
    // Bootstrap names have a fixed size and longer ones would be cut short.
    if (name && strlen(name) >= BOOTSTRAP_MAX_NAME_LEN) return MACH_PORT_NULL;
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

bool player_broker_peer(int control, audit_token_t *peer) {
    socklen_t length = sizeof(*peer);
    return !getsockopt(control, SOL_LOCAL, LOCAL_PEERTOKEN, peer, &length) &&
        length == sizeof(*peer) && audit_token_to_euid(*peer) == geteuid();
}

static uint64_t now_ms(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000;
}

static mach_msg_timeout_t remaining(uint64_t deadline) {
    uint64_t now = now_ms();
    return deadline > now ? (mach_msg_timeout_t)(deadline - now) : 0;
}

typedef enum {
    MESSAGE_VALID,    // The caller owns the rights in the envelope.
    MESSAGE_DROPPED,  // Something else arrived. Its rights are gone.
    MESSAGE_NONE      // The deadline passed or the port cannot receive.
} Receipt;

static Receipt receive(Envelope *envelope, mach_port_t port, mach_msg_id_t id,
                       mach_msg_size_t size, const audit_token_t *peer, uint64_t deadline) {
    mach_msg_header_t *h = &envelope->message.header;
    // Without MACH_RCV_INTERRUPT the library restarts the whole timeout after
    // each signal. Without MACH_RCV_LARGE the kernel destroys oversized messages,
    // and without MACH_RCV_VOUCHER it keeps vouchers to itself.
    const mach_msg_option_t options = MACH_RCV_MSG | MACH_RCV_TIMEOUT | MACH_RCV_INTERRUPT |
        MACH_RCV_TRAILER_TYPE(MACH_MSG_TRAILER_FORMAT_0) |
        MACH_RCV_TRAILER_ELEMENTS(MACH_RCV_TRAILER_AUDIT);
    mach_msg_return_t code;
    do {
        memset(envelope, 0, sizeof(*envelope));
        code = mach_msg(h, options, 0, sizeof(*envelope), port, remaining(deadline),
                        MACH_PORT_NULL);
    } while (code == MACH_RCV_INTERRUPTED);
    if (code == MACH_RCV_TOO_LARGE) return MESSAGE_DROPPED;
    mach_msg_return_t kind = code & ~MACH_MSG_MASK;
    if (code != MACH_MSG_SUCCESS && kind != MACH_RCV_HEADER_ERROR && kind != MACH_RCV_BODY_ERROR)
        return MESSAGE_NONE;
    if (code == MACH_MSG_SUCCESS && h->msgh_id == id && h->msgh_size == size) {
        // Both sizes are whole words, so the trailer follows directly.
        mach_msg_audit_trailer_t trailer;
        memcpy(&trailer, (const char *)envelope + size, sizeof(trailer));
        if (trailer.msgh_trailer_type == MACH_MSG_TRAILER_FORMAT_0 &&
            trailer.msgh_trailer_size >= sizeof(trailer) &&
            !memcmp(&trailer.msgh_audit, peer, sizeof(*peer)))
            return MESSAGE_VALID;
    }
    mach_msg_destroy(h);
    return MESSAGE_DROPPED;
}

// Match DisplayLease's owner record and verify that an exclusive lock is
// still held. Session UUIDs are public and are never bearer credentials.
static bool owns_lease(const char *support, const char *session, uint64_t window, pid_t pid) {
    char path[PATH_MAX], owner[64], bytes[64];
    int length = snprintf(path, sizeof(path), "%s/Displays/%llu.lock", support, window);
    int count = snprintf(owner, sizeof(owner), "%s:%d", session, pid);
    if (length < 0 || (size_t)length >= sizeof(path) || count < 0 || (size_t)count >= sizeof(owner))
        return false;
    int fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | close_on_fork);
    if (fd < 0) return false;
    struct stat st;
    // Only another holder's exclusive lock makes the shared attempt fail.
    bool valid = !fstat(fd, &st) && S_ISREG(st.st_mode) && st.st_uid == geteuid() &&
        !(st.st_mode & 0077) && flock(fd, LOCK_SH | LOCK_NB) == -1 && errno == EWOULDBLOCK;
    if (valid) {
        ssize_t length_read;
        do {
            length_read = read(fd, bytes, sizeof(bytes));
        } while (length_read == -1 && errno == EINTR);
        valid = length_read == count && !memcmp(bytes, owner, (size_t)count);
    }
    close(fd);
    return valid;
}

bool player_broker_send(mach_port_t port, audit_token_t peer, const char *session,
                        const char *support, uint64_t window, CFArrayRef surfaces,
                        uint32_t timeout_ms) {
    if (!session || !support || !surfaces || CFArrayGetCount(surfaces) != 3) return false;
    for (CFIndex i = 0; i < 3; i++) {
        CFTypeRef surface = CFArrayGetValueAtIndex(surfaces, i);
        if (!surface || CFGetTypeID(surface) != IOSurfaceGetTypeID()) return false;
    }
    uint64_t deadline = now_ms() + timeout_ms;
    Envelope request;
    mach_msg_header_t *h = &request.message.header;
    // The service name is no secret, so anyone may write to the port first.
    for (;;) {
        Receipt receipt = receive(&request, port, request_v1, sizeof(*h), &peer, deadline);
        if (receipt == MESSAGE_NONE) return false;
        if (receipt == MESSAGE_VALID) {
            if (MACH_MSGH_BITS_REMOTE(h->msgh_bits) == MACH_MSG_TYPE_PORT_SEND_ONCE &&
                MACH_PORT_VALID(h->msgh_remote_port))
                break;
            mach_msg_destroy(h);
        }
        if (now_ms() >= deadline) return false;
    }
    if (!owns_lease(support, session, window, audit_token_to_pid(peer))) {
        mach_msg_destroy(h);
        return false;
    }
    // Take the reply right, then release anything else that came along.
    mach_port_t destination = h->msgh_remote_port;
    h->msgh_remote_port = MACH_PORT_NULL;
    mach_msg_destroy(h);

    PoolReply reply = {0};
    reply.header.msgh_id = reply_v1;
    reply.header.msgh_bits = MACH_MSGH_BITS_COMPLEX | MACH_MSGH_BITS(MACH_MSG_TYPE_MOVE_SEND_ONCE, 0);
    reply.header.msgh_remote_port = destination;
    reply.header.msgh_size = sizeof(reply);
    for (int i = 0; i < 3; i++) {
        IOSurfaceRef surface = (IOSurfaceRef)CFArrayGetValueAtIndex(surfaces, i);
        mach_port_t right = IOSurfaceCreateMachPort(surface);
        if (!MACH_PORT_VALID(right)) {
            mach_msg_destroy(&reply.header);
            return false;
        }
        reply.slots[i].name = right;
        reply.slots[i].type = MACH_MSG_PORT_DESCRIPTOR;
        reply.slots[i].disposition = MACH_MSG_TYPE_MOVE_SEND;
        reply.body.msgh_descriptor_count++;
    }
    // A send-once right never waits for queue space.
    if (mach_msg(&reply.header, MACH_SEND_MSG | MACH_SEND_TIMEOUT, sizeof(reply),
                 0, MACH_PORT_NULL, remaining(deadline), MACH_PORT_NULL)) {
        mach_msg_destroy(&reply.header);
        return false;
    }
    return true;
}

static CFArrayRef copy_surfaces(const PoolReply *reply) {
    if (!(reply->header.msgh_bits & MACH_MSGH_BITS_COMPLEX) ||
        reply->body.msgh_descriptor_count != 3)
        return NULL;
    CFMutableArrayRef result = CFArrayCreateMutable(NULL, 3, &kCFTypeArrayCallBacks);
    if (!result) return NULL;
    for (int i = 0; i < 3; i++) {
        mach_msg_port_descriptor_t d = reply->slots[i];
        IOSurfaceRef surface = NULL;
        // The type sits at the same offset in every descriptor. Stop at the
        // first other kind, because the ones after it are not aligned to slots.
        if (d.type == MACH_MSG_PORT_DESCRIPTOR && d.disposition == MACH_MSG_TYPE_PORT_SEND &&
            MACH_PORT_VALID(d.name))
            surface = IOSurfaceLookupFromMachPort(d.name);
        if (!surface) {
            CFRelease(result);
            return NULL;
        }
        CFArrayAppendValue(result, surface);
        CFRelease(surface);
    }
    return result;
}

CFArrayRef player_broker_request(mach_port_t port, audit_token_t producer, uint32_t timeout_ms) {
    uint64_t deadline = now_ms() + timeout_ms;
    mach_port_t inbox = player_broker_open(NULL);
    if (!inbox) return NULL;
    mach_msg_header_t request = {
        .msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, MACH_MSG_TYPE_MAKE_SEND_ONCE),
        .msgh_remote_port = port, .msgh_local_port = inbox,
        .msgh_size = sizeof(request), .msgh_id = request_v1
    };
    CFArrayRef result = NULL;
    if (mach_msg(&request, MACH_SEND_MSG | MACH_SEND_TIMEOUT, sizeof(request),
                 0, MACH_PORT_NULL, remaining(deadline), MACH_PORT_NULL)) {
        // A send that times out hands back both rights it had made. The reply
        // right is ours to release, because mach_msg_destroy skips that field.
        if (MACH_MSGH_BITS_LOCAL(request.msgh_bits) == MACH_MSG_TYPE_PORT_SEND_ONCE &&
            MACH_PORT_VALID(request.msgh_local_port))
            mach_port_deallocate(mach_task_self(), request.msgh_local_port);
        mach_msg_destroy(&request);
    } else {
        // Only the one reply right can reach the inbox, so the first message
        // decides. If the producer drops the request, that is the kernel's
        // notice that the right died, and there is no need to wait longer.
        Envelope envelope;
        if (receive(&envelope, inbox, reply_v1, sizeof(PoolReply), &producer, deadline) ==
            MESSAGE_VALID) {
            result = copy_surfaces(&envelope.message);
            mach_msg_destroy(&envelope.message.header);
        }
    }
    player_broker_close(inbox);
    return result;
}

CFArrayRef player_broker_receive(const char *name, audit_token_t producer, uint32_t timeout_ms) {
    mach_port_t port = MACH_PORT_NULL;
    if (!name || strlen(name) >= BOOTSTRAP_MAX_NAME_LEN ||
        bootstrap_look_up(bootstrap_port, name, &port) != KERN_SUCCESS)
        return NULL;
    CFArrayRef surfaces = player_broker_request(port, producer, timeout_ms);
    mach_port_deallocate(mach_task_self(), port);
    return surfaces;
}
