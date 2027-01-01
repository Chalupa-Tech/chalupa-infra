# A release made from one commit of main

A repository can release one tested commit of `main` while `main` goes on.
py-ranking-rig is the first; every other service is released as `docs/changelog-entries.md` says.

What goes wrong without it: a release pull request that follows `main` is rewritten by every merge.
Its tests start again each time, and a yes to it no longer names what is released.
py-ranking-rig's v0.26.0 was rewritten 72 times.

## Ask for a release

Start the repository's `Release` workflow by hand, on `main`:

```bash
gh workflow run release.yml -R Chalupa-Tech/py-ranking-rig --ref main
```

With `-f commit=<full id>` it releases that commit of `main` and not the newest one.

It opens `chore: promote Unreleased to vX.Y.Z`: one commit on top of the released one, which moves the entries in `changes/` under the version's heading and changes nothing else.
The tests start when it opens and run on the released commit.
Merges to `main` change neither the pull request nor its tests, and a push to `main` makes no release pull request.
Two kinds of merge concern it: one that rewords a note the release took makes it conflict, and it is asked for again.
One that takes a change back and withdraws its note does not: the release still holds that change, and says so. Ask again if it should not go out.
Never press "Update branch" on it: a release moved onto another commit is refused.

The version comes from the pull request titles since the last release, as elsewhere; with no `feat:` among them it is a patch.

## Merge it

Merging publishes the commit the pull request names: that commit is tagged, built and deployed, not the merge.
What was merged to `main` since stays there with its entries, for the next release.

Nothing is tagged when:

- a check named in `tests_check` (`ci / Full Test Suite`, unless the caller says otherwise) did not pass in the newest CI run of that pull request, or that run has not ended;
- the pull request holds anything besides the notes;
- its commit is not on `main`'s own line, or is not newer than the last release;
- the version is tagged on another commit, or was tagged by hand.

The run fails and says which. Once it is put right, run it again, or wait for the next push to `main`, which tries again while the newest version in `CHANGELOG.md` is not released.
When the version has its GitHub release but its image or deploy is missing, run the failed jobs of that run again: the next push names the run, and does not do its work.
Do not choose all its jobs: until the deploy has ended well, that builds the image a second time under the same version.

## When something changes while it waits

| What happened | What to do |
|---|---|
| Later work should go out too | Ask for a release again: the waiting pull request is closed and a new one opened. It needs a new yes. |
| A test failed for a reason outside the code | Put the label `full-tests` on, or run the failed jobs again. The commit is the same, so a yes stands. |
| A migration was merged since the tests ran | Run the tests again in the same way: the database tests take the migrations of chalupa-infra's `main`. |
| The released commit has a fault, and its pull request is not merged | Merge the repair to `main` and ask again. To leave other work out, revert that work on `main` first: a fix made on a side branch is not on `main`'s line, and the next version would not count it. |

After the merge, a release that cannot be published (its tests are red for a real fault, say) blocks the next one.
Revert that merge on `main` while the version has no tag, which puts its notes back into `changes/`, then merge the repair and ask again.

A commit from before the last release's pull request was merged is refused: its `changes/` still holds the notes that release took.

## Move a repository

The repository merges by squash, as all of ours do: the version is read from the titles on `main`'s own line.
The image's own settings in `release.yml` (its context, say) are those of `main` at the merge, not of the released commit.

1. Its entries are files already (`docs/changelog-entries.md`).
2. Merge or close its open release pull request.
3. In one pull request:
   - `release.yml` runs on `push` to `main` and on `workflow_dispatch` with an input `commit`, and calls `release-reusable.yml` with `fixed_commit: true` and `commit: ${{ inputs.commit }}`;
   - `release.yml` passes `tests_check`, one check a line, when more than `ci / Full Test Suite` must have passed, such as the image's;
   - `release.yml` grants `checks: read`, `actions: read` and `pull-requests: read` beside `contents: write`: that is how the run reads what CI did;
   - a build argument that holds the commit is written `NAME={commit}`: `github.sha` there is the merge, and the run refuses it;
   - `ci.yml` gives `python-ci-reusable.yml` and `image-check-reusable.yml` the input `fixed_release: true`.

`go-ci-reusable.yml` has no such input yet, so a Go service cannot move.

The code is `scripts/ci/release_fixed.py`, and its tests are `scripts/ci-tests/release_fixed_test.py`.
The design and what it was chosen over: chalupa-brain `workstreams/platform/briefs/2027-01-rig-release-from-a-fixed-commit.md`.
