#pragma once

#include <stddef.h>

namespace vdm {

struct Span {
  size_t source;
  size_t count;
};

// The wire offset skips padding. A chunk can start or end within a source row.
constexpr Span nextSpan(size_t offset, size_t remaining, size_t rowBytes, size_t strideBytes) {
  const size_t x = offset % rowBytes;
  const size_t available = rowBytes - x;
  return {(offset / rowBytes) * strideBytes + x, remaining < available ? remaining : available};
}

}  // namespace vdm
