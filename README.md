# InfiniteVoice

Hear Infinite Flight's radio calls in natural AI voices instead of the built-in Apple voices.

InfiniteVoice reads each call from Infinite Flight's message banner and speaks it with [Pocket TTS](https://github.com/kyutai-labs/pocket-tts), a small AI voice model that runs entirely on your Mac (you can switch to [Qwen3-TTS](https://github.com/QwenLM/Qwen3-TTS) in the menu):

- **Every pilot keeps one voice.** Each callsign is given its own voice the first time it's heard and keeps it.
- **Pilots sound like where they fly from.** A British Airways pilot gets a British accent, Lufthansa a German one, Air India an Indian one, and so on. Registrations work too: N-numbers are American, G- British, C- Canadian.
- **Controllers sound like the country you're in.** Heathrow is British, Frankfurt German, Tokyo Japanese. Countries without a matching voice get an American one. With American controllers, Ground, Tower, Approach and Departure are different people.
- **You have your own voice.**
- **Calls are read the way they're said on the radio.** "N123AB, descend and maintain 4,000ft, taxi via KF, B" becomes "November one two three Alfa Bravo, descend and maintain four thousand, taxi via Kilo Foxtrot, Bravo".
- **Calls to you (shown in yellow) jump the queue.**
- **It keeps up with the game.** The voice starts being made the moment a call appears, and the next call is prepared while the current one plays. On a busy frequency, other aircraft's calls that have waited more than 15 seconds are skipped; calls to or from you never are.
- **It starts and stops with Infinite Flight.** It runs only while the game is open, then frees its memory.

It doesn't touch the game. Nothing is installed into or loaded into Infinite Flight. InfiniteVoice only looks at the game window, the same way a screen recording would. It also reads flight data, such as your position, altitude, speed, radio station, the wind and the callsigns of aircraft near you, from Infinite Flight Connect, the game's own data link. It never sends the game a command.

## What you need

- **A Mac with Apple silicon** (M1 or later) and macOS 14 or later. The voice model runs on the Mac's graphics chip.
- **About 1 GB of free memory** while flying, and about 230 MB of disk for the model. With the optional Qwen3-TTS model: about 3 GB of memory and 1.6 GB more disk.

## Install

1. **Install** by running this in Terminal:

   ```sh
   curl -fsSL https://raw.githubusercontent.com/kyleboas/infinitevoice/main/install.sh | sh
   ```

   It downloads the latest release, checks it against the SHA-256 checksum published with the release, puts the app in Applications and adds the `infinitevoice` command to `~/.local/bin`. Python, the voice server and the voices are all inside the app.
