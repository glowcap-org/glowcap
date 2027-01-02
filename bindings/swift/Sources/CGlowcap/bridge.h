#include "../../../../include/glowcap_net_transport_iroh.h"
#include "../../../../include/glowcap_net_transport_onion.h"
#include "../../../../include/glowcap_driver.h"
#include "../../../../include/glowcap_net_transport_tcp.h"

#include <errno.h>
#include <poll.h>
#include <sys/random.h>

// Return the OS error before another call can overwrite it.
static inline int glowcap_swift_entropy(void *buffer, size_t count) {
    return getentropy(buffer, count) == 0 ? 0 : errno;
}

// Volatile stores keep the wipe observable after the Host copies the seed.
static inline void glowcap_swift_wipe(volatile uint8_t *buffer, size_t count) {
    for (size_t i = 0; i < count; ++i) buffer[i] = 0;
}

// Do not restart an interrupted wait. Swift must recheck cancellation and time.
static inline int glowcap_swift_wait(int fd, int timeout_ms) {
    struct pollfd ready = { .fd = fd, .events = POLLIN };
    if (poll(&ready, 1, timeout_ms) < 0) return errno == EINTR ? 0 : errno;
    if (ready.revents & POLLNVAL) return EBADF;
    return ready.revents & (POLLERR | POLLHUP) ? EIO : 0;
}
