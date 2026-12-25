#include <android/hardware_buffer.h>
#include <android/native_window_jni.h>
#include <jni.h>
#include <media/NdkImageReader.h>
#include <poll.h>
#include <sys/eventfd.h>
#include <unistd.h>

#include <memory>
#include <mutex>

#include "rows.h"

uint32_t hostResource(AHardwareBuffer* buffer);

namespace {

using Image = std::unique_ptr<AImage, decltype(&AImage_delete)>;

struct Reader {
  AImageReader* source = nullptr;
  int wake = eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK);
  uint32_t width = 0, height = 0;
  bool cpu = false;
  std::mutex mutex;
  bool retired = false;
  bool failed = false;
  Image pending{nullptr, AImage_delete};

  // Only the frame connection touches the acquired image and its mapping.
  Image current{nullptr, AImage_delete};
  AHardwareBuffer* locked = nullptr;
  const jbyte* pixels = nullptr;
  size_t stride = 0;

  void signal() {
    uint64_t one = 1;
    TEMP_FAILURE_RETRY(write(wake, &one, sizeof(one)));
  }

  void retire() {
    std::lock_guard lock(mutex);
    retired = true;
    pending.reset();
    signal();
  }

  void release() {
    if (locked) AHardwareBuffer_unlock(locked, nullptr);
    locked = nullptr;
    pixels = nullptr;
    current.reset();
  }

  ~Reader() {
    // Exclude acquisitions before delete joins the callback looper under its own lock.
    retire();
    release();
    if (source) AImageReader_delete(source);
    if (wake >= 0) close(wake);
  }
};

void available(void* context, AImageReader* source) {
  auto& reader = *static_cast<Reader*>(context);
  std::lock_guard lock(reader.mutex);
  if (reader.retired) return;
  AImage* image = nullptr;
  // The synchronous API waits on the acquire fence before returning each image.
  media_status_t status = AImageReader_acquireLatestImage(source, &image);
  if (status == AMEDIA_IMGREADER_NO_BUFFER_AVAILABLE) return;
  reader.failed = status != AMEDIA_OK || !image;
  reader.pending.reset(image);
  reader.signal();
}

Reader& reader(jlong token) {
  return *reinterpret_cast<Reader*>(token);
}

jlong prepare(Reader& r) {
  AHardwareBuffer* buffer = nullptr;
  if (AImage_getHardwareBuffer(r.current.get(), &buffer) != AMEDIA_OK || !buffer) return -2;
  AHardwareBuffer_Desc desc{};
  AHardwareBuffer_describe(buffer, &desc);
  if (desc.format != AHARDWAREBUFFER_FORMAT_R8G8B8A8_UNORM ||
      desc.width != r.width || desc.height != r.height || desc.layers != 1) {
    return -3;
  }
  if (!r.cpu) {
    uint32_t resource = hostResource(buffer);
    return resource ? static_cast<jlong>(resource) : -4;
  }
  void* pixels = nullptr;
  if (desc.stride < desc.width ||
      AHardwareBuffer_lock(buffer, AHARDWAREBUFFER_USAGE_CPU_READ_OFTEN, -1, nullptr, &pixels)) {
    return -5;
  }
  r.locked = buffer;
  r.pixels = static_cast<const jbyte*>(pixels);
  r.stride = static_cast<size_t>(desc.stride) * 4;
  return 0;
}

}  // namespace

#define VDM(method) Java_org_local_emulatte_guest_vdm_FrameStream_##method

extern "C" JNIEXPORT jlong JNICALL VDM(create)(JNIEnv*, jclass, jint width, jint height,
                                              jboolean cpu) {
  auto r = std::make_unique<Reader>();
  r->width = width;
  r->height = height;
  r->cpu = cpu;
  uint64_t usage = cpu ? AHARDWAREBUFFER_USAGE_CPU_READ_OFTEN
                       : AHARDWAREBUFFER_USAGE_GPU_SAMPLED_IMAGE;
  // A held image, a pending image and the two free slots acquireLatestImage needs.
  if (r->wake < 0 || AImageReader_newWithUsage(width, height, AIMAGE_FORMAT_RGBA_8888, usage, 4,
                                              &r->source) != AMEDIA_OK) {
    return 0;
  }
  AImageReader_ImageListener listener{r.get(), available};
  if (AImageReader_setImageListener(r->source, &listener) != AMEDIA_OK) return 0;
  return reinterpret_cast<jlong>(r.release());
}

extern "C" JNIEXPORT jobject JNICALL VDM(getSurface)(JNIEnv* env, jclass, jlong token) {
  ANativeWindow* window = nullptr;
  if (AImageReader_getWindow(reader(token).source, &window) != AMEDIA_OK) return nullptr;
  return ANativeWindow_toSurface(env, window);
}

extern "C" JNIEXPORT jlong JNICALL VDM(acquire)(JNIEnv*, jclass, jlong token, jint socket) {
  auto& r = reader(token);
  pollfd fds[] = {{r.wake, POLLIN, 0}, {socket, POLLIN, 0}};
  for (;;) {
    if (TEMP_FAILURE_RETRY(poll(fds, 2, -1)) < 0 || fds[1].revents) return -1;
    std::lock_guard lock(r.mutex);
    uint64_t count;
    TEMP_FAILURE_RETRY(read(r.wake, &count, sizeof(count)));
    if (r.retired) return -1;
    if (r.failed) return -2;
    if (r.pending) {
      r.current = std::move(r.pending);
      break;
    }
  }
  jlong result = prepare(r);
  if (result < 0) r.release();
  return result;
}

extern "C" JNIEXPORT void JNICALL VDM(copyPixels)(JNIEnv* env, jclass, jlong token, jlong offset,
                                                 jbyteArray data, jint length) {
  auto& r = reader(token);
  const size_t row = static_cast<size_t>(r.width) * 4;
  if (!r.pixels || length < 0 || length > env->GetArrayLength(data) || offset < 0 ||
      static_cast<size_t>(offset) + length > row * r.height) {
    env->ThrowNew(env->FindClass("java/lang/IllegalStateException"), "invalid pixel range");
    return;
  }
  for (int done = 0; done < length;) {
    const auto span = vdm::nextSpan(offset + done, length - done, row, r.stride);
    env->SetByteArrayRegion(data, done, span.count, r.pixels + span.source);
    if (env->ExceptionCheck()) return;
    done += span.count;
  }
}

extern "C" JNIEXPORT void JNICALL VDM(release)(JNIEnv*, jclass, jlong token) {
  reader(token).release();
}

extern "C" JNIEXPORT void JNICALL VDM(retire)(JNIEnv*, jclass, jlong token) {
  reader(token).retire();
}

extern "C" JNIEXPORT void JNICALL VDM(destroy)(JNIEnv*, jclass, jlong token) {
  delete &reader(token);
}
