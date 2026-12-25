# Releasing a New Version

A release is the commit that changes `VERSION`, pushed on `master`, and the tag `v<VERSION>` on
it: CI (`.github/workflows/build.yml`) builds every system for the tag and publishes the GitHub
release with the installers. Asking for a release asks for this commit, both pushes and the tag.

## Steps

1. Be on `master`, with nothing uncommitted that belongs to the release. Untracked files stay
   out of the commit. `git fetch`: the remote `master` has nothing the local one lacks.
2. The new version is the last number of `VERSION` plus one, unless the user names another.
3. Commit `VERSION` alone: `bump version to <version>`.
4. `git push origin master`.
5. Wait for the run of that commit and check the conclusion of the run itself:

   ```sh
   gh run list --commit <sha> --json databaseId,status,conclusion,url
   gh run view <id> --json status,conclusion,jobs
   ```

   Wait in the background until `status` is `completed`. `gh run watch` is not proof: a network
   error ends it while the run goes on.
6. Only a run that concluded `success` is tagged: `git tag v<version> <sha>` (a lightweight
   tag), then `git push origin v<version>`.
7. The tag starts a run of its own with the `release` job. Wait for it and check that
   `gh release view v<version>` lists the installers of every system and architecture.

## When CI Fails

- A job the runner never took ("not acquired by Runner", cancelled with no steps; seen with
  macOS arm64) is GitHub's failure: `gh run rerun <id> --failed`.
- A failure of the code (`gh run view <id> --log-failed`): no tag. Tell the user; after the fix
  is pushed, the tag goes on the commit whose run is green. A run of many local commits often
  finds what a macOS run can't: ARM Linux headers, Windows path limits, timing tests.
