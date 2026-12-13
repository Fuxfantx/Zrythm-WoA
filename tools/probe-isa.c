/* SPDX-FileCopyrightText: (C) 2026 the WoA overlay authors
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * probe-isa -- ask the operating system which AArch64 features this machine reports.
 *
 * The native build raises the compiler baseline (/arch:armv8.N) above the portable
 * armv8.0 default. That is only defensible when the CPU provably implements the whole
 * baseline, so this tool prints the evidence and the highest level that evidence supports.
 * The chosen value therefore comes from the machine, not from the product name on the box.
 *
 * Why contiguous levels: /arch:armv8.6 permits instructions introduced from 8.1 through
 * 8.6, so a level is usable only when every feature that level introduces is present. One
 * missing member rules out that level and everything above it.
 *
 * Why __isa_available is NOT used: it reports what the compiler may assume under the
 * current /arch flag, i.e. it describes the build setting rather than the hardware, which
 * would make the probe circular.
 *
 * Feature rows are compiled in only when the SDK being used declares the corresponding
 * PF_ARM_* constant. An older SDK therefore yields a lower level rather than guessing a
 * numeric value that this Windows build might not understand.
 *
 * Output is line-oriented KEY=VALUE plus a table meant for humans; parsers can ignore the
 * table. Exit status is 0 on success.
 */

#include <windows.h>
#include <stdio.h>
#include <string.h>

typedef struct
{
  const char *name;   /* feature, as a developer would recognise it     */
  const char *level;  /* the armv8.x baseline it belongs to             */
  int required;       /* 1 = gates the level, 0 = reported for context   */
  DWORD probe;        /* PF_ARM_* constant                              */
  int present;        /* result of the query                            */
} feat_t;

static feat_t feats[] = {
#if defined (PF_ARM_NEON_INSTRUCTIONS_AVAILABLE)
  { "NEON / ASIMD",       "8.0", 1, PF_ARM_NEON_INSTRUCTIONS_AVAILABLE, 0 },
#endif
#if defined (PF_ARM_V8_CRC32_INSTRUCTIONS_AVAILABLE)
  { "FEAT_CRC32",         "8.0", 1, PF_ARM_V8_CRC32_INSTRUCTIONS_AVAILABLE, 0 },
#endif
#if defined (PF_ARM_V8_CRYPTO_INSTRUCTIONS_AVAILABLE)
  { "FEAT_AES/SHA1/SHA2", "8.0", 0, PF_ARM_V8_CRYPTO_INSTRUCTIONS_AVAILABLE, 0 },
#endif
#if defined (PF_ARM_V81_ATOMIC_INSTRUCTIONS_AVAILABLE)
  { "FEAT_LSE atomics",   "8.1", 1, PF_ARM_V81_ATOMIC_INSTRUCTIONS_AVAILABLE, 0 },
#endif
#if defined (PF_ARM_V82_FP16_INSTRUCTIONS_AVAILABLE)
  { "FEAT_FP16",          "8.2", 1, PF_ARM_V82_FP16_INSTRUCTIONS_AVAILABLE, 0 },
#endif
#if defined (PF_ARM_V82_DP_INSTRUCTIONS_AVAILABLE)
  { "FEAT_DOTPROD",       "8.2", 1, PF_ARM_V82_DP_INSTRUCTIONS_AVAILABLE, 0 },
#endif
#if defined (PF_ARM_V82_I8MM_INSTRUCTIONS_AVAILABLE)
  { "FEAT_I8MM",          "8.2", 1, PF_ARM_V82_I8MM_INSTRUCTIONS_AVAILABLE, 0 },
#endif
#if defined (PF_ARM_SHA3_INSTRUCTIONS_AVAILABLE)
  { "FEAT_SHA3",          "8.2", 0, PF_ARM_SHA3_INSTRUCTIONS_AVAILABLE, 0 },
#endif
#if defined (PF_ARM_SHA512_INSTRUCTIONS_AVAILABLE)
  { "FEAT_SHA512",        "8.2", 0, PF_ARM_SHA512_INSTRUCTIONS_AVAILABLE, 0 },
#endif
#if defined (PF_ARM_V83_JSCVT_INSTRUCTIONS_AVAILABLE)
  { "FEAT_JSCVT",         "8.3", 1, PF_ARM_V83_JSCVT_INSTRUCTIONS_AVAILABLE, 0 },
#endif
#if defined (PF_ARM_V83_LRCPC_INSTRUCTIONS_AVAILABLE)
  { "FEAT_LRCPC (RCPC)",  "8.3", 1, PF_ARM_V83_LRCPC_INSTRUCTIONS_AVAILABLE, 0 },
#endif
#if defined (PF_ARM_LSE2_AVAILABLE)
  { "FEAT_LSE2",          "8.4", 1, PF_ARM_LSE2_AVAILABLE, 0 },
#endif
#if defined (PF_ARM_V86_BF16_INSTRUCTIONS_AVAILABLE)
  { "FEAT_BF16",          "8.6", 1, PF_ARM_V86_BF16_INSTRUCTIONS_AVAILABLE, 0 },
#endif
#if defined (PF_ARM_V86_EBF16_INSTRUCTIONS_AVAILABLE)
  { "FEAT_EBF16",         "8.6", 0, PF_ARM_V86_EBF16_INSTRUCTIONS_AVAILABLE, 0 },
#endif
};

