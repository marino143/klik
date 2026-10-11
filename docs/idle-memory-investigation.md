# Idle memory investigation — 2026-10-02

Report: about 430 MB in Activity Monitor while Klik is idle in the menu bar.
This number alone does not demonstrate a leak. Fresh-launch idle and idle after
recording/editing must be distinguished. No link to the unresolved Stop report
has been established.

## Observed, not inferred

- Source inspected at fb73b5b (public release is 0.2.9, plus local Stop diagnostics).
- Existing local /Applications/Klik.app is **0.2.0**, not the reported release.
  A read-only vmmap -summary of PID 65525 reported physical footprint 21.8 MB,
  peak 115.0 MB. This neither reproduces nor disproves the user's 430 MB.
  RSS is not the Activity Monitor Memory/physical-footprint metric; virtual
  address space and total mapped resident pages are not that metric either.
- No recording, microphone capture, user-media access, app installation,
  restart or quitting of the running app was performed.

## Ownership review

- Recorder stop/cancel/unexpected-stop paths finish the writer then clear
  stream, stream output, writer, writer inputs, microphone engine and timestamps.
  Microphone tap is removed and engine stopped. Stream output owns the recorder
  weakly. An unresolved framework stop/finalize await can retain live resources
  until it returns, but this was **not** reproduced or attributed to this report.
- The application has no AVPlayer or playback time-observer implementation;
  opening a recording delegates to NSWorkspace. Posters are capped at 640 pixels.
- Screenshot overlays hold downscaled thumbnails and file URLs; editors/pins
  intentionally hold full images while open. Controller registries remove
  closed windows; their action closures capture controllers weakly.
- Overlay stacks are not capped. Undismissed overlays remain owned, including
  those stacked above the visible screen. This is a possible workload-dependent
  contributor, not evidence of a closed-window leak or this report's cause.
- Editor Core Image context is per canvas. Synthetic closed-editor tests release
  both canvas and image. Framework/allocator caches may not return footprint to
  the launch baseline immediately; weak-reference tests do not measure those.
- Offline echo mixing materializes entire audio tracks in local Float arrays.
  One mono 48 kHz Float array is 192,000 bytes/second (~691 MB/hour), and multiple
  arrays may coexist during processing. This is a real processing-memory scaling
  limitation, **not evidence of retained arrays after completed processing**.
  Writer readiness callbacks merit instrumented follow-up if post-processing
  growth is reproducible. No speculative pipeline rewrite was made.

## Bounded regression coverage

IdleResourceLifetimeTests uses synthetic objects, no capture or playback:

- 20 editor create/close cycles: weak controller, canvas and image must clear.
- 20 video-overlay create/close cycles: weak controller, state and poster clear.
- 100 idle recorder/coordinator lifecycles: weak instances clear.
- 100 timer start/cancel cycles: callback-owned payload clears on cancellation.

These check direct controller closure and ARC ownership, not visible-window
registry insertion, real SCStream teardown, long recordings or process footprint.
All four passed. The full direct-variant Swift test suite also passed: 27 tests,
zero failures, including existing synthetic audio-mixing tests. No evidenced
production leak was found, so no speculative production-memory fix is included.

Direct build (explicitly unset App Store variant):

    env -u KLIK_APP_STORE bash build.sh release
    codesign --verify --deep --strict --verbose=2 build/Klik.app
    codesign -dv --verbose=2 build/Klik.app

Build and signature verification passed with the Apple Development identity;
this is a local development-signed build, not a notarized/public release.

## Next discriminator

Ask only: **Is the 430 MB present immediately after a fresh launch before any
capture, or only after recording/editing?** No need to send screenshots or media.
For a follow-up, compare the same build and same physical-footprint metric at
fresh idle, after processing completes, and after previews/editors/pins close.
Repeated monotonic growth across the same bounded workload is more informative
than one reading. Do not treat the older local app as the user's baseline.


## Follow-up — 2026-10-11 (daily-use report: 474.9 MB)

The user has now confirmed that restarting restores normal memory; the trigger
is unknown. Do **not** repeat the earlier trigger question. Investigation below
uses current source at d88f704 (0.2.11/build 13), not the installed 0.2.0 app.
No running Klik was quit, restarted, replaced, or installed. No desktop, mic,
system-audio capture, user media, pasteboard read/write or heap dump was used.

### Reproducible synthetic workload

Added opt-in RepeatedUseMemoryTests, measuring TASK_VM_INFO.phys_footprint in MiB
(not RSS). These are XCTest-process values, not a full menu-bar-app baseline.

- 60 freshly allocated 3840×2160 images, real thumbnail generation, four
  registered/presented overlays per cycle (240 total), actual registered editor
  show/close, alternate cancel and render+Storage.saveImage to a private temporary
  folder. Alternate direct window close and animated overlay dismissal.
- Weak editor, canvas, full image and all observed overlay controller references
  must clear after each cycle, not just after initializer-only tests.
- 20 iterations of a generated 20-second 640×360 H.264/two-AAC-track fixture;
  alternate AEC3/headphones processing and every third cycle the fallback
  AudioMixer. Each finalizes an AVAssetWriter, generates a capped poster, opens
  and closes a registered video overlay, and deletes only test-owned output.
  Final harness validates one video/one audio track and duration.
