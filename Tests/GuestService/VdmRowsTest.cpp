#include "../../Android/GuestService/jni/vdm/rows.h"

// Two 3-pixel rows with 4 bytes of padding each, split at every chunk size.
constexpr bool packed() {
  constexpr char source[] = "abcdefghijklXXXXmnopqrstuvwxXXXX";
  constexpr char expected[] = "abcdefghijklmnopqrstuvwx";
  for (size_t chunk = 1; chunk <= 24; ++chunk) {
    size_t offset = 0;
    while (offset < 24) {
      size_t remaining = chunk < 24 - offset ? chunk : 24 - offset;
      while (remaining > 0) {
        const auto span = vdm::nextSpan(offset, remaining, 12, 16);
        if (span.count == 0 || span.count > remaining) return false;
        for (size_t i = 0; i < span.count; ++i) {
          if (source[span.source + i] != expected[offset + i]) return false;
        }
        remaining -= span.count;
        offset += span.count;
      }
    }
  }
  return true;
}

static_assert(packed());
static_assert(vdm::nextSpan(24, 24, 12, 12).source == 24);
static_assert(vdm::nextSpan(0, 5, 12, 12).count == 5);
