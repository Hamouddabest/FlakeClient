# BlockInstaller

A personal, non-commercial version of **SideInstaller by FrizzleM & Cyberfilo**
(https://github.com/FrizzleM/SideInstaller), from commit cb54457. See LICENSE.md.

## Changes from the original
- New display name (BlockInstaller) and bundle id (com.blockinstaller.app)
- Upstream update check turned off
- Website files and release workflows removed; one build workflow added
- Added Flake Client (mod/FlakeClient.m)

Screens inside the app still say SideInstaller in places.

## Build
1. Put these files, including the hidden .github folder, in a GitHub repository.
2. Actions > Build BlockInstaller > Run workflow.
3. Download the result: BlockInstaller.ipa and FlakeClient.dylib.

## First install
The IPA is unsigned. Install SideStore with the official SideInstaller once,
then open BlockInstaller.ipa in SideStore, which signs and installs it.
Then open BlockInstaller, pair it (Developer Mode, iOS 27) and sign in.

Do not share the built IPA; the license allows sharing source only.
