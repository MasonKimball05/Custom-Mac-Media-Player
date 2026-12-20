## v1.4.0

This release adds downloading from the web, finding subtitles online, searching what was said in a video, exporting clips, and playing from a media library on another computer. The sidebar and controls have been redesigned, and the app is now signed and notarized, so it opens without a security warning. mpv is now included, so there is nothing else to install.

### Subtitles

- **Find Subtitles Online** (Shift+Cmd+F) works out what you're watching from the file and looks for subtitles that fit: OpenSubtitles.com for films and TV, including an exact match for your copy of the file when there is one, and YouTube itself for videos downloaded from there. No account is needed for a few downloads a day; signing in to a free OpenSubtitles account gives you more (Settings > Subtitles)
- **Keep what you find**: add subtitles to the video file itself, so they work in any player, or have Media Player load them whenever you play it. Adding them doesn't change the picture or sound
- **Search Subtitles** (Cmd+F) lists everything said in the video in the sidebar. Type a word to find it, and click a line to jump there
- Translate subtitles into your language, on your Mac, with Apple's Translation framework
- Subtitles move above the controls while they're showing
- Media Player remembers whether you last had subtitles on or off

### Download from URL

- Download a video or its audio from YouTube or any other site yt-dlp supports (Shift+Cmd+D), as MP4, MKV, M4A, MP3, Opus, FLAC, or WAV
- Download whole playlists, picking which videos to include
- Include subtitles, with automatic captions and YouTube's translations
- Downloads run in the background, with progress in the toolbar

### Clips

- **Export Clip** (Cmd+E) saves part of a video or song as its own file, from the A–B loop or times you type. Exact cuts on any frame, or Fast copies with no quality loss

### Library

- Browse, search, and play a media library on another computer running [shelf](https://github.com/MasonKimball05/shelf), and pick up where you left off on any Mac
- Send files and finished downloads to the library

### Updates

- Media Player now checks for new versions once a day and can install them for you. Choose how in Settings > General, or use Media Player > Check for Updates

### Interface

- A redesigned sidebar: larger thumbnails with lengths and progress, full titles, the total length of the playlist, and a glow in the colors of what's playing
- A redesigned controls bar, with a full-width scrubber, a one-click CC button, and one settings menu for subtitles, audio, chapters, speed, and adjustments
- Thumbnails for MKV, WebM, AVI, and similar files in the scrubber, the home screen, and the playlist
- Remove Duplicates, in the playlist menu

### Fixes

- Fixed missing thumbnails and lengths when more than one MKV, WebM, or AVI file was in the playlist
- Fixed subtitles sometimes freezing on one line in MP4 and MOV files while the video played on
- Fixed a crash, a switch to audio only, and a freeze when loading a subtitle file
- MKV, AVI, and similar files reliably resume from where you left off
- YouTube's automatic captions show one line at a time, instead of two stacked together
- Opening a file from Finder no longer adds it several times or opens hidden windows
- Keyboard shortcuts work right after launch

### Requirements

- macOS 26 or later, Apple Silicon
- Download from URL, and finding YouTube subtitles, need yt-dlp from [Homebrew](https://brew.sh) (`brew install yt-dlp`)

This app includes mpv, FFmpeg, and other open source software, and is distributed under the GNU General Public License, version 3. Their licenses and sources are listed inside the app, in Contents/Resources/Third-Party. Subtitles provided by [OpenSubtitles.com](https://opensubtitles.com).
