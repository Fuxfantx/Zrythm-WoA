#!/usr/bin/env python3
# SPDX-FileCopyrightText: © 2026 Alexandros Theodotou <alex@zrythm.org>
# SPDX-License-Identifier: LicenseRef-ZrythmLicense
"""
Make JUCE's ASIO host code compile against ASIO SDK 2.3.5.

Up to SDK 2.3.4 the ASIO API spelled its 32-bit integers `long`; 2.3.5 replaced
them with the fixed-width `ASIOInt32`.  On Windows both are 32 bits, so the
layout of every struct and the IASIO vtable are unchanged, but they are distinct
C++ types, so JUCE's `long` locals no longer convert to the parameters of
`IASIO::getChannels()` and its callbacks no longer match `ASIOCallbacks`.

The SDK offers no version macro to test against (2.3.5 removed its include
guards), so the integer width is deduced from the interface itself.  That keeps
the file correct for every header set: the copy JUCE bundles, and an external
SDK at 2.3.4 or 2.3.5.

The edit is applied to the fetched JUCE sources at configure time rather than
through a patch file, because the line endings of a git checkout are not stable
across machines and a byte-oriented patch would depend on them.  Re-running the
script is a no-op.
"""

import sys
import pathlib

MARKER = "AsioSdkInt"

ALIAS = """
/* The ASIO SDK spelled the API's 32-bit integers `long` up to 2.3.4 and switched
   to the fixed-width ASIOInt32 in 2.3.5. Both are 32 bits on Windows, yet they
   are distinct C++ types: a `long*` no longer converts to the parameter of
   getChannels(), and a callback declared over `long` no longer matches
   ASIOCallbacks. The SDK exposes no version macro to test (2.3.5 even dropped its
   include guards), so take the width from the interface itself -- this stays
   correct for either header set, including the copy bundled inside JUCE.
*/
namespace AsioSdkDetails
{
    template <typename Return, typename First, typename Second, class Owner>
    std::tuple<First, Second> channelParameters (Return (Owner::*) (First, Second));
}

using AsioSdkInt = std::remove_pointer_t<
    std::tuple_element_t<0, decltype (AsioSdkDetails::channelParameters (&IASIO::getChannels))>>;
"""

# (original, replacement) -- each must occur exactly once
EDITS = [
    ("#define JUCE_ASIOCALLBACK __cdecl\n",
     "#define JUCE_ASIOCALLBACK __cdecl\n" + ALIAS),
    ("    long totalNumInputChans = 0, totalNumOutputChans = 0;",
     "    AsioSdkInt totalNumInputChans = 0, totalNumOutputChans = 0;"),
    ("    long inputLatency = 0, outputLatency = 0;",
     "    AsioSdkInt inputLatency = 0, outputLatency = 0;"),
    ("    long minBufferSize = 0, maxBufferSize = 0, preferredBufferSize = 0, bufferGranularity = 0;",
     "    AsioSdkInt minBufferSize = 0, maxBufferSize = 0, preferredBufferSize = 0, bufferGranularity = 0;"),
    ("        long totalInChannels = 0, totalOutChannels = 0;",
     "        AsioSdkInt totalInChannels = 0, totalOutChannels = 0;"),
    ("        long newPreferredSize = 0;",
     "        AsioSdkInt newPreferredSize = 0;"),
    ("        long numSources = numElementsInArray (clocks);",
     "        AsioSdkInt numSources = numElementsInArray (clocks);"),
    ("        long newInps = 0, newOuts = 0;",
     "        AsioSdkInt newInps = 0, newOuts = 0;"),
    ("    void JUCE_ASIOCALLBACK callback (long index)",
     "    void JUCE_ASIOCALLBACK callback (AsioSdkInt index)"),
    ("    void processBuffer (long bufferIndex)",
     "    void processBuffer (AsioSdkInt bufferIndex)"),
    ("    long asioMessagesCallback (long selector, long value)",
     "    AsioSdkInt asioMessagesCallback (AsioSdkInt selector, AsioSdkInt value)"),
    ("        static ASIOTime* JUCE_ASIOCALLBACK bufferSwitchTimeInfoCallback (ASIOTime*, long index, long)",
     "        static ASIOTime* JUCE_ASIOCALLBACK bufferSwitchTimeInfoCallback (ASIOTime*, AsioSdkInt index, AsioSdkInt)"),
    ("        static void JUCE_ASIOCALLBACK bufferSwitchCallback (long index, long)",
     "        static void JUCE_ASIOCALLBACK bufferSwitchCallback (AsioSdkInt index, AsioSdkInt)"),
    ("        static long JUCE_ASIOCALLBACK asioMessagesCallback (long selector, long value, void*, double*)",
     "        static AsioSdkInt JUCE_ASIOCALLBACK asioMessagesCallback (AsioSdkInt selector, AsioSdkInt value, void*, double*)"),
]


def main(argv):
    if len(argv) != 2:
        print("usage: patch_juce_asio_sdk.py <juce modules directory>", file=sys.stderr)
        return 2

    path = pathlib.Path(argv[1]) / "juce_audio_devices" / "native" / "juce_ASIO_windows.cpp"
    if not path.is_file():
        print(f"error: {path} not found", file=sys.stderr)
        return 1

    # Work on LF text and restore the original convention on write, so the
    # replacements do not depend on how the checkout normalised line endings.
    raw = path.read_bytes()
    had_crlf = b"\r\n" in raw
    text = raw.decode("utf-8").replace("\r\n", "\n")

    if MARKER in text:
        print(f"juce_asio: {path.name} already uses the deduced ASIO width")
        return 0

    for old, new in EDITS:
        count = text.count(old)
        if count != 1:
            print(f"error: expected exactly one occurrence of {old!r} in {path}, found {count}.\n"
                  "       JUCE's ASIO code changed; update scripts/patch_juce_asio_sdk.py to match.",
                  file=sys.stderr)
            return 1
        text = text.replace(old, new)

    out = text.replace("\n", "\r\n").encode("utf-8") if had_crlf else text.encode("utf-8")
    path.write_bytes(out)
    print(f"juce_asio: patched {path.name} for the ASIO SDK 2.3.5 integer types")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
