# Kept run logs

GitHub deletes the runs, logs and artifacts of a public repository after at most 90 days. This folder keeps the logs of the runs that an article quotes, so its links still work after that.

Both runs are of commit `79994430baea7450279b27a5a380c27371616711` on `main`, started on 2027-01-01 at 19:31 UTC by the push that merged #9. All their jobs passed.

| File | Run and job | What to look for |
|---|---|---|
| [`e2e-53188348141/package.log`](e2e-53188348141/package.log) | E2E 53188348141, `package` (job 164707697757) | The Product is composed, signed with a throwaway key and packaged. |
| [`e2e-53188348141/day1.log`](e2e-53188348141/day1.log) | E2E 53188348141, `day1` (job 164708598607) | Lines 1585 to 1604: the canary and the four refused packages. Lines 1617 to 1852: Day 1, from the 39 blobs of the package to `no external packets captured`. |
| [`e2e-53188348141/wrongkey.log`](e2e-53188348141/wrongkey.log) | E2E 53188348141, `wrongkey` (job 164710249428) | Line 1647: the controller refuses the application's signature. |
| [`ci-53188348044/test.log`](ci-53188348044/test.log) | CI 53188348044, `test` (job 164707697532) | Line 1440: 93 passed, 0 failed, 0 skipped. |

The files are the job logs as GitHub's API returned them, with nothing removed or changed. They hold the runner's timestamps and terminal color codes. Where a log shows `***`, GitHub masked a value before it wrote the log.

The logs are a record, not signed evidence. [evidence.md](../evidence.md) describes the evidence files that each run uploads.
