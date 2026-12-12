# Background recording and activity responsiveness

User approved repairs and a new release after device evidence established CPU resource kills in builds 166 and 168. Ordinary locking/switching, not a user force quit, is the reported trigger.

Preserve every saved measurement, Health anchor/outbox, activity and physiological formula. Recording and Bluetooth recovery remain available in background. Health background delivery does only bounded incremental work; context history, analyses, UI projection and archive drain yield to foreground work. Use monotonic budgets and cancellation where operations can continue after a phase change. Avoid repeated full-history JSON/date decoding. Projection must answer exact workout admission without materializing the full span between distant workouts.

Live and recovering activity detail must present immediately, load and prepare data off MainActor, coalesce refreshes and reject stale results. Maintain current before/during/after and recovery semantics, include live data through the current time, and preserve chart gaps. Never truncate data for scoring or delete history to improve speed.

Validate the actual reported paths with failing regressions, large-history performance evidence and the full WythinTests suite. Independently review before merging. Ship from origin/main only via tools/ship.sh; verify TestFlight processing and install on the paired phone via the same script. No external tester assignment without explicit approval, per CLAUDE.md.
