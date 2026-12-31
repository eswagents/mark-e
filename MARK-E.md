# mark-e

mark-e is Evan's own build of [Trio](https://github.com/nightscout/Trio), an open-source
automated insulin delivery app for iOS. It is the same app Trio is, with one addition of its
own: **WHOOP**. It installs alongside a stock Trio rather than replacing it, with its own
bundle identifier, app group and URL scheme, so his live therapy app is untouched.

It is built from this repository's `dev` branch, signed and delivered through TestFlight by the
"4. Build Trio" workflow, which is started by hand.

## The WHOOP experiment

Resistance training makes Evan more sensitive to insulin for a few hours afterwards. mark-e reads
his heart rate from the WHOOP strap, notices a workout, and reduces insulin for a while once it
ends.

**Heart rate arrives over Bluetooth**, from the strap's standard Heart Rate Broadcast, read
on the phone. It does not use WHOOP's cloud API: that API publishes no continuous heart rate,
its workout summaries can arrive up to 20 minutes late, and its terms forbid using it to support
a medical device. Heart Rate Broadcast has to be switched on in the WHOOP app, and a WHOOP update
can switch it back off.

**How big the cut is, is learned from Evan's own history, not chosen by hand.** After each
workout the app asks a question that needs no feedback: how much of the insulin that actually
acted in the hours afterwards would have had to go, to keep the lowest reading at 80 mg/dL. That
is zero whenever nothing went low. The cut follows the 60th percentile of the last 40 workouts.
Replayed on 119 held-out workouts, that took lows after a workout from 40% to 23%.

An earlier rule that nudged the cut up after a low and down after a high was removed: replayed on
296 real workouts it ran to its 30% ceiling and stayed there for 74% of the time. On a simulated
pump a cut can never be seen working, so any rule that reacts to outcomes runs to a limit.

**Not every workout earns the same cut.** Comparing each workout's following hours against the
same clock time on a matched day without one, the extra risk of going low came mostly from
sessions clustered together, not from every session:

| Session | Cut |
|---|---|
| Lifting | the full learned cut |
| A second session within 6 hours, of any kind | the full learned cut |
| A walk on its own | none; isolated walks showed no extra risk |
| Cardio, or anything unlabelled | half, and the screen says it is untested |

## The gates and caps

Every one of these is in the code tree and covered by tests that run in CI on each push.

- **Never a real pump.** WHOOP changes nothing unless the pump is the Pump Simulator.
- **Never with Nightscout upload on**, because another Trio on the same Nightscout could import
  a temp target and run it on a real pump.
- **Re-checked at the last moment.** Both of the above are asked again immediately before a dose
  is enacted, not only when the cut started, because settings can change mid-loop.
- **Capped at 30%**, and the algorithm clamps anything stored outside 70–100% back into range.
- **Expires on its own.** The cut holds at full strength for 90 minutes, then fades to nothing by
  3 hours. A temp target carries its own duration, so it still ends if the app never runs again.
- **Fails safe.** Stale heart rate (older than 2 minutes), a disconnected strap, implausible
  readings, or settings that cannot be read all mean no adjustment. No change is always the
  default; the app returns to normal insulin rather than carrying on with an old number.
- **Asleep unless confirmed.** The algorithm runs where it cannot read the pump or settings, so
  it trusts nothing by itself: without a fresh confirmation from the app, within 11 minutes, it
  uses normal insulin. A stored cut survives a restart but stays asleep until confirmed again.
- **Audited.** Every adjustment, block, cancellation and failure is recorded with its signal,
  size, start, end and reason, viewable in the app.
- **Direction is tested.** Under Trio's logarithmic dynamic ISF a percentage cut raises insulin
  instead of lowering it, so that route is refused there and a high temp target is used instead.
  A test runs the real algorithm on that mode and fails if any target mark-e can choose increases
  the insulin requirement. Cuts under 3% are refused, because a target 1 mg/dL above normal was
  measured raising insulin.

## How to turn it off

**Settings → WHOOP → "Let WHOOP change insulin".** Turning it off returns insulin to normal
straight away: it throws away any cut in progress and cancels a running WHOOP Gym target, and the
algorithm itself checks the switch, so insulin returns to normal even if that cleanup fails or
the app is killed. Nothing WHOOP does is permanent, and no WHOOP state can outlive the switch.

To stop it more bluntly, "Forget this WHOOP" on the WHOOP screen unpairs the strap. Turning on
Nightscout upload, or selecting a real pump, also stops every adjustment by itself.

## Running the tests

```
swift test --package-path AlgorithmPackage
```

`AlgorithmPackage` symlinks `Trio/Sources` and `TrioTests/OpenAPSSwiftTests`, so this compiles
and tests the same WHOOP code the app ships, with no simulator. CI runs it on every push to
`dev` as the "mark-e tests" workflow.
