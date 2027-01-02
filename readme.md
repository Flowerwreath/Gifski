<div align="center">
	<img src="Stuff/AppIcon-readme.png" width="200" height="200">
	<h1>Webpski</h1>
	<p>
		<b>Convert videos to high-quality animated WebP on your Mac</b>
	</p>
	<br>
	<br>
	<br>
</div>

This is a macOS app that converts videos to animated WebP with [`libwebp`](https://chromium.googlesource.com/webm/libwebp), in full color and up to 60 FPS.

You can also produce smaller lower quality files when needed with the “Quality” slider.

Webpski supports all the video formats that macOS supports (`.mp4` or `.mov` with H264, HEVC, ProRes, etc). The [QuickTime Animation format](https://en.wikipedia.org/wiki/QuickTime_Animation) is not supported. Use [ProRes 4444 XQ](https://en.wikipedia.org/wiki/Apple_ProRes) instead. It's more efficient, more widely supported, and like QuickTime Animation, it also supports alpha channel.

Webpski has a bunch of settings like changing dimensions, speed, frame rate, quality, cropping, looping, and more.

## About this fork

This is a fork of [Gifski](https://github.com/sindresorhus/Gifski) that outputs animated WebP instead of GIF. It cannot create GIFs and does not include the `gifski` encoder. Use the original app for that.

It uses its own name, bundle identifier, app group, and URL scheme (see `Config.xcconfig`), so it can be installed next to the App Store version. Crash reporting is disabled. The download links below are for the original app.

To build it, you need Xcode 26 or later with the Metal Toolchain (`xcodebuild -downloadComponent MetalToolchain`) and SwiftLint. It is ad-hoc signed by default. The share extension only works when signed with a development team.

## Download

[![](https://sindresorhus.com/assets/download-on-app-store-badge.svg)](https://apps.apple.com/app/id1351639930)

Requires macOS 26 or later.

**Older versions**

- [2.23.0](https://github.com/sindresorhus/Gifski/releases/download/v2.23.0/Gifski.2.23.0.-.macOS.13.zip) for macOS 13+
- [2.22.3](https://github.com/sindresorhus/Gifski/releases/download/v2.22.3/Gifski.2.22.3.-.macOS.12.zip) for macOS 12+
- [2.21.2](https://github.com/sindresorhus/Gifski/releases/download/v2.21.2/Gifski.2.21.2.-.macOS.11.zip) for macOS 11+
- [2.20.2](https://github.com/sindresorhus/Gifski/releases/download/v2.20.2/Gifski.2.20.2.-.macOS.10.15.zip) for macOS 10.15+
- [2.16.0](https://github.com/sindresorhus/Gifski/releases/download/v2.16.0/Gifski.2.16.0.-.macOS.10.14.zip) for macOS 10.14+
- [2.4.0](https://github.com/sindresorhus/Gifski/files/3991913/Gifski.2.4.0.-.High.Sierra.zip) for macOS 10.13+

**Non-App Store version**

A special version for users that cannot access the App Store. It won't receive automatic updates. I will update it here once a year.

[Download](https://www.dropbox.com/scl/fi/kavioam2qu6feughgznl7/Gifski-1781358496.zip?rlkey=2yk36qdq3t7jitmdmptakh6si&raw=1) *(3.0.3 · macOS 26+)*

## Features

### Share extension

Webpski includes a share extension that lets you share videos to Webpski. Just select Webpski from the Share menu of any macOS app.

> Tip: You can share a macOS screen recording with Webpski by clicking on the thumbnail that pops up once you are done recording and selecting “Share” from there.

### System service

Webpski includes a [system service](https://www.computerworld.com/article/2476298/os-x-a-quick-guide-to-services-on-your-mac.html) that lets you quickly convert a video to animated WebP from the **Services** menu in any app that provides a compatible video file.

### Bounce (yo-yo) playback

Webpski includes the option to create animations that bounce back and forth between forward and backward playback. This is a similar effect to the bounce effect in [iOS's Live Photo effects](https://support.apple.com/en-us/HT207310). This option doubles the number of frames so the file size will double as well.

<!-- ### Batch conversion

You can use the Shortcuts app to do batch conversions or any kind of automated WebP generation. Look for the “Convert Video to Animated WebP” action in the Shortcuts app. -->

## Tips

#### Quickly copy or save the WebP

After converting, press <kbd>Command+C</kbd> to copy the WebP or <kbd>Command+S</kbd> to save it.

#### Change the dimensions with the keyboard

<img src="https://user-images.githubusercontent.com/170270/59964494-b8519f00-952b-11e9-8d16-47c8bc103a61.gif" width="226" height="80" align="right">

In the width/height input fields in the editor view, press the arrow up/down keys to change the value by 1. Hold the Option key meanwhile to change it by 10.

## Screenshots

<img src="Stuff/screenshot1.jpg" width="720" height="450">
<img src="Stuff/screenshot2.jpg" width="720" height="450">
<img src="Stuff/screenshot3.jpg" width="720" height="450">
<img src="Stuff/screenshot4.jpg" width="720" height="450">

## Building from source

To build the app in Xcode, you need to have SwiftLint installed first:

```sh
brew install SwiftLint
xcode-select --install
```

## FAQ

#### The generated files are huge!

Try reducing the dimensions, FPS, or quality. Animated WebP works best with short video clips.

#### Why are frame rates above 60 FPS not supported?

Browsers slow down an animation to 10 FPS if its frames are 10 milliseconds or shorter, which rules out, for example, 120 FPS.

The highest frame rate you can choose is the one of the video. 59.94 FPS video is converted at exactly 59.94 FPS. Screen recordings only contain a frame when something changes, so the frame rate while something moves counts, not the average.

#### How can I convert a sequence of PNG images to an animated WebP?

Install [FFmpeg](https://www.ffmpeg.org/) (with Homebrew: `brew install ffmpeg`) and then run this command:

```
TMPFILE="$(mktemp /tmp/XXXXXXXXXXX).mov"; \
	ffmpeg -f image2 -framerate 30 -i image_%06d.png -c:v prores_ks -profile:v 5 "$TMPFILE" \
	&& open -a Webpski "$TMPFILE"
```

Ensure the images are named in the format `image_000001.png` and adjust the `-framerate` accordingly.

[*Command explanation.*](https://avpres.net/FFmpeg/sq_ProRes.html)

#### How can I run multiple conversions at the same time?

This is unfortunately not supported in the app itself, but you can do it from the Shortcuts app using the shortcut action that comes with the app.

If you know how to run a terminal command, you could also run `open -na Webpski` multiple times to open multiple instances of Webpski, where each instance can convert a separate video. You should not have the editor view open in multiple instances though, as changing the quality, for example, will change it in all the instances.

#### Is it possible to convert from WebM?

Webpski supports the video formats macOS supports, which does not include WebM.

You can convert your video to MP4 first with [this app](https://apps.apple.com/app/id1518836004).

#### Can I contribute localizations?

We don't plan to localize the app.

#### Can you support Windows and Linux?

No.

#### [More FAQs…](https://sindresorhus.com/apps/faq)

## Press

- [Five Mac Apps Worth Checking Out - September 2019 - MacRumors](https://www.macrumors.com/2019/09/04/five-mac-apps-sept-2019/)

## Built with

- [libwebp](https://chromium.googlesource.com/webm/libwebp) - WebP encoder
- [Defaults](https://github.com/sindresorhus/Defaults) - Swifty and modern UserDefaults
- [DockProgress](https://github.com/sindresorhus/DockProgress) - Show progress in your app's Dock icon

## Maintainers

- [Sindre Sorhus](https://github.com/sindresorhus)
- [Kornel Lesiński](https://github.com/kornelski)

## Related

- [Sindre's apps](https://sindresorhus.com/apps)

## License

MIT (the Mac app) + [libwebp license](https://chromium.googlesource.com/webm/libwebp/+/refs/heads/main/COPYING)
