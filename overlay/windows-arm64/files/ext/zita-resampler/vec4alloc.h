// SPDX-FileCopyrightText: © 2026 Alexandros Theodotou <alex@zrythm.org>
// SPDX-License-Identifier: GPL-3.0-or-later

/*
 * Aligned scratch allocation for the vectorised kernels.
 *
 * The upstream sources allocate their 16-byte aligned buffers with
 * posix_memalign() and release them with free(), which is a POSIX pairing:
 * the MSVC CRT has no posix_memalign(), and its aligned allocator must be
 * matched with _aligned_free() rather than free(). Declare both ends here so
 * the call sites stay a single, symmetric pair on every platform.
 */

#pragma once

#include <cstddef>

#if defined(_MSC_VER)

#  include <malloc.h>

#  ifndef ENOMEM
#    define ENOMEM 12
#  endif

inline int
zita_vec_memalign (void ** ptr, std::size_t alignment, std::size_t size)
{
  *ptr = _aligned_malloc (size, alignment);
  return *ptr == nullptr ? ENOMEM : 0;
}

#  define zita_vec_free _aligned_free

#else /* !MSVC */

#  include <stdlib.h>

#  define zita_vec_memalign posix_memalign
#  define zita_vec_free     free

#endif