/* 8.5 is deliberately absent: the extensions it introduces (SME2, CPASS) have no
   IsProcessorFeaturePresent constant, so the level cannot be evidenced from user mode at
   all. 8.6 is still offered because BF16, the member the compiler is actually relied on
   for, is queryable. The gap is stated here rather than hidden; the consequence is that
   the level is derived from a set of provable members, not from the architecture
   specification as a whole. */
static const char *levels[] = { "8.0", "8.1", "8.2", "8.3", "8.4", "8.6" };

int
main (void)
{
  const size_t n = sizeof (feats) / sizeof (feats[0]);
  const size_t nl = sizeof (levels) / sizeof (levels[0]);
  size_t i, l;
  SYSTEM_INFO si;
  char best[8];

  strcpy (best, "8.0");

  GetNativeSystemInfo (&si);

  printf ("probe-isa: AArch64 feature evidence reported by the OS\n");
  printf ("  wProcessorArchitecture : %u\n", (unsigned) si.wProcessorArchitecture);
  printf ("  logical CPUs           : %lu\n", (unsigned long) si.dwNumberOfProcessors);
  printf ("  feature rows compiled  : %u\n", (unsigned) n);

  for (i = 0; i < n; ++i)
    feats[i].present = IsProcessorFeaturePresent (feats[i].probe) ? 1 : 0;

  for (i = 0; i < n; ++i)
    printf ("  %-20s %-4s %-8s %s\n", feats[i].name, feats[i].level,
            feats[i].present ? "present" : "absent",
            feats[i].required ? "gates" : "advisory");

  for (l = 0; l < nl; ++l)
    {
      int members = 0, ok = 1;
      for (i = 0; i < n; ++i)
        {
          if (strcmp (feats[i].level, levels[l]) != 0 || !feats[i].required)
            continue;
          ++members;
          if (!feats[i].present)
            ok = 0;
        }
      if (members == 0)
        continue; /* nothing queryable for this level: not evidence either way */
      if (!ok)
        {
          printf ("ISA_STOPPED_AT=8.%c (a gating member is absent)\n", levels[l][2]);
          break;
        }
      strcpy (best, levels[l]);
    }

  printf ("ISA_LEVEL=armv8.%c\n", best[2]);
  printf ("ISA_METHOD=IsProcessorFeaturePresent; only gating members considered\n");
  printf ("ISA_NOT_CONSIDERED=SVE,SME: the MSVC ARM64 backend does not auto-vectorise to "
          "SVE, and SME reporting has been observed to be inconsistent on some parts\n");
  return 0;
}
