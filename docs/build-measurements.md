# HyperStream build measurements, December 27, 2026

The fastest run finished both builds and all required checks in **16m 42s**.
For the next release, use `python tools/release.py build --intel-mac --parallel-checks`
from a clean, pushed `main` checkout with the next release version. Both Mac
jobs and Windows must pass. Omit `--parallel-checks` if only one Mac is available.

## Results

Wall time starts at workflow creation and ends when the last job finishes.
It includes scheduling and excludes local verification and delivery. Mac time
is the sum of Mac job durations, so overlapping jobs count separately.
Durations are in minutes and seconds. This comparison does not estimate costs.

| Configuration | Wall | Device job | Checks job | Windows job | Mac time |
| --- | ---: | ---: | ---: | ---: | ---: |
| [Release 108, Intel serial](https://github.com/victoralvelais/navidrome-hyperstream/actions/runs/52053713664) | 45:15 | 44:46 | Included in device job | 14:29 | 44:46 |
| [Intel parallel, compiled cache miss](https://github.com/victoralvelais/navidrome-hyperstream/actions/runs/52088967085) | 31:03 | 11:29 | 30:46 | 15:09 | 42:15 |
| [Intel parallel, compiled cache hit](https://github.com/victoralvelais/navidrome-hyperstream/actions/runs/52092562672) | 16:42 | 13:13 | 14:38 | 16:28 | 27:51 |
| [Apple Silicon parallel, compiled cache miss](https://github.com/victoralvelais/navidrome-hyperstream/actions/runs/52096560777) | 21:58 | 9:24 | 16:42 | 14:04 | 26:06 |

All successful parallel runs used [the same commit](https://github.com/victoralvelais/navidrome-hyperstream/commit/d4ea589ef57108635f210cc4c4f48f94c154d15a).
App code matched [0.72.1](https://github.com/victoralvelais/navidrome-hyperstream/tree/v0.72.1).
The workflow kept the release checks and left the optional simulator check off.
Each successful benchmark package pair passed version, commit, checksum and archive checks.
The benchmark artifacts have separate names and a one-day lifetime. The tagged
release and its delivered IPA are unchanged.

- Both Intel Macs started within five seconds of preflight. Downloaded crates
  were cached on both runs. Both Mac jobs compiled the Rust libraries
  on the first run and restored them from cache on the second.
- The first complete Intel run saved **14:12** over build 108. The repeat saved
  **28:33 (63%)**. The Rust test step fell from 5:44 to 0:40 and Flutter
  analysis and tests from 19:43 to 4:23 between the two parallel Intel runs.
- Windows finished last on the Intel repeat. It finished 1:49 after the Mac checks.
  Further reductions in Mac time alone would have left the finish time unchanged.
- The first completed Apple Silicon run included a 5:03 wait for the device
  Mac and 5:04 for the checks Mac. Both jobs missed both Rust caches.
  Three of four Apple Silicon attempts failed to acquire one or both Macs.
  A complete warm measurement was unavailable.
- Each row has one successful sample. Runner speeds, downloads and
  setup times vary. The original release also used the older Rust test profile.
  These results measure the combined changes. They cannot isolate each change.

## Failed attempts

An [initial Intel run](https://github.com/victoralvelais/navidrome-hyperstream/actions/runs/52086267141)
failed during Flutter setup after the SDK cache restore aborted and the download
connection reset. The workflow now retries macOS Flutter setup once. A second
failure still fails the job. Neither successful Intel run used that retry.

GitHub reported insufficient hosted ARM64 capacity on [the first Apple Silicon
attempt](https://github.com/victoralvelais/navidrome-hyperstream/actions/runs/52094603709).
Both jobs spent 15:01 waiting and neither acquired a Mac.
[The first warm attempt](https://github.com/victoralvelais/navidrome-hyperstream/actions/runs/52099060905)
waited 10:04 for the device Mac and completed its device job in 4:17 with
both cache hits. The checks job again waited 15:01 without a Mac.
Each of these two runs took 15:12 through the last job cancellation. Their waits
are excluded from the successful runs in the table. A release would have
needed another attempt in each case.

[The final warm attempt](https://github.com/victoralvelais/navidrome-hyperstream/actions/runs/52100922473)
also waited 10:04 for the device Mac. Its device job passed in 6:01 with
both cache hits. Windows passed, but the checks job again went unassigned
for 15:01. Its elapsed time to the final job was 16:17. Neither warm
attempt passed the release checks as a whole.

## Reproduce

Follow the [benchmark instructions](ios-github-actions.md) on one main commit.
Compare actual cache markers on both Macs. Changing the toolchain, extension
tree or workflow can invalidate the compiled cache.

```powershell
python tools/build_timings.py 52053713664 52088967085 52092562672 52096560777 52100922473
```
