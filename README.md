# nvNotes

A macOS 15 note-taking application in the style of nvALT and Notational Velocity.

- Create and edit notes stored as plain text or basic Markdown files.
- A single search field both finds and creates notes. Type to filter the list, press Return to create a new note with that title if none matches.
- Quickly search the contents of all notes in your selected folder.
- Find/replace strings within notes.
- The selected folder is monitored for external changes and reflects them in nvNotes in near-real time, so you can optionally store it in a network-synced location, like iCloud Drive.
- Easily open notes in external editors you might have installed.
- Edit Markdown notes as plain text, then view the static, formatted version in-place (for files 5 MB and smaller).
- Please note that the window intentionally uses fixed dimensions and cannot be made fullscreen or resized at this time.

I've always loved nvALT for its wonderful simplicity (even though I only ever used a tiny fraction of its features) and for its storing of notes as plain text files without any kind of database. But I wanted something a bit more bespoke. So nvNotes is everything I loved about nvALT and none of the stuff I never used – nice and simple.

![nvNotes' main window with a sample note selected.](README_hero_image.png)

## Installation

nvNotes is not signed with an Apple Developer ID and is not notarized. To launch it, you can either disable Gatekeeper, remove the quarantine flag manually with the command below (using the appropriate path for your installation, of course), navigate to System Settings > Privacy & Security and click "Open Anyway" after first attempting a launch, or build it yourself with Xcode (open `nvNotes.xcodeproj` in Xcode and choose Product > Build).

```sh
xattr -dr com.apple.quarantine "/Applications/nvNotes.app"
```

## System Requirements and Security

- macOS 15.6.0 or later, Apple Silicon only.
- Sandboxed, uses Apple's Hardened Runtime, and is compliant with Swift 6 (Strict Concurrency and Strict Memory Safety); built against Xcode 26.3.
- File access is limited to the single folder you select for storing notes.

## Support

If you find a bug, please report it here on GitHub and I will try to fix it. If it affects macOS 15, I will try harder. Please be as thorough in your reporting as you can.

You're welcome to request features or changes if you're so-inclined, and I will give such requests due consideration, but just know that this application was built first and foremost for an audience of one and I consider it largely feature-complete at this time.

nvNotes is available in English only, by design.

## Note

I am not a software engineer; all of the code for this project was written by Anthropic's Claude models. That said, I use all of the applications under this account regularly in my daily life, so while they're not perfect, I'm confident in their efficacy and general reliability.

## License

nvNotes is free software, licensed under the GNU General Public License, version 3 only (GPL-3.0-only). Copyright © 2026 avenged110. The full license text is in `COPYING`.

## Acknowledgments

nvNotes is a modernized and heavily feature-stripped reimplementation of nvALT (https://github.com/ttscoff/nv, Copyright © 2012 Elasticthreads and Brett Terpstra), which is itself based on Notational Velocity (https://github.com/scrod/nv, Copyright © 2011 Zachary Schneirov). nvNotes is not affiliated with, endorsed by, or supported by these authors.

The find highlighting is adapted from nvALT's `LinkingEditor.m` (BSD-3-Clause, Copyright © 2010 Zachary Schneirov). Its notice is reproduced in the `NOTICES` folder and in the application's Credits.