2. **Allow Screen Recording.** The installer opens InfiniteVoice. A message explains that it runs in the background, and macOS asks for permission to record the screen. Click **Open System Settings** and turn on **InfiniteVoice** under **Privacy & Security → Screen & System Audio Recording**.
3. **Open Infinite Flight.** The InfiniteVoice icon appears in the menu bar while the game is open. The first time, it downloads the voice model (about 230 MB, one fixed version), which takes a minute or so.
4. **Turn off the built-in voices.** In Infinite Flight's sound settings, set the ATC voice volume to 0. The banner still shows every call, and InfiniteVoice speaks it.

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
   TEAM=ABCDE12345 ./install-from-source.sh
   ```

   `./release.sh v1.1` builds the disk image and publishes it, with its SHA-256 checksum, as the release that `install.sh` downloads. The bundled Python packages are installed from `server/requirements.lock`, where every file is pinned by its SHA-256 hash.

## Using it

Click the menu bar icon:

- **InfiniteVoice:** the on/off switch, with a status line below it. Turning it off stops reading the screen.
- **Your voice:** the voice for your own calls, which is never given to anyone else. The play button lets you hear it. Type your callsign in the AI controller's window, or let it be learned from calls addressed to you (shown in yellow) and from your own calls: with **Infinite Flight Connect** on, a callsign none of the aircraft around you has must be yours. Until it is typed or learned, the controller leaves it out of calls. When you change your callsign, your first call or two may use another voice.
- **Model:** which AI model makes the voices. A model is downloaded the first time you pick it; the current one keeps speaking until the new one is ready.
  - **Pocket TTS (faster)** is the default. Calls usually start within a second, even on battery, and it uses the least memory.
  - **Qwen3-TTS (slower)** is the model used up to version 1.5. It needs a 1.6 GB download and about 3 GB of memory, and long calls can start several seconds late or pause between phrases while the game is busy, especially in Low Power Mode.
- **Speed and volume** for all voices, from the next call.
- **Radio sound:** how much calls sound like they come over an aircraft radio, from the next call.
  - **Modern** is the default: matched to real air traffic control recordings. The voice is narrow and level, some aircraft come in clean and others with hiss, and each call ends in a short click. Now and then an aircraft is far away and comes in scratchy. Pilots sound like they are in a plane: rushing air in an airliner, a droning propeller behind a registration such as N123AB, and quieter on the ground. Some also have wind behind them, and some controllers have other people talking in the tower.
  - **Noisy** is more like an old radio or a scanner: hiss and a burst of static on every call, with the same sounds behind some voices.
  - **Original (no noise)** only narrows the voice, as in versions up to 1.6.2.
  - **Off** plays the voices as they are.
- **Unicom traffic:** made-up pilots to keep you company where there is no controller. Off by default; choose **Light** (up to two aircraft) or **Busy** (up to four).
  - They taxi, depart, fly circuits and land on the runway real pilots are calling, with registrations and accents from the country you're in. Airliners join in at airports with airline service, or once a flight number has been heard there.
  - They start a few seconds after you tune to an airport's Unicom, on the runway that suits the wind, and stop when you tune away. This needs **Infinite Flight Connect** switched on in the game's settings.
  - Without Connect they start once a call on Unicom (yours or another pilot's) names a runway, and stop when a call names another frequency, or after 15 minutes without a real call.
  - Real calls come first: a made-up aircraft waits while you use the runway, and goes around if you call final or departure ahead of it.
  - **You only hear them.** They aren't in the game, on the map or in the banner.
- **AI controller:** a controller just for you. It talks and you fly; it never controls the aircraft. It needs **Infinite Flight Connect** switched on in the game's settings. Press **⌃⌥A** (Control-Option-A) in the game, or **Open** in the menu, for a small panel that floats over the game. It shows the last instruction and a numbered list of what you can ask for at that moment: press the number, and the keyboard goes back to the game, or click it. Drag the panel where you like; **⌃⌥A** again closes it, and **Esc** only gives the keyboard back. Type your callsign once and it is remembered. The rest is filled in: it takes the airport you're at, your flight plan's destination, or the one you just left while the destination is still over 100 nm away, and the best runway for the wind. You can pick others.
  - **Vectors to land** (in the air, within 100 nm): headings and altitudes to the final approach course, the approach clearance (ILS, RNAV or visual, as you choose), the landing clearance with the wind, and then taxi to parking. Choose **Going around** or just climb away, and you are brought back for another approach. You can change the runway or approach on the way.
  - **Taxi to runway** and **Taxi to parking** (on the ground): a route by taxiway name, holding short of and crossing runways on the way, then takeoff clearance and the handover to departure. Type a gate, or leave it empty for the nearest parking. If you leave the route you get a new one, and you can ask for one.
  - Your requests and readbacks are spoken in your voice. **Say again** repeats the last instruction. **Cancel request** ends it.
  - It ends when you tune to a real controller, and Unicom traffic pauses while it is talking to you.
  - **What it can't do:** it doesn't see other aircraft. It doesn't know which approaches a runway really has, or published procedures. It keeps you above the terrain using a coarse map, so look out of the window too. Where OpenStreetMap has no taxiway names, you taxi at your discretion. For use in the simulator only.
- **Waiting calls:** calls read but not yet spoken. Each one disappears as soon as it has been spoken.

It's normal for macOS to show the purple screen-recording icon in the menu bar while Infinite Flight is open. Only the Infinite Flight window is captured, and only a strip at the top where the banner appears. The images are read on your Mac and thrown away. Nothing is recorded, saved or sent anywhere.

The text of a call is kept only until it has been spoken, then deleted. It is never written to a log or a file.

## How it works

1. The app notices when Infinite Flight opens or quits. It shows its menu bar icon and starts the voice server while the game is open, and stops the server when it quits.
2. The app watches the top strip of the Infinite Flight window through ScreenCaptureKit, and reads the banner text with Apple's on-device text recognition (Vision). Infinite Flight's calls use fixed wording, so a misread word is put back to the command word it must have been; numbers are kept as read.
3. A call is spoken once two separate reads agree, about half a second after it appears. Cockpit labels and menus are ignored, because radio calls are sentences split by commas. Re-reads of a call already spoken are skipped.
4. The call is rewritten in radio phraseology, given a voice by callsign and accent, and sent to the local voice server (`server/server.py`, port 8822). The server streams the speech back as it's generated, usually starting within a second. If the game leaves the graphics chip too busy to keep up, a long call is spoken phrase by phrase, waiting at its natural pauses, instead of staying silent until all of it is ready.

Everything runs on your Mac. No account is needed, and no internet connection after the voice model has downloaded, with one exception: the first time you use the AI controller at an airport, its taxiways are downloaded from OpenStreetMap (the request holds only the airport's position) and kept for a month.

**Performance:** the app uses about 6% of one CPU core while reading the banner. Speech generation uses the graphics chip for one to five seconds per call.

## Voices

There are 82 voices: 80 English speakers with real accents, plus 2 made with Qwen3-TTS. The accent groups are American, Canadian, British, Scottish, Welsh, Irish, Australian, New Zealand, South African, German, French, Dutch, Spanish, Italian, Swedish, Japanese, Indian, Arab, Brazilian and Mexican.

Each voice is copied from a short clip of a real speaker. Most clips are of people talking freely, so the voices sound less like someone reading aloud. All the New Zealand and Swedish voices, and some of the German, Dutch, Brazilian, Japanese and Arab ones, still come from people reading the same paragraph. See License for the sources.

## Troubleshooting

- **Nothing is spoken:**
  - Check that the switch in the menu is on, and that Screen Recording is allowed for InfiniteVoice.
  - The menu shows a status line, such as "Waiting for Infinite Flight" or "Needs Screen Recording permission".
- **It stops speaking, or keeps restarting:** check free disk space. When the disk is nearly full, macOS empties apps' caches and quits the apps to do it, which breaks text recognition. InfiniteVoice then uses a simpler, less accurate text reader while macOS rebuilds the good one, which takes a minute or more. Calls can still be missed until you free up space.
- **Words are wrong for the first minute or two:** the first time after installing, or after a macOS update, macOS has to prepare its accurate text reader. InfiniteVoice uses the simpler one until it is ready.
- **Logs:**
  - `~/Library/Logs/InfiniteVoice/server.log`: the voice server (which model and voice, how long, how fast; never what was said).
  - The app's status messages: `log stream --predicate 'process == "InfiniteVoice"'` in Terminal.
  - Source builds log to `/tmp/infinitevoice-app.log`, `/tmp/infinitevoice.log` and `/tmp/infinitevoice-watch.log`.
- **To update:** run `infinitevoice update`, or the install command again. When a new version is out, the menu also shows "InfiniteVoice 1.6 is available" with an **Update** button that does the same. `infinitevoice version` shows what you have. After an update, macOS asks for Screen Recording permission again (the app isn't signed with an Apple certificate, so macOS sees each version as new): turn InfiniteVoice off and on again under **Privacy & Security → Screen & System Audio Recording**. The update log is `~/Library/Logs/InfiniteVoice/update.log`. From source: `git pull`, then `./install-from-source.sh`.

## Uninstall

```sh
infinitevoice uninstall
```

This removes the app, the command, and its settings and logs. The downloaded model stays in `~/.cache/huggingface`; delete it there if you want the space back. Source installs: `./uninstall.sh`.

## License

- **Code:** MIT (see [LICENSE](LICENSE)).
- **American voice clips** (`server/voices/short/american_*.wav`): from the [EARS](https://sp-uhh.github.io/ears_dataset/) dataset (Richter et al., 2024) and the [Expresso](https://speechbot.github.io/expresso/) dataset (Nguyen et al., 2023), by way of [Kyutai's voice collection](https://huggingface.co/kyutai/tts-voices), both licensed [CC BY-NC 4.0](https://creativecommons.org/licenses/by-nc/4.0/): non-commercial use only, with credit. They were shortened, resampled to 24 kHz and levelled; `voices.json` names the source of each.
- **Most other voice clips** (those whose `source` in `voices.json` names them): from the [Edinburgh International Accents of English Corpus](https://huggingface.co/datasets/edinburghcstr/edacc) (EdAcc, Sanabria et al., 2023, University of Edinburgh) and the [AppTek Call-Center Dialogues](https://huggingface.co/datasets/apptek-com/apptek_callcenter_dialogues) (AppTek), both licensed [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/). They were shortened, resampled to 24 kHz and levelled, and the changed clips are shared under the same licence.
- **The remaining voice clips** (`server/voices/`): from the [Speech Accent Archive](https://accent.gmu.edu) (Weinberger, S., George Mason University), licensed [CC BY-NC-SA 2.0](https://creativecommons.org/licenses/by-nc-sa/2.0/). They may only be used non-commercially, with credit to the archive, and shared under the same licence.
- **Tower background talk** (`App/tower-room.m4a`): made with Pocket TTS from the American, Canadian, British, Irish and Australian voice clips above, under the same terms as those clips.
- **Taxiways:** © [OpenStreetMap contributors](https://www.openstreetmap.org/copyright), [ODbL](https://opendatacommons.org/licenses/odbl/). Downloaded per airport, not included here.
- **Airports and runways** (`App/runways.tsv`): from [OurAirports](https://ourairports.com/data/), public domain.
- **Terrain** (`App/terrain.bin`): made from [NOAA ETOPO1](https://www.ncei.noaa.gov/products/etopo-global-relief-model), public domain.
- **Pocket TTS model:** by [Kyutai](https://huggingface.co/kyutai/pocket-tts), licensed [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/), in the [MLX version](https://huggingface.co/mlx-community/pocket-tts). It's downloaded the first time it runs, not included here.
- **Qwen3-TTS model** (optional): by the Qwen team, under its own licence (Apache 2.0). It's downloaded if you pick it.

InfiniteVoice is an independent project and isn't affiliated with or endorsed by Infinite Flight.
