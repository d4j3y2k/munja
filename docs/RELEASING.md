# Releasing

A release is two things on GitHub: the source as **one snapshot commit**, and a **preview zip** attached to a draft release. This page is the whole procedure.

## Current status

**No notarized download exists.** The zip is signed ad hoc by default and labeled `preview`. An ad hoc signature shows the app is unchanged since it was signed, not who signed it, and Gatekeeper may block the app after download. Do not remove quarantine or tell anyone to disable Gatekeeper. A download that opens without friction needs a Developer ID Application certificate, notarization, and a check on a separate Mac. An Apple Development certificate does not satisfy that.

The package is Apple silicon only (`arm64`). The deployment target is macOS 14, but Munja has only been run on macOS 26: do not advertise earlier versions as verified.

There is no GitHub Actions workflow. Packaging runs on your Mac, and the steps below are complete without one.

## 1. Prepare `main`

1. Set the version in one place: `MunjaPlaces.version` in `app/Sources/MunjaCore/NoteRules.swift`. `app/run.sh`, `scripts/package.sh` and `munja version` all read it.
2. Add the version to `CHANGELOG.md`, and change the zip's name in `README.md`.
3. Run the tests and compile both configurations:

   ```sh
   cd app
   swift test
   swift build -c release -Xswiftc -DMUNJA_CONTROL   # the dev build
   cd ..
   ```

   `scripts/package.sh` (step 3) compiles the release build without `MUNJA_CONTROL`.
4. Commit.

## 2. Check the tree for anything private

Everything in the tree is published. The working history is not, but the tree must be clean by itself.

```sh
scripts/privacy-scan.sh main
```

It searches that commit's files for home folder paths, email addresses, Tailscale names and private addresses, signing identities, common key and token shapes, and a personal name outside the copyright lines; it lists every file that isn't text, to look at by eye; and it exits non-zero if anything is found. It knows nothing specific to you. Put the words only you would recognise (host names, real session and tab names, project names) one pattern per line in `.git/info/private-words`, which is never part of any commit, and the scan searches for those too.

The scan complements reading the diff; it does not replace it. Also check by eye:

- examples in `docs/` and names in test fixtures are invented;
- comments explain the code without anecdotes about a person or a machine;
- any image shows no real text.

## 3. Build the zip

```sh
scripts/package.sh
```

This builds the release configuration **without** `-DMUNJA_CONTROL` into `app/.build-package`, with no debug info and no local paths, puts `Munja.app` together with the `munja` command inside it at `Contents/Helpers/munja`, signs both, and writes:

- `dist/Munja-VERSION-macos-arm64-preview.zip`
- `dist/Munja-VERSION-macos-arm64-preview.zip.sha256`

Then it unpacks the zip into a scratch folder and checks the result with `scripts/validate-package.py`: the bundle holds only the expected files, the bundle identifier and version are right, `codesign --verify --strict --deep` passes, both binaries are `arm64` only, `munja version` matches, no path of the build machine is in either binary, and none of the dev build's control code is in the app. It never touches a running Munja and never launches the app it built.

- `MUNJA_SIGN_IDENTITY` names a certificate to sign with; the default, `-`, is ad hoc. The zip is still a preview either way.
- `MUNJA_BUILD_ROOT` and `MUNJA_DIST_DIR` move the build folder and the output.
- `BUILD-INFO.txt` in the zip records the version and the **tree** the package was built from, and whether the checkout had uncommitted changes. Build from a clean commit: `source_tree` then equals `git rev-parse vVERSION^{tree}` on GitHub.

The script does not start the app, so before publishing, open the zip's app once yourself, in a second user account or on another Mac if your own Munja is running: two copies would fight over the hotkeys and the saved state. Check that it starts, ⇧⌘Space shows it, the permission prompts appear, and ⌘↵ pastes.

## 4. Make the snapshot commit

