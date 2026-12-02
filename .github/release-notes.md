Apple Silicon (arm64), macOS 14 or later. Built by GitHub Actions from this tag.

The app is signed ad-hoc, not with an Apple Developer ID, and is not notarized. macOS blocks it on the first launch: unzip, move `Live Dictate.app` to `/Applications`, then either run `xattr -dr com.apple.quarantine "/Applications/Live Dictate.app"`, or open it once, then choose **Open Anyway** in System Settings → Privacy & Security (on macOS 14, Control-click it and choose **Open** also works). Each new version has a new signature, so macOS asks for the Microphone and Accessibility permissions again after an update; if dictation stops typing, remove Live Dictate from System Settings → Privacy & Security → Accessibility and add it again.

Check the download against the `.sha256` file next to it. To build it yourself instead, see "Build" in the README.
