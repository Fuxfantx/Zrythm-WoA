/* SPDX-FileCopyrightText: © 2026 Alexandros Theodotou <alex@zrythm.org>
 * SPDX-License-Identifier: LicenseRef-ZrythmLicense
 *
 * eco_launch -- run a program outside the OS background execution-speed policy.
 *
 * On heterogeneous Arm64 parts (12 prime + 6 efficiency cores on the Snapdragon
 * X2 Elite Extreme measured here), a compiler process launched from a detached
 * console inherits the system's background policy and is run at a suppressed
 * execution speed. 18 worker threads on an ALU-bound loop:
 *
 *   as launched (policy in force) .................. 2085 Mops/s   1.00x
 *   policy cleared, all 18 CPUs used ............... 7014 Mops/s   3.36x
 *   policy cleared, 12 workers ..................... 5322 Mops/s   2.55x
 *   policy cleared + prime-core affinity ........... 5273 Mops/s   2.53x
 *   prime-core affinity only, policy untouched ..... 2045 Mops/s   0.98x
 *   policy cleared, efficiency cores only .......... 2810 Mops/s   1.35x
 *
 * The last two rows are why this wrapper deliberately does *not* set an affinity
 * mask: affinity is not the lever, because what the policy suppresses is execution
 * speed rather than core selection -- throttled, 18 threads (2085) go slower than
 * the six small cores do unthrottled (2810). Releasing the policy and using every
 * core is the fastest configuration measured; capping parallelism to the prime-core
 * count costs about 24% (7014 vs 5322).
 *
 * Clusters were read from GetLogicalProcessorInformationEx rather than inferred from
 * timing: EfficiencyClass 0 = CPUs 0-5, EfficiencyClass 1 = CPUs 6-17, which
 * per-core timing agrees with exactly (prime mask 0x3FFC0).
 *
 * Two properties of the mechanism were measured rather than assumed:
 *   - the setting is per-process: a child of a cleared process still reports
 *     control=0 and still runs at the throttled rate;
 *   - it is not expressible through a job object: JobObjectSchedulingClassLimit
 *     fails with ERROR_NOT_SUPPORTED and JobObjectBasicLimitInformation with
 *     JOB_OBJECT_LIMIT_SCHEDULING_CLASS fails with ERROR_BAD_ARGUMENTS, and
 *     neither changed child throughput.
 * Hence a wrapper has to apply it to the compiler process itself. It does that
 * before resuming the child, which is possible because CreateProcess with
 * CREATE_SUSPENDED grants PROCESS_SET_INFORMATION on the new process.
 *
 * Usage: eco_launch <program> [args...]
 * Exit status is the child's; a launch failure is reported as 127.
 */

#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* --------------------------------------------------------------------------
 * Two ways to be used, and the second one is what makes the fix universal.
 *
 *  1. eco_launch.exe <program> [args...]      explicit wrapper, used by CMake's
 *     CMAKE_<LANG>_COMPILER_LAUNCHER for the Zrythm tree itself.
 *  2. copied/renamed to cl.exe (or link.exe) in a directory placed first on PATH.
 *     In that mode the executable's own file name says which tool it stands in
 *     for, it locates the real tool further along PATH, and wraps it. This is the
 *     only form that also covers dependency builds: Conan invokes cl/link by name
 *     and has no launcher concept at all (conan 2.34 has no COMPILER_LAUNCHER or
 *     toolchain extra-variables hook), so without the shim a Qt or TBB rebuild
 *     would still run at ~1/3 speed while only the application build was fixed.
 * -------------------------------------------------------------------------- */

static const char *shim_tool_name(const char *argv0)
{
    char self[MAX_PATH] = { 0 };
    DWORD n = GetModuleFileNameA(NULL, self, MAX_PATH);
    if (n == 0 || n >= MAX_PATH)
        return NULL;
    const char *base = strrchr(self, '\\');
    base = base ? base + 1 : self;
    (void) argv0;
    if (!_stricmp(base, "cl.exe") || !_stricmp(base, "link.exe") ||
        !_stricmp(base, "rc.exe"))
        return base;
    return NULL;
}

