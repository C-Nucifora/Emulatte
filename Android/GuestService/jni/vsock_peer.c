#include <jni.h>
#include <string.h>
#include <sys/socket.h>

// Must follow sys/socket.h, which defines the struct sockaddr it uses.
#include <linux/vm_sockets.h>

// android.system.Os.getpeername() throws for AF_VSOCK, so Java cannot read the
// peer CID itself. Returns the peer CID, or -1 (VMADDR_CID_ANY, never a real
// peer) if it cannot be read.
JNIEXPORT jint JNICALL Java_org_local_emulatte_guest_VsockServer_peerCid(
    JNIEnv *env, jclass clazz, jint fd) {
  (void)env;
  (void)clazz;

  struct sockaddr_vm peer;
  memset(&peer, 0, sizeof(peer));
  socklen_t length = sizeof(peer);
  if (getpeername(fd, (struct sockaddr *)&peer, &length) != 0 ||
      length < sizeof(peer) || peer.svm_family != AF_VSOCK) {
    return -1;
  }
  return (jint)peer.svm_cid;
}
