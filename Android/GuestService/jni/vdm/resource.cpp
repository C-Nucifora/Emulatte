#include <android/hardware_buffer.h>
#include <android/log.h>
#include <dlfcn.h>
#include <drm/drm.h>
#include <drm/virtgpu_drm.h>
#include <fcntl.h>
#include <gralloc_cb_bp.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <unistd.h>

#include <cerrno>
#include <cstring>

namespace {

// The native handle accessor is a system API in libnativewindow, outside the NDK.
const native_handle_t* nativeHandle(AHardwareBuffer* buffer) {
  using Accessor = const native_handle_t* (*)(const AHardwareBuffer*);
  static const auto getHandle = [] {
    void* library = dlopen("libnativewindow.so", RTLD_NOW | RTLD_LOCAL);
    return library ? reinterpret_cast<Accessor>(dlsym(library, "AHardwareBuffer_getNativeHandle"))
                   : nullptr;
  }();
  return getHandle ? getHandle(buffer) : nullptr;
}

// An NDK-only install can still get minigbm's first plane FD. The kernel discards
// any other SCM_RIGHTS descriptors that do not fit in the control buffer.
int firstPlane(AHardwareBuffer* buffer) {
  int pair[2];
  if (socketpair(AF_UNIX, SOCK_DGRAM | SOCK_CLOEXEC, 0, pair) < 0) return -1;
  int fd = -1;
  if (AHardwareBuffer_sendHandleToUnixSocket(buffer, pair[0]) == 0) {
    char byte;
    iovec data{&byte, sizeof(byte)};
    alignas(cmsghdr) char control[CMSG_LEN(sizeof(int))]{};
    msghdr msg{};
    msg.msg_iov = &data;
    msg.msg_iovlen = 1;
    msg.msg_control = control;
    msg.msg_controllen = sizeof(control);
    if (TEMP_FAILURE_RETRY(recvmsg(pair[1], &msg, MSG_CMSG_CLOEXEC)) > 0) {
      const auto* rights = CMSG_FIRSTHDR(&msg);
      if (rights && rights->cmsg_level == SOL_SOCKET && rights->cmsg_type == SCM_RIGHTS &&
          rights->cmsg_len == CMSG_LEN(sizeof(fd))) {
        memcpy(&fd, CMSG_DATA(rights), sizeof(fd));
      }
    }
  }
  close(pair[0]);
  close(pair[1]);
  return fd;
}

// As in Mesa's DrmVirtGpuDevice::importBlob. A private open means closing the
// descriptor drops exactly our GEM import, even if other readers use this BO.
uint32_t importResource(int plane) {
  int drm = open("/dev/dri/renderD128", O_RDWR | O_CLOEXEC);
  if (drm < 0) return 0;
  drm_prime_handle prime{};
  prime.fd = plane;
  drm_virtgpu_resource_info info{};
  if (TEMP_FAILURE_RETRY(ioctl(drm, DRM_IOCTL_PRIME_FD_TO_HANDLE, &prime)) == 0) {
    info.bo_handle = prime.handle;
    if (TEMP_FAILURE_RETRY(ioctl(drm, DRM_IOCTL_VIRTGPU_RESOURCE_INFO, &info)) < 0) {
      info.res_handle = 0;
    }
  }
  int saved = errno;
  close(drm);
  errno = saved;
  return info.res_handle;
}

}  // namespace

uint32_t hostResource(AHardwareBuffer* buffer) {
  const native_handle_t* handle = nativeHandle(buffer);
  if (const auto* cb = cb_handle_t::from(handle); cb && cb->hostHandle) {
    return cb->hostHandle;
  }
  // GrallocMinigbm::getHostHandle uses fds[0], not the gralloc allocation ID.
  int plane = handle && handle->numFds > 0 ? handle->data[0] : firstPlane(buffer);
  uint32_t resource = plane < 0 ? 0 : importResource(plane);
  if (!resource) {
    __android_log_print(ANDROID_LOG_ERROR, "EmulatteVDM", "virtgpu import failed: %s",
                        strerror(errno));
  }
  if ((!handle || handle->numFds == 0) && plane >= 0) close(plane);
  return resource;
}
