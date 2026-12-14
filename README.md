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
- **Xcode** (free, from the App Store), plus **Homebrew** for two small tools.
- **A free Apple ID** added to Xcode, to sign the app. No paid developer account is needed.

## Install

1. **Install the tools:**

   ```sh
   brew install xcodegen uv
   ```

2. **Make a signing certificate,** if you don't have one. Open Xcode, then go to **Settings → Accounts**. Add your Apple ID, select your team, click **Manage Certificates…**, then **+ → Apple Development**.

3. **Find your team ID:**

   ```sh
   security find-certificate -c "Apple Development" -p | openssl x509 -noout -subject
   ```

   The 10-character code after `OU=` is your team ID, for example `ABCDE12345`.

4. **Download and install:**

   ```sh
   git clone https://github.com/kyleboas/infinitevoice.git
   cd infinitevoice
   TEAM=ABCDE12345 ./install.sh
   ```

   The first install downloads the voice model (about 1 GB) and builds the app into `~/Applications`. It takes a few minutes.

5. **Open Infinite Flight.** InfiniteVoice starts with it; look for its icon in the menu bar. The first time, macOS asks for permission to record the screen. Allow it under **System Settings → Privacy & Security → Screen & System Audio Recording → InfiniteVoice**, then quit and reopen Infinite Flight.

6. **Turn off the built-in voices.** In Infinite Flight's sound settings, set the ATC voice volume to 0. The banner still shows every call, and InfiniteVoice speaks it.

## Using it

Click the menu bar icon:

- **Speak Infinite Flight's message banner:** the on/off switch. Turning it off stops reading the screen.
- **Controller voice:** the voice used for ATC.
- **Your callsign / Your voice:** type your callsign as it appears in the game (for example `N123AB` or `Delta 2041`). Your own calls are then spoken in the voice you pick here, which is never given to anyone else.
- **Speed and volume** for all voices.
- **Recent messages:** the last few calls read; ✓ means it has been spoken.

It's normal for macOS to show the purple screen-recording icon in the menu bar while Infinite Flight is open. Only the Infinite Flight window is captured, and only a strip at the top where the banner appears. The images are read on your Mac and thrown away. Nothing is recorded, saved or sent anywhere.

## How it works

1. A watcher (`launch/watch.sh`) checks every 2 seconds whether Infinite Flight is open. It starts the voice server and the menu bar app when the game opens, and stops both when it quits.
2. The app watches the top strip of the Infinite Flight window through ScreenCaptureKit, and reads the banner text with Apple's on-device text recognition (Vision).
3. A call is spoken once two separate reads agree, about half a second after it appears. Cockpit labels and menus are ignored, because radio calls are sentences split by commas. Re-reads of a call already spoken are skipped.
4. The call is rewritten in radio phraseology, given a voice by callsign and accent, and sent to the local voice server (`server/server.py`, port 8822). The server streams the speech back as it's generated, usually starting within 2–4 seconds.

Everything runs on your Mac. No account and no internet connection are needed after installing.

**Performance:** the app uses about 6% of one CPU core while reading the banner. Speech generation uses the graphics chip for a few seconds per call.

## Voices

There are 80 voices: 78 English speakers with real accents, plus 2 Qwen voices. The accent groups are American, Canadian, British, Scottish, Welsh, Irish, Australian, New Zealand, South African, German, French, Dutch, Spanish, Italian, Swedish, Japanese, Indian, Arab, Brazilian and Mexican. Each voice also comes slightly lower and slightly higher in pitch, so busy airports have more distinct pilots.

Each voice is copied from a short clip of a real speaker reading the same paragraph. The clips come from the Speech Accent Archive (see License).

## Troubleshooting

- **Nothing is spoken:**
  - Check that the switch in the menu is on, and that Screen Recording is allowed for InfiniteVoice.
  - The menu shows a status line, such as "Waiting for Infinite Flight" or "Needs Screen Recording permission".
- **Logs:**
  - `/tmp/infinitevoice-app.log`: every banner read and every call spoken.
  - `/tmp/infinitevoice.log`: the voice server.
  - `/tmp/infinitevoice-watch.log`: when Infinite Flight opened and closed.
- **After updating** (`git pull`), run `./install.sh` again.

## Uninstall

```sh
./uninstall.sh
```

This removes the app and the watcher. The downloaded model stays in `~/.cache/huggingface`; delete it there if you want the space back.

## License

- **Code:** MIT (see [LICENSE](LICENSE)).
- **Voice clips** (`server/voices/`): from the [Speech Accent Archive](https://accent.gmu.edu) (Weinberger, S., George Mason University), licensed [CC BY-NC-SA 2.0](https://creativecommons.org/licenses/by-nc-sa/2.0/). They may only be used non-commercially, with credit to the archive, and shared under the same licence.
- **Qwen3-TTS model:** by the Qwen team, under its own licence (Apache 2.0). It's downloaded at install time, not included here.

InfiniteVoice is an independent project and isn't affiliated with or endorsed by Infinite Flight.
