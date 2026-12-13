# Trademark position

This repository targets a program whose name is a registered trademark. The upstream policy is at
<https://github.com/zrythm/zrythm/blob/master/TRADEMARKS.md>; it is quoted here only where quoting
it is what makes this page checkable, and it may be reproduced verbatim under its own terms.

## What the policy allows

It explicitly affirms nominative fair use: using the wordmark in text to refer truthfully to the
unmodified program, to make true factual statements about it, and to communicate compatibility
truthfully. Using the word to say *what this overlay patches* is that kind of use, and it is the
only kind this repository relies on.

## What the policy forbids

Using the wordmark as part of a company name, product name, logo or branding; using it as part of
an acronym; using the logo at all; and any use that suggests affiliation or endorsement.

## What this repository does

| Area | Position |
| --- | --- |
| Logo | not used anywhere in this repository — no image, icon or derivative |
| Affiliation | both READMEs state plainly that there is none, and that no endorsement is claimed or implied |
| Naming of this repository's own files | no file, directory, function or variable introduced *by this repository* carries the wordmark: `tools/build.ps1`, `tools/probe-isa.c`, `overlay/windows-arm64/`, `.work/`, `dist/`, `woa-cache` |
| Acronyms | the abbreviation used here is "WoA" (Windows on ARM), which does not contain the wordmark; no form such as a blended initialism is used |
| Links to upstream | given wherever the program is mentioned, including <https://www.zrythm.org/> as the policy's distribution section asks |
| Documentation tone | claims are limited to what was measured, on the machine and fixtures named alongside them |

## Identifiers that were deliberately left alone

The source overlay modifies the upstream program, and inside that program's own source the wordmark
appears as part of its namespace: `zrythm::` C++ namespaces, `ZRYTHM_*` preprocessor and CMake
option names, environment variables such as `ZRYTHM_BRIDGE_TRACE`, and the binary names the build
system produces. These were **not** renamed, for reasons worth stating rather than leaving to be
discovered:

- they are the upstream project's own identifiers for its own code, not branding introduced here;
- renaming them would break the build and the patch's ability to apply to the pinned commit;
- a mechanical rename would misrepresent the diff against upstream, making the overlay harder to
  review rather than easier.

Where an identifier was introduced by this work and did not need the upstream prefix to function,
the neutral name was used instead — one example is the scheduler wrapper's own knob, which reads
`ECO_LAUNCH_AFFINITY` rather than a prefixed form.

## Distribution: the part that cannot be solved inside this repository

The policy permits distributing **unaltered** copies of the program. For **altered** copies it
permits changes only where they port the program to an FSF-approved free system distribution or fix
an acknowledged bug, and in every case requires that functionality be neither added nor removed,
that user-facing messages be preserved, and that the original source be linked.

This overlay adds functionality — a plug-in bridge that does not exist upstream. It follows that:

1. **A package built by `tools\build.ps1` may not be distributed under the upstream name without
   prior written consent** from the trademark holder. Building one for your own machine is a
   different act from publishing it, and the distinction is the one that matters.
2. The installer's own filename and the binary names come from the upstream build system and carry
   the mark. This repository does not rename them, because renaming the output would not change the
   underlying restriction — it would only make the provenance harder to follow.
3. Anyone who does want to publish a build should contact `trademarks@zrythm.org` as the policy
   directs, or publish the overlay alone (which is what this repository is) and let each person
   build their own.

## One thing this page cannot fix

The GitHub repository name is chosen outside the contents of the repository, so it cannot be
changed from here. If the trademark holder considers the name itself to be use of the mark as a
product name rather than a descriptive reference to what the overlay targets, the remedy is a
rename on GitHub, and everything inside this repository keeps working unchanged: no file, path or
identifier here depends on that name.

## Contact and correction

If any part of this repository appears to exceed the policy, please open an issue describing the
file and the line. The intent is to stay inside it, and a specific pointer is faster to act on than
a general concern.
