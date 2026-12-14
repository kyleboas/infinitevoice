# InfiniteVoice

Hear Infinite Flight's radio calls in natural AI voices instead of the built-in Mac voices.

InfiniteVoice reads each call from Infinite Flight's message banner and speaks it with [Qwen3-TTS](https://github.com/QwenLM/Qwen3-TTS), an AI voice model that runs entirely on your Mac:

- **Every pilot keeps one voice.** Each callsign is given its own voice the first time it's heard and keeps it.
- **Pilots sound like where they fly from.** A British Airways pilot gets a British accent, Lufthansa a German one, Air India an Indian one, and so on. Registrations work too: N-numbers are American, G- British, C- Canadian.
- **The controller has one voice, and you have your own.**
- **Calls are read the way they're said on the radio.** "N123AB, descend and maintain 4,000ft, taxi via KF, B" becomes "November one two three Alfa Bravo, descend and maintain four thousand, taxi via Kilo Foxtrot, Bravo".
- **Calls to you (shown in yellow) jump the queue.**
- **It starts and stops with Infinite Flight.** It runs only while the game is open, then frees its memory.

It doesn't touch the game. Nothing is installed into or loaded into Infinite Flight. InfiniteVoice only looks at the game window, the same way a screen recording would.

## What you need

- **A Mac with Apple silicon** (M1 or later) and macOS 14 or later. The voice model runs on the Mac's graphics chip.
- **Infinite Flight for Mac.**
- **About 3 GB of free memory** while flying (2 GB while idle, more while speaking), and about 2 GB of disk for the model.

## Install

1. **Download** `InfiniteVoice.dmg` from the latest release on the [Releases](../../releases) page.
2. **Open it and drag InfiniteVoice onto Applications.** Then open InfiniteVoice from Applications once.
   - The app is signed with a Developer ID and notarized by Apple, so macOS opens it without warnings. Nothing else is installed: Python, the voice server and the voices are all inside the app.
   - A message explains that it runs in the background. macOS asks for permission to record the screen. Click **Open System Settings** and turn on **InfiniteVoice** under **Privacy & Security → Screen & System Audio Recording**.
3. **Open Infinite Flight.** The InfiniteVoice icon appears in the menu bar while the game is open. The first time, it downloads the voice model (about 1.6 GB, one fixed version), which takes a few minutes.
4. **Turn off the built-in voices.** In Infinite Flight's sound settings, set the ATC voice volume to 0. The banner still shows every call, and InfiniteVoice speaks it.

**Or with Homebrew:**

```sh
brew install --cask kyleboas/tap/infinitevoice
```

Then open InfiniteVoice once from Applications, and carry on from step 2's permission prompt.

InfiniteVoice opens by itself when you log in and stays hidden until Infinite Flight opens. You can turn this off under **System Settings → General → Login Items**.

### Building from source (needs Xcode)

This build also includes an optional extension that adds the voices to the Mac's own system voices. It runs the voice server from the repo, with a watcher (`launch/watch.sh`) that starts and stops it with the game.

1. Install Xcode from the App Store, then run `brew install xcodegen`.
2. Make a signing certificate: in Xcode go to **Settings → Accounts**, add your Apple ID, then **Manage Certificates… → + → Apple Development**.
3. Find your team ID, the 10-character code after `OU=`:

   ```sh
   security find-certificate -c "Apple Development" -p | openssl x509 -noout -subject
   ```

4. Clone and install:

   ```sh
   git clone https://github.com/kyleboas/infinitevoice.git
   cd infinitevoice
   TEAM=ABCDE12345 ./install.sh
   ```

   `./release.sh v1.1` builds the signed, notarized disk image, publishes it as a release and updates the Homebrew cask in `kyleboas/homebrew-tap` (created on the first release). It needs a **Developer ID Application** certificate and a notarytool profile (`xcrun notarytool store-credentials infinitevoice-notary`). `SIGN=- ./release.sh` makes an unsigned test build. The bundled Python packages are installed from `server/requirements.lock`, where every file is pinned by its SHA-256 hash.

## Using it

Click the menu bar icon:

