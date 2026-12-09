---
title: "Install and update"
description: "Download Sydora, make it your default browser, and how it keeps itself up to date."
---

Sydora runs on Macs with Apple silicon and macOS 15 or later. It is free and open source.

## Install

1. Download [Sydora.zip](https://github.com/Kembec/sydora-browser/releases/latest/download/Sydora.zip) from GitHub.
2. Open the zip and drag **Sydora** into your **Applications** folder.
3. Open it. macOS asks once whether to open an app downloaded from the internet.

The download is the newest Stable version of Sydora. GitHub also builds every change, and the newest of those is the [nightly release](https://github.com/Kembec/sydora-browser/releases/tag/nightly): newer, with more that has not been tried for long.

## The first launch

The first time Sydora opens, a small window walks you through setting it up before the browser window appears. Every step has a way past it: the whole thing takes a couple of minutes, or less than a minute if you skip. <kbd>Esc</kbd> goes back a step. The window has no title bar; drag it by its background.

1. **Willkommen.** Click **Los geht’s**.
2. **Nimm dein Arc mit.** If Arc is on the Mac, Sydora reads its sidebar and builds it again in a small picture as it goes: each space with its icon and color, the favorites and pinned tabs, and a count such as "3 Spaces · 2 Profile · 12 Favoriten · 84 angeheftete Tabs". Choose **Alles übernehmen**, **Auswählen …** to tick the spaces you want (and whether favorites and Arc's logins come along), or **Neu anfangen** for one empty space. Without Arc, the step says so and Sydora starts with one space.
3. **Gleich fragt macOS nach deinem Passwort.** Only when Arc's logins come along: this explains the keychain question that follows. Click **Weiter**, and macOS asks whether Sydora may read "Arc Safe Storage"; or **Logins überspringen** to take the sidebar without them. Arc is quit first if it is running. The import then runs in the background, with a small progress pill at the bottom of the window, while you go on.
4. **Spaces und Konten.** Each profile with its spaces and the Google accounts signed in to it. **Mit Google anmelden** opens Google's sign-in in a small window of that profile, for a profile that has none; it closes by itself once you are signed in.
5. **Mach es zu deinem.** A color for each space, and **Wie macOS**, **Hell** or **Dunkel** for pages and windows. The browser window behind shows each change at once.
6. **Sydora als Standardbrowser.** Only if it is not yet: **Als Standard festlegen**, and macOS asks you to confirm.
7. **Alles bereit.** **Sydora öffnen** grows the window into the browser window.

Quitting halfway brings the steps back at the next launch. If you used Sydora before it had them, you never see them; **Settings › Allgemein › Einführung › Erneut zeigen** opens them any time.

:::tip[Coming from Arc?]
Sydora can take over your spaces, favorites, pinned folders and today tabs, and with them your logins, passwords, history and extensions. See [Move over from Arc](/start/import-from-arc/). From Chrome, Edge, Brave, Firefox, Safari and others, see [Move over from another browser](/start/import/).
:::

## Make it your default browser

So that links from Mail, Slack and other apps open in Sydora: **Settings › Allgemein** (or **Settings › Links**) › **Standardbrowser** › **Als Standard festlegen**. macOS asks you to confirm.

Which window or space a link opens in is up to you; see [Links from other apps](/browsing/links/).

## Updates

Sydora updates itself. It looks for a new build when it starts and every six hours after that, and downloads it in the background. When it is ready, **Update bereit** shows at the bottom of the sidebar:

- Click **Neu starten** to install it right away. Your windows and tabs come back as they were.
- Or keep working: the update installs the next time you quit Sydora.

**Settings › Info › Updates** shows the version you have, and has **Jetzt prüfen** to look for an update at once. **Automatisch aktualisieren** turns the automatic checks off.

### Stable or Nightly

**Settings › Info › Updates › Update-Kanal** chooses where updates come from:

- **Stable**: the published versions (v0.3.0 and so on), each with its release notes on GitHub. The Stable download starts on this channel.
- **Nightly**: the newest build of every change. The nightly download starts on this channel.

Sydora never installs a version older than the one you have. If you go from Nightly back to Stable, you keep your Nightly build, and **Settings › Info** says so, until a Stable version is newer than it; that one then installs as usual. An update that was ready from the other channel is dropped when you switch.

:::note[Only Sydora's own builds]
Sydora only installs an update that comes from its own GitHub releases and is signed with Sydora's Developer ID. A download that is incomplete or signed by anyone else is thrown away.
:::

## Where your data is

Everything Sydora keeps lives in `~/Library/Application Support/Sydora`: your sidebar and settings, Chromium's profiles with your logins and history, and the AI features' folders. **Settings › Info › Daten** opens it. Once a day Sydora backs up your sidebar, boosts and settings; see [Data and privacy](/reference/data-and-privacy/#daily-backup).

## When Sydora crashes

At the next launch, Sydora asks whether to send a report, and shows it. **Bericht senden …** opens it as a new issue on GitHub, which you send from there; **Nicht senden** forgets it. Nothing is sent by itself. See [Data and privacy](/reference/data-and-privacy/#crash-reports).

## Uninstall

Quit Sydora and move it from **Applications** to the trash. To remove your data too, delete `~/Library/Application Support/Sydora`, and the backup folder if you chose one elsewhere.
