# WHOOP and Trio mock delivery | December 29, 2026

Based on [Trio dev 0c91901](https://github.com/eswagents/trioagent/commit/0c91901a077a9f5d43d430bf7faf98fe2a96ba3f). The source of truth for the browser build is patches/0002-whoop-tester.patch. In a clean checkout, apply the patch once before local testing. The browser build applies it automatically. Keep this experiment on a dedicated simulator with upload disabled. No hardware safety certification or clinical validation is implied.

## What changes the simulated pump

There are two separate actions. Sustained high heart rate can start a Gym target without an answer. Separately, the app detects busy minutes and applies a fading post-workout profile percentage. The two can overlap. A percentage is an input to a nonlinear algorithm. It does not describe delivered units. The percentage can affect basal, sensitivity and carb calculations. A user override can change which fields are scaled.

In a paired run at the existing initial workout scale, the logarithmic dynamic ISF fixture went from zero basal to a positive temporary rate with unchanged bolus and duration. The candidate blocks the workout percentage for that mode. This does not disable the separate Gym target. Thirteen other standard fixtures produced nine changed requests and four unchanged requests. These are one-step calculations, not a closed-loop simulation or confirmed deliveries.

The candidate checks pump type and upload status at calculation time as well as before starting Gym. It rejects an inactive override percentage, stale or malformed packets and duplicate lessons. Neither vetoes the pending workout. Undo restores the streak. Only qualified sessions can finish on the clock after broadcast stops. Training requires at least nine occupied five-minute bins in each of six hours, with one representative value per bin. This engineering filter is provisional. A skipped workout and an overlapping workout still deserve explicit provenance in the next version.

## What it learns

The current learner is a bounded two-event rule. It changes one shared workout percentage from subsequent glucose. Answers do not train a classifier. Simulated insulin cannot cause changes in externally observed CGM. A low afterward is an association with that context, not evidence that the mock dose failed. An unexecuted or blocked change must never be presented as treatment efficacy.

## Next experiments in order

1. **Measure enacted delivery.** Assign one workout ID and one loop ID. Save signal age, device and mode, activity confidence, user correction, insulin and carbs on board, glucose slope, active target, baseline and experimental requests, and MockKit acknowledgments. Include failures, cancellation and replacement. Match basal intervals by duration and integrate only until replaced. Count actual mock boluses once. Require the mock device identity to match again at enactment. Isolate target storage and upload queues by simulated profile. A name match and a later uploaded flag are insufficient ownership or isolation.
2. **Learn activity from corrections.** Compare the first minutes of each session using rolling heart-rate mean, peak minus mean, repeated peaks and recovery between sets. Add motion only after checking coverage. Train on older sessions and evaluate later weeks. Include sauna, yoga, rest and unknown as hard negatives. Ask only when uncertain and treat no answer as unknown in the proposed classifier. Keep lifting separate from cardio. Track false starts per day, missed workouts, time to detection and questions per week. Completed-session summaries cannot be used as live features.
3. **Compare policies under identical conditions.** Replay ordinary Trio, Gym only, scale only and both. Stratify by activity, pre-exercise trend, insulin on board, meals and time of day. Include sensor gaps, duplicate readings, switch to a different pump, startup, crossing midnight and two workouts in one day. Stop a candidate on any unexplained increase, stale-data action or override conflict. Replay measures requested insulin differences. To study resulting glucose, use an independent physiology simulator that responds to each simulated dose. Evaluate lows, highs, overnight outcomes and worst cases on held-out sessions. Require independent clinical and engineering review before considering real delivery.
4. **Keep recovery exploratory.** Test whether recovery or sleep adds predictive value beyond activity, glucose, meals and actual insulin history on later weeks. Do not use an unvalidated readiness score as an insulin multiplier.

## NOOP integration

Discovery uses the service identifiers in the [WHOOP 4](https://github.com/ryanbr/noop/blob/main/docs/PROTOCOL_WHOOP4.md) and [5/MG](https://github.com/ryanbr/noop/blob/main/docs/PROTOCOL_WHOOP5.md) profiles. A service is a hint. Only validated standard heart-rate notifications from the selected peripheral supply live readings. Generic devices are labeled unverified. No proprietary writes, account access, firmware operations or NOOP source code are included.

For the next classifier, align [NOOP motion exports](https://github.com/ryanbr/noop/blob/main/docs/RAW_DATA_CAPTURE.md) by strap time. Keep receipt time separately. Deduplicate delayed samples and restrict backfill to retrospective labels. Never issue a new delivery action because an old workout arrived. Reconcile corrected or deleted [WHOOP records](https://developer.whoop.com/docs/developing/webhooks/) by workout ID.

## Test evidence and limits

On December 29, 2026, 241 standalone tests and 27 selected iPhone 17 simulator tests passed. The suites overlap. The simulator checkout also contained a local compatibility edit to PumpEventFinalizationTests.swift, excluded from this change. The phone, strap, background reconnection and end-to-end mock delivery remain unverified.

The simulator logged a dictionary-versus-array warning for settings/temptargets.json. TempTargetsStorage.saveTempTargetsToStorage calls the generic unique append in FileStorage, which attempts a single object before retrying an array. The warning matches that first attempt. Target creation and cancellation tests passed. These tests do not prove a complete disk round trip, so add a persistence test before changing the shared reader.

## Reproduction

Run the algorithm suite in the applied checkout with `TZ=Europe/Berlin swift test --package-path AlgorithmPackage`. The paired replay uses Trio's synthetic parity suite. Run `python3 whoop_activity_check.py /path/to/workouts.csv` for the offline two-class benchmark. It prints aggregate results and stores no health data. It uses the first 70% of sessions for training, split by day, and scores the rest using mean recall across walking and lifting. It cannot measure live detection or treatment effect.

See the [EASD/ISPAD position statement](https://pmc.ncbi.nlm.nih.gov/articles/PMC11732933/).
