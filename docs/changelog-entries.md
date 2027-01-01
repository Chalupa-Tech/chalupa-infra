# A changelog entry is a file of its own

In a repository that has moved, a pull request does not edit `CHANGELOG.md`.
It adds one file named after its branch, `changes/<branch>.md`: each `/`, and any run of characters other than letters, digits, `.`, `_` and `-`, is written as `-`.
`Enforce Changelog` prints the name it expects when the file is missing.
The check itself runs in the `Change Scope` job; `Enforce Changelog` runs only when it failed, so `skipped` means it passed.
Two pull requests that each add a file never conflict; two that each add lines under `## [Unreleased]` always did (platform phase 174).

## An entry

The file holds what would have stood under `## [Unreleased]`, starting with a `### ` section:

```markdown
### Added (data-estate phase 3g)

- What changed, for someone who reads the release notes.
```

It is plain UTF-8 text with headings of `###` or deeper, directly in `changes/`; a line starting `## ` is refused in a code block too.
Nothing else may be in that folder: `Enforce Changelog` refuses the pull request, and the release stops, on anything it cannot read as an entry.

A waiting entry is reworded in a pull request that changes nothing else; one with other changes may only add to it.
A pull request that deletes another change's entry is refused unless `CHANGELOG.md` then has its text under the newest version, and that version has no tag yet.
To withdraw one on purpose (its change was reverted before a release), label the pull request `changelog-entry-withdrawn`.

## What the release does

py-ranking-rig is to be released from one commit of `main`, only when asked for: `docs/fixed-commit-release.md`. This section is about the others.

`release-reusable.yml` works out the next version as before, from the pull request titles.
Its `chore: promote Unreleased to vX.Y.Z` pull request puts the entries under that version's heading in the order of their file names, after any lines still under `[Unreleased]`, and deletes the files.
Merging it releases the version, so `CHANGELOG.md` reads as it always has.

A version is never tagged while a file is left in `changes/`: it would be a merged change the notes do not name.
That can happen when a pull request merges in the minute between the promotion being made and being merged.
The Release run then fails and names the files; move their text under the version in `CHANGELOG.md`, delete them, and merge that: it releases the version.

To cut a version by hand, from a checkout of the repository beside chalupa-infra:

```bash
python3 ../chalupa-infra/scripts/ci/changelog.py promote --version X.Y.Z --date YYYY-MM-DD
```

It changes `CHANGELOG.md` and the index; commit it as `release: vX.Y.Z`, in a pull request that changes nothing else.

## Moving a repository

1. Its releases must be cut by `release-reusable.yml`; another release workflow would not read the files.
2. Merge or close its open promote pull request first.
3. In `ci.yml`, give the call to `go-ci-reusable.yml` or `python-ci-reusable.yml` the input `changelog_files: true`, and put that pull request's own entry in `changes/`.
   Let the workflow run on `labeled` and `unlabeled` too, or a label added or taken off changes nothing until the next push.
   From then on lines added under `[Unreleased]` are refused, so an open pull request with an entry there moves it to a file when it next takes in `main`.
4. If the repository's image is built from `COPY . .`, add `changes` to `.dockerignore`.
5. `/release` and `bin/brain release-check` in chalupa-brain must know the files before a service released with them moves (platform phase 175).
   Until then `release-check` stops on py-ranking-rig, saying there is nothing to release or that the promote pull request is not a plain one: read that pull request, which must change `CHANGELOG.md` and delete files in `changes/` and nothing else, and merge it with `bin/brain merge`.

Until a repository sets the input, `Enforce Changelog` asks for a change to `CHANGELOG.md` and refuses a file in `changes/`.

| Moved | Not moved | Cannot move yet: a release workflow of its own |
|---|---|---|
| py-ranking-rig | go-event-feed, go-market-store, go-notify, go-repo-template, go-schwab-accounts-and-trading, go-schwab-auth, go-schwab-feed, go-telemetry-mesh | go-platform, go-schwab-api-individual |

The code is `scripts/ci/changelog.py`, which the pull request check calls through `scripts/ci/pr_checks.py`; its tests are `scripts/ci-tests/changelog_test.py` and the cases `files-*` of `scripts/ci-tests/release-detect-version-test.sh`.