- Existing idle recorder/coordinator, timer cancellation, Stop and exclusion
  tests remain intact. Actual SCStream stop/cancel and microphone engine teardown
  are **not** exercised: that needs new bounded permission. Synthetic mux writer
  finalization is not presented as proof of real capture cleanup.

Run without capture permission:

    env -u KLIK_APP_STORE -u KLIK_NATIVE_VIDEO_TEST -u KLIK_NATIVE_EXCLUSION_TEST \
      KLIK_SYNTHETIC_MEMORY_TEST=1 swift test --filter RepeatedUseMemoryTests

Optional KLIK_MEMORY_NATIVE_PAUSE=1 adds a 20-second idle window per phase for
vmmap/leaks/footprint on the printed **test PID only**. No persisted telemetry.

### Measurements and interpretation

Expanded workload run (PID 76327), unchanged production sources:

| Phase | Physical footprint MiB |
| --- | ---: |
| Audio cold / after first | 5.74 / 40.83 |
| Audio cycles 5 / 10 / 15 / 20 | 44.69 / 44.86 / 37.85 / 42.35 |
| Audio idle after cleanup | 41.92 |
| Image baseline / after first | 41.94 / 46.33 |
| Image cycles 10 / 20 / 30 / 40 / 50 / 60 | 35.17 / 35.27 / 36.42 / 36.52 / 33.08 / 34.47 |
| Image idle after cleanup | 32.63 |

No monotonic retained-memory growth in this bounded workload. Native vmmap
mid-image-work reported 97.0 MiB footprint, 143.1 MiB peak: peaks during active
rendering are distinct from cleanup idle. Native footprint independently reported
43 MB during an audio cycle of the repeat pass.

An earlier exploratory harness used TIFF round-tripping instead of production
Storage.saveImage for 15 saves: image idle 95.08 MiB, vmmap peak 273.2 MiB, with
all weak editor/image references released and fluctuation rather than monotonic
growth. Correcting the **harness**, not production, to the already-existing
ImageIO PNG path produced the lower values above. This is **not** a before/after
product fix. It demonstrates why allocation high-water must not be called a leak.

leaks --noContent --nostacks during synthetic audio reported 287 allocations /
14,320 bytes in the expanded run (earlier run 288 / 14,400); inspected descendants
included NSXPCConnection, NSArray/NSSet and dispatch allocations. This is small
framework-associated leak-detector output, not a clean zero-leak bill of health
and not evidence explaining hundreds of MB. No content or graph file was saved.

No demonstrated production retention defect was found, so no speculative
resource-clearing, periodic restart, allocator-pressure trick or audio rewrite
was applied. Unbounded *undismissed* overlays and whole-track audio working sets
remain known workload limits; destroying pending captures is not an acceptable
fix. One mono 48 kHz Float track still scales at 192,000 bytes/second, and several
arrays coexist during offline processing. Short fixtures do not validate hour-long
processing peak memory or a full day of operation. The user's exact 474.9 MB
(and idle 2.6% CPU) was **not reproduced**.

### Minimal local follow-up (opt-in, no trigger recollection required)

Added scripts/memory-snapshot.sh. Supply the Klik PID shown in Activity Monitor:

    bash scripts/memory-snapshot.sh KLIK_PID

Run once when memory is high, again after closing already-saved previews/editors
without discarding pending captures, and after 30 seconds idle. Output is bounded
to UTC time, PID, elapsed lifetime, CPU percentage, current and peak physical
footprint. No titles, paths, media, logs, crash reports or telemetry are included;
raw vmmap output is filtered in-memory. It rejects non-Klik processes. This does
not require restarting or remembering what triggered growth. Pair results with
version/build from About Klik. A future full-day reproduction may require a
separately approved build with numeric lifecycle counters; do not export general
diagnostic logs as a substitute for this privacy-minimal snapshot.

### Final verification

A separate final pass (PID 76769) with all weak-overlay and output-track/duration
assertions enabled passed both tests (114.2 seconds including two 20-second idle
pauses). Audio baseline 5.70 MiB; cycles 1/5/10/15/20 were
40.61/44.19/41.28/43.49/45.97 MiB; cleanup idle 23.05 MiB. Image baseline
22.33 MiB; cycles 10/20/30/40/50/60 were
33.83/34.39/35.14/35.80/36.00/36.14 MiB; cleanup idle 34.64 MiB.
All 60 editors, canvases, full images and observed overlay controllers released
per-cycle. The later native idle sample was 33.8 MiB, peak 130.6 MiB, CPU 0.0%.
The small late-image increase is not proof of an indefinite plateau, but neither
run shows the reported hundreds-of-MB daily retention.

- Full direct debug suite: 36 tests, 4 intentionally skipped (2 capture-related,
  2 synthetic stress opt-ins), zero failures. Synthetic tests then passed with
  their opt-in enabled. Stop/timer/audio/control-exclusion source unchanged.
- Direct release binary: env -u KLIK_APP_STORE swift build -c release passed.
  No bundle installation, launch, signing/notarization or publication performed.
- Snapshot script: bash syntax passed; malformed PID and non-Klik PID rejected.
  Actual vmmap/footprint commands validated only against synthetic test PIDs;
  the installed old app was deliberately not used as evidence.
- No production code changes: only test harness, snapshot script and this report.