/* Find the real tool: search PATH, skipping our own directory so the shim does
   not recurse into itself. */
static int find_real_tool(const char *name, char *out, size_t outsz)
{
    char dir[MAX_PATH] = { 0 };
    GetModuleFileNameA(NULL, dir, MAX_PATH);
    char *slash = strrchr(dir, '\\');
    if (slash) *slash = '\0';
    /* normalise for comparison */
    char mydir[MAX_PATH];
    size_t dl = strlen(dir);
    if (dl >= sizeof(mydir)) dl = sizeof(mydir) - 1;
    for (size_t i = 0; i < dl; ++i) mydir[i] = (char) tolower((unsigned char) dir[i]);
    mydir[dl] = '\0';

    /* Manual PATH walk. strtok is deliberately avoided: it is stateful, and
       re-calling it after exhaustion (which a loop condition plus an in-body
       advance does) is undefined and crashed here with an access violation. */
    const char *path = getenv("PATH");
    if (!path) return 0;

    const char *p = path;
    while (*p) {
        const char *semi = strchr(p, ';');
        size_t len = semi ? (size_t)(semi - p) : strlen(p);
        if (len > 0) {
            char cand[MAX_PATH];
            if (len < sizeof(cand) - 16) {
                memcpy(cand, p, len);
                cand[len] = '\0';
                strcat(cand, "\\");
                strcat(cand, name);

                /* compare, case-insensitively, against our own directory so the
                   shim cannot find itself and recurse */
                char norm[MAX_PATH];
                size_t i = 0;
                for (; cand[i] && i < sizeof(norm) - 1; ++i)
                    norm[i] = (char) tolower((unsigned char) cand[i]);
                norm[i] = '\0';
                char *dn = strrchr(norm, '\\');
                if (dn) *dn = '\0';

                if (strcmp(norm, mydir) != 0) {
                    DWORD a = GetFileAttributesA(cand);
                    if (a != INVALID_FILE_ATTRIBUTES && !(a & FILE_ATTRIBUTE_DIRECTORY)) {
                        _snprintf(out, outsz, "%s", cand);
                        return 1;
                    }
                }
            }
        }
        if (!semi) break;
        p = semi + 1;
    }
    return 0;
}

