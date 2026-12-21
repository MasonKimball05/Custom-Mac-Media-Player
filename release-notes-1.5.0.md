## v1.5.0

This release lets other apps show and control what Media Player is playing, and fixes how MKV, WebM, and Opus files end, along with several playback and resume problems.

### Other Apps and Scripts

- Other apps can show what's playing, with its title, artist, album, and artwork or a still from the video, and can play, pause, skip, seek, shuffle, and repeat. This is made for Hop, a launcher, and works from AppleScript too (Script Editor > File > Open Dictionary lists the commands)
- Other apps can list recent files and saved playlists and open them, picking up where you left off
- macOS asks before letting an app do any of this. You can change your answer in System Settings > Privacy & Security > Automation
- Answers never include a file's location, a library address, or a stream's address

### Playback

- Artist and album now appear in Control Center and the Now Playing widget
- Pressing Play on something that has finished starts it again from the beginning

### Fixes

- MKV, WebM, and Opus files now move on to the next item, and repeat, when they end
- The last second and a half of sound in MKV, WebM, and Opus files is no longer cut off
- Your place in a file is saved when you pause, switch to something else, or quit, not only every few seconds, so it resumes exactly where you left it. Going back to the start counts as starting over
- Finished videos no longer stay in Continue Watching
- Next Track on the last item no longer shows the player as paused while it keeps playing
- Repeat All now works with a single item in the playlist
- Previous Track on the first item goes back to its beginning
- A network stream that fails to load no longer shows as playing

### Requirements

- macOS 26 or later, Apple Silicon
- Download from URL, and finding YouTube subtitles, need yt-dlp from [Homebrew](https://brew.sh) (`brew install yt-dlp`)

This app includes mpv, FFmpeg, and other open source software, and is distributed under the GNU General Public License, version 3. Their licenses and sources are listed inside the app, in Contents/Resources/Third-Party. Subtitles provided by [OpenSubtitles.com](https://opensubtitles.com).
