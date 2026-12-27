#include "ConnectionBroker.h"

#include <bsm/libbsm.h>
#include <servers/bootstrap.h>
#include <string.h>
#include <sys/fileport.h>
#include <time.h>
#include <unistd.h>

enum { request_id = 0x415701, answer_id, version = 1 };

typedef struct {
    mach_msg_header_t header;
    uint32_t version;
    uint32_t kind;
} Request;

typedef struct {
    mach_msg_header_t header;
    mach_msg_body_t body;
    mach_msg_port_descriptor_t socket;
} Answer;

typedef union {
    mach_msg_header_t header;
    struct {
        Request message;
        mach_msg_max_trailer_t trailer;
    } request;
    struct {
        Answer message;
        mach_msg_max_trailer_t trailer;
    } answer;
} Envelope;

mach_port_t player_connections_open(const char *name) {
    mach_port_t port;
    // Bootstrap names have a fixed size and longer ones would be cut short.
    if (!name || strlen(name) >= BOOTSTRAP_MAX_NAME_LEN) return MACH_PORT_NULL;
    if (mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &port) != KERN_SUCCESS)
        return MACH_PORT_NULL;
    if (mach_port_insert_right(mach_task_self(), port, port, MACH_MSG_TYPE_MAKE_SEND) != KERN_SUCCESS) {
        mach_port_mod_refs(mach_task_self(), port, MACH_PORT_RIGHT_RECEIVE, -1);
        return MACH_PORT_NULL;
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    kern_return_t result = bootstrap_register(bootstrap_port, (char *)name, port);
#pragma clang diagnostic pop
    if (result != KERN_SUCCESS) {
        player_connections_close(port);
        return MACH_PORT_NULL;
    }
    return port;
}

void player_connections_close(mach_port_t port) {
    mach_port_deallocate(mach_task_self(), port);
    mach_port_mod_refs(mach_task_self(), port, MACH_PORT_RIGHT_RECEIVE, -1);
}

static uint64_t now_ms(void) {
    // Time that the Mac sleeps doesn't count.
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

// The same rules as in Runtime/FrameMemory/SurfaceBroker.c.
static Receipt receive(Envelope *envelope, mach_port_t port, mach_msg_id_t id,
                       mach_msg_size_t size, uint64_t deadline, audit_token_t *peer) {
    mach_msg_header_t *h = &envelope->header;
    // Without MACH_RCV_LARGE the kernel destroys oversized messages.
    const mach_msg_option_t options = MACH_RCV_MSG | MACH_RCV_INTERRUPT | MACH_RCV_TIMEOUT |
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
            audit_token_to_euid(trailer.msgh_audit) == geteuid()) {
            *peer = trailer.msgh_audit;
            return MESSAGE_VALID;
        }
    }
    mach_msg_destroy(h);
    return MESSAGE_DROPPED;
}

bool player_connections_next(mach_port_t port, PlayerConnectionRequest *request) {
    for (;;) {
        Envelope envelope;
        Receipt receipt =
            receive(&envelope, port, request_id, sizeof(Request), 0, &request->peer);
        if (receipt == MESSAGE_NONE) return false;
        if (receipt == MESSAGE_DROPPED) continue;
        mach_msg_header_t *h = &envelope.header;
        if (!(h->msgh_bits & MACH_MSGH_BITS_COMPLEX) &&
            envelope.request.message.version == version &&
            MACH_MSGH_BITS_REMOTE(h->msgh_bits) == MACH_MSG_TYPE_PORT_SEND_ONCE &&
            MACH_PORT_VALID(h->msgh_remote_port)) {
            request->kind = envelope.request.message.kind;
            // Take the reply right, then release anything else that came along.
            request->reply = h->msgh_remote_port;
            h->msgh_remote_port = MACH_PORT_NULL;
            mach_msg_destroy(h);
            return true;
        }
        mach_msg_destroy(h);
    }
}