GitHub's `main` is a chain of snapshot commits, one per release. Each holds exactly the tree of the local `main` at that release, has the previous snapshot as its only parent, and is authored with the public no-reply address. The local `public` branch is that chain.

The first release has no parent:

```sh
export GIT_AUTHOR_NAME='David Kim' GIT_COMMITTER_NAME='David Kim'
export GIT_AUTHOR_EMAIL='208108813+d4j3y2k@users.noreply.github.com'
export GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
COMMIT=$(git commit-tree 'main^{tree}' -m 'Munja 0.1.0')
git branch public "$COMMIT"
unset GIT_AUTHOR_NAME GIT_COMMITTER_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_EMAIL
```

Every later release adds one commit on top, with `-p public`:

```sh
export GIT_AUTHOR_NAME='David Kim' GIT_COMMITTER_NAME='David Kim'
export GIT_AUTHOR_EMAIL='208108813+d4j3y2k@users.noreply.github.com'
export GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
COMMIT=$(git commit-tree 'main^{tree}' -p public -m 'Munja 0.2.0')
git update-ref refs/heads/public "$COMMIT"
unset GIT_AUTHOR_NAME GIT_COMMITTER_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_EMAIL
```

Check what was made, and scan it once more, since this commit is what gets pushed:

```sh
git log --format='%H %an <%ae> | %cn <%ce> | %s' public    # only snapshot commits, only the no-reply address
git diff --stat main public                               # empty: the same tree
git ls-tree -r --name-only public                         # every published file
scripts/privacy-scan.sh public
```

A snapshot's message is its title and nothing else: commit messages on `main` are not copied.

## 5. Publish

Nothing above touches the network. These steps do.

Once, install the guard and add the remote. The guard is a `pre-push` hook that refuses to push anything that isn't part of the `public` chain, so a mistyped push cannot upload the working history. It is copied, not linked, so it is there whichever branch is checked out; copy it again if `scripts/pre-push` changes:

```sh
cp scripts/pre-push .git/hooks/pre-push && chmod +x .git/hooks/pre-push
gh repo create d4j3y2k/munja --public --description 'A floating draft panel for macOS, for writing to coding agents'
git remote add github https://github.com/d4j3y2k/munja.git
git config remote.github.push refs/heads/public:refs/heads/main
```

For each release:

```sh
VERSION=0.1.0
git push github public:main
git tag "v$VERSION" public
git push github "v$VERSION"
gh release create "v$VERSION" --repo d4j3y2k/munja --draft --prerelease \
  --title "Munja $VERSION (preview)" \
  --notes "Apple silicon preview. Not notarized: macOS may block it after download. See the README for installing, permissions and what Munja reads and runs. Changes: https://github.com/d4j3y2k/munja/blob/v$VERSION/CHANGELOG.md" \
  "dist/Munja-$VERSION-macos-arm64-preview.zip" \
  "dist/Munja-$VERSION-macos-arm64-preview.zip.sha256"
```

The tags are lightweight, so they carry no tagger name or address. The release is a draft: download the zip from it in a browser on another Mac (so Gatekeeper's download checks run), try it, then publish the draft on GitHub.

Never push `main`, `--all` or `--mirror` to this remote.

## Toward a notarized release

Not done, and not set up. It would need:

- a Developer ID Application certificate and a `notarytool` keychain profile;
- signing with the hardened runtime (`--options runtime`) and a secure timestamp, and an entitlements file with `com.apple.security.automation.apple-events`, because Munja sends an Apple event to Rex. `scripts/package.sh` signs without the hardened runtime today, as `app/run.sh` does, so the package behaves like the builds in daily use; the hardened build would need its own test of sending, of ⌘J and of ⌘U's helper processes;
- `xcrun notarytool submit --wait`, `xcrun stapler staple`, and `spctl --assess` on the result;
- the name `…-macos-arm64-notarized.zip`, kept apart from previews.
