Tools for movies on your Mac: English subtitles for foreign-language films (`Movie.srt`, saved next to the movie, via Google's free Gemini Transcribe), extraction of subtitles already inside a video, a frame-exact Cutter/Splitter, and a Joiner. For macOS 12 Monterey or later, Intel Macs.

**Install**
1. Download `EnglishSubtitlesGenerator-CutJoinVideos-macOS.zip` below and unzip it.
2. Drag **English Subtitles Generator, Cut & Join Videos.app** into Applications.
3. First launch: right-click the app → **Open** → **Open**. If macOS still refuses, run this in Terminal:
   `xattr -dr com.apple.quarantine "/Applications/English Subtitles Generator, Cut & Join Videos.app"`
4. Paste your free Gemini key (from https://aistudio.google.com/apikey) and Groq key (from https://console.groq.com/keys) into the boxes at the top, then drop a movie on the window.

**What's in this version**
- **Gemini in the Subtitles tab.** Google's Gemini Transcribe now listens to the film, since Groq cut its free audio limits in December 2026. Groq's Whisper is still available.
- **New Extract tab.** Saves subtitles that are inside a video as an `.srt` file, with a list to pick from when there are several tracks, and can then translate them to English with Groq AI (best quality, a few minutes per film) or Google Translate (seconds, no key needed), keeping the original timing.

Earlier: Joiner End time fix (v1.7.6); fast HEVC .mp4 cuts with the hev1 tag (v1.7.5); outline drawn outside the letters with a thickness slider (v1.7.4); simple colour picker with hex field, exact font sizes (v1.7.3); working Upload Font… and Choose Files… buttons (v1.7.2); louder, clearer YouTube audio from 5.1 (v1.7.1); text in Merge with fonts and styles (v1.7.0); Merge tab, HEVC quick cut, Audio only, Send to Merge (v1.6.0); fewer missing subtitles, To end button and length presets (v1.5.6); time dropdowns, Joiner sort, natural drop order (v1.5.5); cut parts keep the exact frame rate (v1.5.4); quick cut for open-GOP films and trailers (v1.5.3); separate logs per tab and Clear Log (v1.5.2); new name (v1.5.1); Cutter and Joiner tabs, smart cut, cleaner subtitles (v1.5.0); charcoal and green theme (v1.4.0); whisper-large-v3 only (v1.3.1); long films wait out Groq's hourly limit (v1.3.0); audio track picker (v1.1.0); 30-second parts for sync, `Movie.srt` naming (v1.0.0).

See the README for details and error codes.