bool player_connections_answer(mach_port_t reply, int descriptor) {
    fileport_t port = MACH_PORT_NULL;
    if (fileport_makeport(descriptor, &port) != 0) {
        mach_port_deallocate(mach_task_self(), reply);
        return false;
    }
    Answer answer = {
        .header = {
            .msgh_bits = MACH_MSGH_BITS_COMPLEX | MACH_MSGH_BITS(MACH_MSG_TYPE_MOVE_SEND_ONCE, 0),
            .msgh_remote_port = reply, .msgh_size = sizeof(answer), .msgh_id = answer_id
        },
        .body = {.msgh_descriptor_count = 1},
        .socket = {
            .name = port, .disposition = MACH_MSG_TYPE_MOVE_SEND, .type = MACH_MSG_PORT_DESCRIPTOR
        }
    };
    // A send-once right never waits for queue space.
    if (mach_msg(&answer.header, MACH_SEND_MSG | MACH_SEND_TIMEOUT, sizeof(answer), 0,
                 MACH_PORT_NULL, 0, MACH_PORT_NULL)) {
        mach_msg_destroy(&answer.header);
        return false;
    }
    return true;
}

int player_connections_ask(const char *name, uint32_t kind, uint32_t timeout_ms,
                           audit_token_t *manager) {
    uint64_t deadline = now_ms() + timeout_ms;
    mach_port_t port = MACH_PORT_NULL, inbox = MACH_PORT_NULL;
    if (!name || strlen(name) >= BOOTSTRAP_MAX_NAME_LEN ||
        bootstrap_look_up(bootstrap_port, name, &port) != KERN_SUCCESS)
        return -1;
    int descriptor = -1;
    if (mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &inbox) == KERN_SUCCESS) {
        Request request = {
            .header = {
                .msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, MACH_MSG_TYPE_MAKE_SEND_ONCE),
                .msgh_remote_port = port, .msgh_local_port = inbox,
                .msgh_size = sizeof(request), .msgh_id = request_id
            },
            .version = version, .kind = kind
        };
        // The manager's exit ends both steps at once, because its port dies with
        // it, and so does the only right to answer.
        Envelope envelope;
        mach_msg_return_t sent =
            mach_msg(&request.header, MACH_SEND_MSG | MACH_SEND_TIMEOUT, sizeof(request), 0,
                     MACH_PORT_NULL, remaining(deadline), MACH_PORT_NULL);
        Receipt receipt = MESSAGE_NONE;
        if (sent) {
            // A send that times out hands back the rights it had made. The reply
            // right is ours to release, because mach_msg_destroy skips that field.
            if (MACH_MSGH_BITS_LOCAL(request.header.msgh_bits) == MACH_MSG_TYPE_PORT_SEND_ONCE &&
                MACH_PORT_VALID(request.header.msgh_local_port))
                mach_port_deallocate(mach_task_self(), request.header.msgh_local_port);
            mach_msg_destroy(&request.header);
        } else {
            receipt = receive(&envelope, inbox, answer_id, sizeof(Answer), deadline, manager);
        }
        if (receipt == MESSAGE_NONE && !remaining(deadline))
            descriptor = PLAYER_CONNECTIONS_TIMED_OUT;
        if (receipt == MESSAGE_VALID) {
            Answer *answer = &envelope.answer.message;
            if ((answer->header.msgh_bits & MACH_MSGH_BITS_COMPLEX) &&
                answer->body.msgh_descriptor_count == 1 &&
                answer->socket.type == MACH_MSG_PORT_DESCRIPTOR &&
                answer->socket.disposition == MACH_MSG_TYPE_PORT_SEND)
                descriptor = fileport_makefd(answer->socket.name);
            mach_msg_destroy(&answer->header);
        }
        mach_port_mod_refs(mach_task_self(), inbox, MACH_PORT_RIGHT_RECEIVE, -1);
    }
    mach_port_deallocate(mach_task_self(), port);
    return descriptor;
}
