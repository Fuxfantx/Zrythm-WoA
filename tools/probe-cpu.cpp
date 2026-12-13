/* Topology + speed probe: what does Windows report, and what does the hardware do */
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

typedef struct { int idx; BYTE eff; } CpuInfo;
static CpuInfo cpus[256];
static int ncpu = 0;

static void dumpRelationship(void)
{
    DWORD len = 0;
    GetLogicalProcessorInformationEx(RelationProcessorCore, NULL, &len);
    if (!len) { printf("RelationProcessorCore: size=%lu err=%lu\n", len, GetLastError()); return; }
    BYTE *buf = (BYTE *)malloc(len);
    if (!GetLogicalProcessorInformationEx(RelationProcessorCore, (PSYSTEM_LOGICAL_PROCESSOR_INFORMATION_EX)buf, &len)) {
        printf("query failed %lu\n", GetLastError()); free(buf); return;
    }
    printf("== GetLogicalProcessorInformationEx(RelationProcessorCore) ==\n");
    BYTE *p = buf, *end = buf + len;
    int core = 0;
    while (p < end) {
        SYSTEM_LOGICAL_PROCESSOR_INFORMATION_EX *e = (SYSTEM_LOGICAL_PROCESSOR_INFORMATION_EX *)(void *)p;
        if (e->Relationship == RelationProcessorCore) {
            PPROCESSOR_RELATIONSHIP pr = &e->Processor;
            KAFFINITY m = 0;
            for (WORD g = 0; g < pr->GroupCount; ++g) {
                printf("   core#%d eff=%u group=%u mask=0x%llX flags=0x%02X\n",
                       core, pr->EfficiencyClass, pr->GroupMask[g].Group,
                       (unsigned long long)pr->GroupMask[g].Mask, pr->Flags);
                m |= pr->GroupMask[g].Mask;
            }
            /* map each set bit to a logical CPU index in group order */
            for (int b = 0; b < 64 && ncpu < 256; ++b)
                if (m & ((KAFFINITY)1 << b)) { cpus[ncpu].idx = b; cpus[ncpu].eff = pr->EfficiencyClass; ncpu++; }
            core++;
        }
        p += e->Size;
    }
    free(buf);

    len = 0;
    GetLogicalProcessorInformationEx(RelationGroup, NULL, &len);
    buf = (BYTE *)malloc(len);
    if (len && GetLogicalProcessorInformationEx(RelationGroup, (PSYSTEM_LOGICAL_PROCESSOR_INFORMATION_EX)buf, &len)) {
        SYSTEM_LOGICAL_PROCESSOR_INFORMATION_EX *e = (SYSTEM_LOGICAL_PROCESSOR_INFORMATION_EX *)(void *)buf;
        printf("== groups: active=%u ==\n", e->Group.ActiveGroupCount);
        for (WORD i = 0; i < e->Group.ActiveGroupCount; ++i)
            printf("   group%u active=%u max=%u mask=0x%llX\n", i,
                   e->Group.GroupInfo[i].ActiveProcessorCount,
                   e->Group.GroupInfo[i].MaximumProcessorCount,
                   (unsigned long long)e->Group.GroupInfo[i].ActiveProcessorMask);
    }
    free(buf);
}

static uint64_t burn(uint64_t it) {
    volatile uint64_t a = 0x9E3779B97F4A7C15ull;
    for (uint64_t i = 0; i < it; ++i) a = (a << 1) | (a >> 63);
    return a;
}

/* median of reps, pinned; uncontended */
static double speedOf(int cpu, uint64_t iters, int reps)
{
    double best[8];
    for (int r = 0; r < reps; ++r) {
        HANDLE h = GetCurrentThread();
        DWORD_PTR prev = SetThreadAffinityMask(h, (DWORD_PTR)1 << cpu);
        LARGE_INTEGER f, a, b;
        QueryPerformanceFrequency(&f); QueryPerformanceCounter(&a);
        burn(iters);
        QueryPerformanceCounter(&b);
        SetThreadAffinityMask(h, prev);
        best[r] = double(b.QuadPart - a.QuadPart) / double(f.QuadPart);
        Sleep(30);
    }
    for (int i = 0; i < reps; ++i)
        for (int j = i + 1; j < reps; ++j)
            if (best[j] < best[i]) { double t = best[i]; best[i] = best[j]; best[j] = t; }
    return best[reps / 2];
}

int main(void)
{
    SYSTEM_INFO si; GetSystemInfo(&si);
    printf("logical CPUs reported by GetSystemInfo: %u\n", si.dwNumberOfProcessors);
    dumpRelationship();

    printf("\n== measured per-logical-CPU speed (median of 5, pinned) ==\n");
    double lo = 1e9, hi = 0;
    double sp[256];
    int n = (int)si.dwNumberOfProcessors;
    for (int i = 0; i < n; ++i) {
        sp[i] = speedOf(i, 25000000ull, 5);
        if (sp[i] < lo) lo = sp[i];
        if (sp[i] > hi) hi = sp[i];
    }
    /* cluster by gap: sort indices by speed */
    int order[256];
    for (int i = 0; i < n; ++i) order[i] = i;
    for (int i = 0; i < n; ++i)
        for (int j = i + 1; j < n; ++j)
            if (sp[order[j]] < sp[order[i]]) { int t = order[i]; order[i] = order[j]; order[j] = t; }
    for (int k = 0; k < n; ++k) {
        int i = order[k];
        BYTE eff = 0xFF;
        for (int c = 0; c < ncpu; ++c) if (cpus[c].idx == i) { eff = cpus[c].eff; break; }
        char effbuf[8];
        if (eff == 0xFF) strcpy(effbuf, "?"); else sprintf(effbuf, "%u", eff);
        printf("   cpu%-2d  %.4fs   effClass=%s\n", i, sp[i], effbuf);
    }
    printf("   spread: %.4f .. %.4f (%.2fx)\n", lo, hi, hi / lo);

    /* find the natural break */
    int bestSplit = 1; double worstGap = 0;
    for (int s = 1; s < n; ++s) {
        double gap = sp[order[s]] - sp[order[s-1]];
        if (gap > worstGap) { worstGap = gap; bestSplit = s; }
    }
    unsigned long long prime = 0;
    printf("\n== inferred clusters (largest gap %.4fs at rank %d) ==\n", worstGap, bestSplit);
    for (int k = 0; k < bestSplit; ++k) prime |= 1ull << order[k];
    printf("   PRIME cpus (%d):", bestSplit);
    for (int k = 0; k < bestSplit; ++k) printf(" %d", order[k]);
    printf("\n   mask=0x%llX\n", prime);
    printf("   EFF cpus (%d):", n - bestSplit);
    for (int k = bestSplit; k < n; ++k) printf(" %d", order[k]);
    printf("\n");

    /* do the reported efficiency classes agree? */
    printf("\n== agreement check: OS effClass vs measured rank ==\n");
    for (int k = 0; k < n; ++k) {
        int i = order[k];
        BYTE eff = 0xFF;
        for (int c = 0; c < ncpu; ++c) if (cpus[c].idx == i) { eff = cpus[c].eff; break; }
        printf("   rank%-2d cpu%-2d effClass=%d%s\n", k, i, eff,
               (k < bestSplit && eff == 0) ? "  <-- MISMATCH (fast but class 0)" : "");
    }
    printf("\nrecommended prime mask: 0x%llX  count=%d\n", prime, bestSplit);
    return 0;
}