int main(int argc, char **argv)
{
    const char *shim = shim_tool_name(argv[0]);
    int arg0 = 1;                    /* index of first forwarded argument */
    char realprog[MAX_PATH] = { 0 };
    const char *prog;

    if (shim) {
        if (!find_real_tool(shim, realprog, sizeof realprog)) {
            fprintf(stderr, "eco_launch(shim %s): no real tool found on PATH\n", shim);
            return 127;
        }
        prog = realprog;
    } else {
        if (argc < 2) {
            fprintf(stderr, "usage: %s <program> [args...]\n", argv[0]);
            return 2;
        }
        prog = argv[1];
        arg0 = 2;
    }

    /* Rebuild the command line from argv[1..] following MSVC's own parsing rules,
       which are: a run of 2n backslashes before a quote yields n backslashes and the
       quote is literal; a run of 2n+1 yields n backslashes and the quote is escaped;
       quoting starts a quoted section that protects spaces and tabs.

       Getting this wrong is not cosmetic. CMake passes -DFOO="C:\path" for string
       compile definitions; a naive "wrap anything containing a quote" strategy turns
       that into "-DFOO="C:\path"", the value arrives unquoted, and the path expands
       as C labels -- which is what broke midi_file_test.cpp here with
       "'C' undeclared identifier". Argument escaping has to be exact, not tidy. */
    size_t cap = 2;
    int nargs = argc - arg0 + 1;             /* program + forwarded arguments */
    const char **list = (const char **) malloc(sizeof(char *) * (size_t) nargs);
    if (!list)
        return 127;
    list[0] = prog;
    for (int i = arg0; i < argc; ++i)
        list[i - arg0 + 1] = argv[i];
    for (int i = 0; i < nargs; ++i)
        cap += strlen(list[i]) * 2 + 4;

    char *cmd = (char *) malloc(cap);
    if (!cmd)
    {
        free(list);
        return 127;
    }
    char *o = cmd;

    for (int i = 0; i < nargs; ++i) {
        const char *a = list[i];
        if (i > 0)
            *o++ = ' ';

        /* response files (@file) and plain tokens pass through untouched */
        int needs_quote = (a[0] != '@') && strpbrk(a, " \t\"") != NULL;
        if (needs_quote)
            *o++ = '"';

        for (const char *p = a; *p; ++p) {
            if (*p != '"') {
                *o++ = *p;
                continue;
            }
            /* count the backslashes already emitted just before this quote */
            size_t bs = 0;
            const char *q = o;
            while (q > cmd && q[-1] == '\\') { ++bs; --q; }
            for (size_t k = 0; k < bs; ++k)
                *o++ = '\\';       /* double the existing run */
            *o++ = '\\';
            *o++ = '"';
        }

        if (needs_quote) {
            /* terminate any trailing backslash run so it cannot eat the close quote */
            size_t bs = 0;
            const char *q = o;
            while (q > cmd && q[-1] == '\\') { ++bs; --q; }
            for (size_t k = 0; k < bs; ++k)
                *o++ = '\\';
            *o++ = '"';
        }
        *o = '\0';
    }
    free(list);

    STARTUPINFOA si;
    PROCESS_INFORMATION pi;
    memset(&si, 0, sizeof si);
    memset(&pi, 0, sizeof pi);
    si.cb = sizeof si;

    if (!CreateProcessA(NULL, cmd, NULL, NULL, TRUE, CREATE_SUSPENDED, NULL, NULL, &si, &pi)) {
        DWORD err = GetLastError();
        fprintf(stderr, "eco_launch: cannot start %s (error %lu)\n", prog, err);
        free(cmd);
        return 127;
    }

    /* Release the child from the background execution-speed policy.
       ControlMask selects the knob, StateMask=0 says "do not throttle". */
    PROCESS_POWER_THROTTLING_STATE pts;
    memset(&pts, 0, sizeof pts);
    pts.Version = PROCESS_POWER_THROTTLING_CURRENT_VERSION;
    pts.ControlMask = PROCESS_POWER_THROTTLING_EXECUTION_SPEED;
    pts.StateMask = 0;
    BOOL cleared = SetProcessInformation(pi.hProcess, ProcessPowerThrottling, &pts, sizeof pts);
    DWORD clearErr = cleared ? 0 : GetLastError();

    /* Optional affinity, off by default and only useful for latency-bound single
       thread steps: measured above, it neither adds throughput nor substitutes for
       releasing the policy. Value is a hex mask. */
    const char *aff = getenv("ECO_LAUNCH_AFFINITY");
    if (aff && *aff) {
        DWORD_PTR mask = (DWORD_PTR)strtoull(aff, NULL, 16);
        if (mask && !SetProcessAffinityMask(pi.hProcess, mask) && getenv("ECO_LAUNCH_VERBOSE"))
            fprintf(stderr, "eco_launch: SetProcessAffinityMask(0x%llX) failed (%lu)\n",
                    (unsigned long long)mask, GetLastError());
    }

    /* Below-normal I/O priority would keep link.exe's response-file and PDB
       traffic competing with the compiler for the same queue; leave it alone and
       only raise if clearing was refused, where it is the remaining lever. */
    if (!cleared)
        SetPriorityClass(pi.hProcess, HIGH_PRIORITY_CLASS);

    ResumeThread(pi.hThread);
    WaitForSingleObject(pi.hProcess, INFINITE);

    DWORD code = 1;
    GetExitCodeProcess(pi.hProcess, &code);

    if (!cleared && getenv("ECO_LAUNCH_VERBOSE"))
        fprintf(stderr, "eco_launch: SetProcessInformation failed (%lu), fell back to priority\n",
                clearErr);

    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
    free(cmd);
    return (int) code;
}
