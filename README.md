# Retarget

Use an old Mac as an external display for another Mac, over a Thunderbolt cable.

Your main Mac gets an extra 5K screen, shown on the old Mac without compression. The old Mac's keyboard and mouse then control your main Mac.

**The old Mac needs macOS 13 or later. For a 5K iMac, that means 2017 or later:** the 2014 and 2015 models cannot run it.

[![Watch the 46-second introduction to Retarget](https://img.youtube.com/vi/txQLaaUiv78/maxresdefault.jpg)](https://youtu.be/txQLaaUiv78)

Watch the 46-second introduction (click the picture). 日本語版: [紹介](https://youtu.be/GgQBVAE8QPE)、[入れ方と使い方](https://youtu.be/2erob4OVEq8)

Only the picture, keyboard and mouse go through the cable. Apps on your main Mac cannot use the old Mac's camera, microphone or speakers. For video calls with a MacBook's lid closed, connect a webcam with a microphone to the MacBook.

The picture is not compressed, but color is sent in less detail than brightness (YCbCr 4:2:0), so small colored text can look slightly softer than on a directly connected display.

## What you need

- Two Macs with macOS 13 or later. To check, choose Apple menu > About This Mac.
- A **Thunderbolt** port on both. Not every Mac has one: the 12-inch MacBook and the MacBook Neo have only USB-C ports, which look the same.
- A **Thunderbolt** cable. Look for a lightning bolt on its plugs. A charging cable has the same plug but does not work.

Tested with a MacBook Pro (M1 Pro, macOS 15) and an iMac 27" 5K 2017 (macOS 13).

## Install

Prefer to watch? [This 2-minute video](https://youtu.be/MfsNAblRzEw) shows all the steps.

Connect the two Macs with the cable. Then do steps 1 to 4 on the old Mac first, and again on your main Mac.

### 1. Copy the app

**[Download Retarget](https://github.com/yhirose/retarget/releases/latest/download/Retarget.dmg)** and double-click the downloaded file. In the window that opens, drag one app onto the Applications folder:

- On the old Mac: **Retarget Receiver**
- On your main Mac: **Retarget**

### 2. Try to open it

Open the Applications folder and double-click the app. macOS shows a warning, because the app is not registered with Apple. This is expected. Click **Done** or **Cancel**.

Do not click Move to Trash: it deletes the app. If you did, repeat step 1.

### 3. Allow it to open

1. Open System Settings and click **Privacy & Security** on the left.
2. Scroll down, almost to the bottom, to **Security**.
3. Next to the message about the app, click **Open Anyway**, and confirm.

If the button is not there, repeat step 2 and look again.

### 4. Give the permissions

A Setup window lists what the app still needs. Click the button next to each item, and turn the app on in the settings that open. On the old Mac, the Setup window hides while System Settings is in front: click Retarget Receiver in the Dock to see it again.

If macOS offers **Quit & Reopen**, choose it. If it asks whether the app may find devices on your local network or accept incoming connections, click **Allow**.

The window closes when everything is allowed. On your main Mac, Retarget then has no window, only an icon in the menu bar at the top of the screen.

### Done

The two Macs connect by themselves, and the old Mac shows your main Mac's new screen. The first time, this can take half a minute.

## Use

- **To arrange the screens,** open System Settings > Displays on your main Mac and click Arrange. The new screen is called Retarget.
- **To use the old Mac itself again,** hold the Esc key for a second. To go back, click Retarget Receiver in the Dock.
- **To see the menu,** click Retarget's icon in the menu bar, or right-click Retarget Receiver in the old Mac's Dock (hold Esc for a second first if the Dock is not in sight). There you can open Setup again, choose whether the app opens at login (Retarget Receiver does unless you turn it off), and quit.
- **To update,** choose Update to x.y… when it appears in the menu, on both Macs. The apps check GitHub once a day and install nothing by themselves.
- **To remove Retarget,** turn off Open at Login in the menu, quit the app, and drag it from the Applications folder to the Trash, on both Macs.

## Troubleshooting

- **Nothing happens when I open Retarget:** it has no window once it is set up. Look for its icon in the menu bar. Opening it again shows the Setup window.
- **The Macs do not connect:** check that the cable is a Thunderbolt cable and that both apps are open. Then click Retarget's icon in the menu bar: the menu says what is wrong. If it says "Not allowed yet", choose Setup…. If the cable and the apps are fine, open System Settings > Network on both Macs: Thunderbolt Bridge must be in the list, as Retarget connects only through it.
- **A key types twice:** this can come from the keyboard itself; Retarget sends every key press it gets. Try another connection (cable, wireless) or another keyboard.

## Build from source

You need Xcode 16 or later.

```sh
scripts/make-signing-cert.sh    # once, so permissions survive updates
scripts/build-apps.sh           # the apps, in .build/bundles
scripts/make-dmg.sh             # optional: .build/Retarget.dmg
scripts/make-release.sh         # a release: the DMG, update zips and appcasts, signed with your Sparkle key
```

## Support

One person develops Retarget, so there is no user support. You can report a problem in [Issues](https://github.com/yhirose/retarget/issues), but please do not count on an answer or a fix.

## License

Retarget is free software under the [MIT License](LICENSE). It comes with no warranty: you use it at your own risk, and the author is not liable for any damage it causes.

The apps include [Sparkle](https://sparkle-project.org) for updates, under its own license (in each app's Contents/Resources/Sparkle-LICENSE.txt).
