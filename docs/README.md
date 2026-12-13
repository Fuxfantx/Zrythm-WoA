# Documentation

Everything in this tree describes what differs from the pinned upstream commit, and what was
measured while making it work. A page that describes something no reader needs is deleted
rather than kept.

| Document | Read it when |
| --- | --- |
| [BUILDING.md](BUILDING.md) | you are about to run `tools\build.ps1`, a run failed, or you want to resume from one stage |
| [OVERLAY.md](OVERLAY.md) | you want to know what each patch and rule changes, and why it exists |
| [SUPPORT.md](SUPPORT.md) | you want to know which plug-ins and features the bridge actually handles, and which do not |
| [TRADEMARKS.md](TRADEMARKS.md) | you are considering publishing, renaming or redistributing anything produced here |

The upstream project's own documentation is not duplicated here: it stays with
<https://github.com/zrythm/zrythm> and <https://manual.zrythm.org/>.

## Two conventions used throughout

**Numbers say what they were measured on.** A figure without the machine, the fixture set and
the profile that produced it is not usable by anyone else, so each one carries them. Where
something was not measured, it says so instead of leaving a gap to be assumed.

**Failures say what to do next.** Every stage names its log file, and a stopped run prints the
command that resumes just that stage. A message that reports a failure without pointing at
either costs the next person the same investigation twice.