- **Speak Infinite Flight's message banner:** the on/off switch. Turning it off stops reading the screen.
- **Controller voice:** the voice used for ATC.
- **Your callsign / Your voice:** type your callsign as it appears in the game (for example `N123AB` or `Delta 2041`). Your own calls are then spoken in the voice you pick here, which is never given to anyone else.
- **Speed and volume** for all voices.
- **Recent messages:** the last few calls read; ✓ means it has been spoken.

It's normal for macOS to show the purple screen-recording icon in the menu bar while Infinite Flight is open. Only the Infinite Flight window is captured, and only a strip at the top where the banner appears. The images are read on your Mac and thrown away. Nothing is recorded, saved or sent anywhere.

## How it works

1. The app notices when Infinite Flight opens or quits. It shows its menu bar icon and starts the voice server while the game is open, and stops the server when it quits.
2. The app watches the top strip of the Infinite Flight window through ScreenCaptureKit, and reads the banner text with Apple's on-device text recognition (Vision).
3. A call is spoken once two separate reads agree, about half a second after it appears. Cockpit labels and menus are ignored, because radio calls are sentences split by commas. Re-reads of a call already spoken are skipped.
4. The call is rewritten in radio phraseology, given a voice by callsign and accent, and sent to the local voice server (`server/server.py`, port 8822). The server streams the speech back as it's generated, usually starting within 2–4 seconds.

Everything runs on your Mac. No account is needed, and no internet connection after the voice model has downloaded.

**Performance:** the app uses about 6% of one CPU core while reading the banner. Speech generation uses the graphics chip for a few seconds per call.

## Voices

There are 80 voices: 78 English speakers with real accents, plus 2 Qwen voices. The accent groups are American, Canadian, British, Scottish, Welsh, Irish, Australian, New Zealand, South African, German, French, Dutch, Spanish, Italian, Swedish, Japanese, Indian, Arab, Brazilian and Mexican. Each voice also comes slightly lower and slightly higher in pitch, so busy airports have more distinct pilots.

Each voice is copied from a short clip of a real speaker reading the same paragraph. The clips come from the Speech Accent Archive (see License).

## Troubleshooting

- **Nothing is spoken:**
  - Check that the switch in the menu is on, and that Screen Recording is allowed for InfiniteVoice.
  - The menu shows a status line, such as "Waiting for Infinite Flight" or "Needs Screen Recording permission".
- **Logs:**
  - `~/Library/Logs/InfiniteVoice/server.log`: the voice server.
  - Every banner read and every call spoken: `log stream --predicate 'process == "InfiniteVoice"'` in Terminal.
  - Source builds log to `/tmp/infinitevoice-app.log`, `/tmp/infinitevoice.log` and `/tmp/infinitevoice-watch.log`.
- **To update:** when a new version is out, the menu shows "InfiniteVoice 1.2 is available" with an **Update** button. Or run `infinitevoice update` in Terminal (`infinitevoice version` shows what you have). Both install through Homebrew if that's how you installed it. Otherwise they download the new version from GitHub and only install it if it's signed by the same developer and notarized by Apple. The update log is `~/Library/Logs/InfiniteVoice/update.log`. From source: `git pull`, then `./install.sh`.

## Uninstall

Quit InfiniteVoice from its menu and move it from Applications to the Bin (Homebrew: `brew uninstall --cask infinitevoice`; add `--zap` to remove its settings and logs too). The downloaded model stays in `~/.cache/huggingface`; delete it there if you want the space back. Source installs: `./uninstall.sh`.

## License

- **Code:** MIT (see [LICENSE](LICENSE)).
- **Voice clips** (`server/voices/`): from the [Speech Accent Archive](https://accent.gmu.edu) (Weinberger, S., George Mason University), licensed [CC BY-NC-SA 2.0](https://creativecommons.org/licenses/by-nc-sa/2.0/). They may only be used non-commercially, with credit to the archive, and shared under the same licence.
- **Qwen3-TTS model:** by the Qwen team, under its own licence (Apache 2.0). It's downloaded the first time it runs, not included here.

InfiniteVoice is an independent project and isn't affiliated with or endorsed by Infinite Flight.
