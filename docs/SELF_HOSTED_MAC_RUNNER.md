# Run MFS Fastlane builds on your Mac

This guide connects an Apple Silicon Mac to GitHub Actions as a runner for MFS
Fastlane workflows. The Get_Secrets controller still runs on GitHub's Ubuntu
runner: it reads signing values from Bitwarden, writes them to the MFS_DEV
Actions secrets, and dispatches the selected workflow. The Mac then runs the
MFS build and uploads it to TestFlight.

The setup assumes the runner and controller changes have been merged:

- [MFS_DEV #67](https://github.com/fx2-t1d/MFS_DEV/pull/67)
- [Get_Secrets #1](https://github.com/fx2-t1d/Get_Secrets/pull/1)
- [Get_Secrets_Template #1](https://github.com/fx2-t1d/Get_Secrets_Template/pull/1)

## Before you begin

- Use an Apple Silicon Mac (M1 or newer) that you control. The workflow
  requires the runner labels `self-hosted`, `macOS`, and `ARM64`.
- Keep the Mac powered on and connected to the internet while a build runs.
- You need permission to add a runner and repository variables in `fx2-t1d/MFS_DEV`.
- Only run trusted code on this computer. The build runner receives signing
  secrets and can upload builds to TestFlight.

Do not put Bitwarden tokens, signing secrets, GitHub tokens, or runner
registration tokens in this document, source code, or chat.

## 1. Install Xcode

1. On the Mac, open **Apple menu → About This Mac**. Confirm that **Chip**
   shows Apple silicon (for example, Apple M1, M2, or M3).
2. Install Xcode 26.3 from the
   [Mac App Store](https://apps.apple.com/app/xcode/id497799835) or Apple's
   [developer downloads](https://developer.apple.com/download/all/).
3. In Finder, move Xcode into **Applications** and name it
   `Xcode_26.3.app`. The workflow looks for
   `/Applications/Xcode_26.3.app`.
4. Open Xcode once. Accept the license and let it finish installing its
   components.
5. Open **System Settings → General → Date & Time** and leave **Set time and
   date automatically** enabled.

The build checks that the selected Xcode includes an iOS SDK version 26 or
newer. The workflows select Xcode using `DEVELOPER_DIR`, so they do not need
administrator access to change the Mac's system-wide Xcode selection.

## 2. Install the build tools

The repository pins Fastlane and Bundler in `Gemfile` and `Gemfile.lock`. The
runner also needs Git and Python 3.

1. If Homebrew is not installed, follow the instructions at
   [brew.sh](https://brew.sh/).
2. In Terminal, install Ruby and Python:

   ```sh
   brew install ruby python
   ```

3. Make sure Homebrew's Ruby is on your Terminal's `PATH`. Homebrew prints the
   needed command after installing Ruby; follow that command, then open a new
   Terminal window.
4. Install the Bundler version pinned by this repository:

   ```sh
   gem install bundler -v 4.0.23
   ```

5. Check that the tools are available:

   ```sh
   ruby --version
   bundle --version
   python3 --version
   git --version
   ```

If `git` is missing, open Xcode and install its Command Line Tools when
prompted.

## 3. Tell the workflows which Xcode to use

The build uses Xcode 26.3 by default. The test workflow has a different
fallback version, so set one repository variable to make both workflows use
the Xcode installation above:

1. Open the
   [MFS_DEV Actions variables settings](https://github.com/fx2-t1d/MFS_DEV/settings/variables/actions).
2. Select **New repository variable**.
3. Set the name to `XCODE_VERSION` and the value to `26.3`, then save.

The app name and variable must agree: `XCODE_VERSION=26.3` means the app must be
named `Xcode_26.3.app` in `/Applications`. If you also want to run the `Test`
workflow on this Mac, open Xcode's **Settings → Platforms** and install the
iOS Simulator runtime required by the project. To make the separate `Test`
workflow prefer the Mac, configure `RUNNER_STATUS_TOKEN` as described in the
[test runner notes](../README.md#test-workflow-runner); this is not needed for
`Build MFS`, which targets the self-hosted runner directly.

## 4. Add the Mac as a GitHub runner

1. Open **MFS_DEV → Settings → Actions → Runners**.
2. Select **New self-hosted runner**.
3. Choose **macOS** and **ARM64**.
4. Follow the commands GitHub displays to download and configure the runner.
   Use a folder in your home directory, such as `~/actions-runner`.
5. The configuration command contains a temporary registration token. Use it
   only in Terminal; never save or share it.
6. Keep the default runner labels. The build workflow requires
   `self-hosted`, `macOS`, and `ARM64`.

When setup finishes, GitHub should show the runner as **Idle** or **Online**.
The official
[GitHub runner setup guide](https://docs.github.com/en/actions/how-tos/manage-runners/self-hosted-runners/add-runners)
has screenshots and current commands.

## 5. Start the runner

For your first build, run the runner in Terminal so you can see its status:

```sh
cd ~/actions-runner
./run.sh
```

Leave that Terminal window open. It should say the runner is listening for
jobs. Keep the Mac awake while a build runs; if needed, open a second Terminal
window and run `caffeinate -i`, leaving that window open too. Press Control-C
to stop either command when finished.

You can configure the runner to start automatically as a macOS service later.
Follow GitHub's
[service setup guide](https://docs.github.com/actions/hosting-your-own-runners/managing-self-hosted-runners/configuring-the-self-hosted-runner-application-as-a-service?platform=mac);
start with the visible Terminal method until you have confirmed a successful
build.

## 6. Sync secrets and build

After the code PRs above are merged and the Get_Secrets controller is
configured:

1. In the private `Get_Secrets` repository, open **Actions** and run
   **Sync secrets and run target workflow**.
2. Enter `fx2-t1d/MFS_DEV` as the target repository.
3. Choose the trusted `main` branch.
4. Enter `build_mfs.yml` as the workflow filename.
5. Start the run. Secret sync finishes first; then the controller dispatches
   the build to the Mac.

`build_mfs.yml` builds and uploads to TestFlight. To check the signing setup
without starting a build, use `validate_secrets.yml` instead. The Mac does not
need the Bitwarden token or signing secrets stored locally; GitHub provides the
synced repository secrets to the build job.

## If something goes wrong

- **The build stays queued:** Make sure `./run.sh` is still running, the Mac is
  awake, and GitHub shows the runner online with the three required labels.
  This build intentionally does not fall back to a GitHub-hosted Mac.
- **Xcode not found:** Confirm the app path is
  `/Applications/Xcode_26.3.app` and the repository variable is `26.3`.
- **The Xcode license or components are missing:** Open Xcode on the Mac and
  finish its first-launch setup.
- **Ruby or Bundler is missing:** Check `PATH` in the same Terminal session
  used to start `./run.sh`, and confirm `bundle --version` reports 4.0.23.
- **The build fails during signing or upload:** Check the target run in the
  MFS_DEV Actions tab and verify the secret-sync controller setup. Never paste
  secret values into logs, issues, or chat.

The runner computer retains state between jobs. Do not run untrusted branches,
fork code, or unrelated workflows on this machine.
