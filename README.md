<img src="icon/icon.png" width="128" alt="">

# Duo Installer

**Tired of plugging in and copying the same builds over and over?** Save your signed apps in one folder, point this tool at it, and install them from your iPhone with a tap.

A companion for people who make their own builds with nxnative. It works with any app you have signed yourself. This is an unofficial project and is not connected to nxnative.

> **Early version.** Both ways of installing work on the author's iPhone Duo and Mac, but `setup.sh` has not yet been run from start to finish on another Mac. Back up your saves, and please open an issue if a step fails.

- **No VPN and no pairing file.**
- **Your certificate stays with you.** You build and sign it with your own Apple account.
- **Two ways to install:** over Wi-Fi from your Mac, or from a USB-C drive plugged into your iPhone.

| 12.5 GB app, iPhone Duo | Time to send |
|---|---|
| Drive in the phone | 14 seconds (about 900 MB/s) |
| Wi-Fi from the Mac | About 11 minutes, estimated from a measured 19 MB/s |

iOS then needs a few minutes to unpack a big app.

## What you need

- A Mac with macOS 15 or newer and Xcode, with your Apple account added in Xcode › Settings › Accounts
- A paid Apple developer account (free accounts only sign apps for 7 days)
- An iPhone with Developer Mode turned on. Tested only on an iPhone Duo with iOS 27.3
- Apps that are **already signed** for your iPhone

## Set it up (once)

1. Connect your iPhone to your Mac with a cable and unlock it.
2. Open Terminal in this folder and run `./setup.sh`. It asks for the folder with your signed apps.
3. Do the three steps it shows at the end: pair the phone, install the certificate, turn on its trust switch.

## Install an app

**From a drive (fastest)**
1. Open **Duo Installer Helper** on your Mac, on the same Wi-Fi as your iPhone.
2. Plug the drive into your iPhone. Open **Duo Installer** and choose the folder on the drive.
3. Tap **Install** and keep the app open until it says **Sent**.

**Over Wi-Fi**
1. Open **Duo Installer Helper** on your Mac and leave it open.
2. In **Duo Installer**, tap **Install** under **From your Mac**.

The icon can sit near 60% for a few minutes. That is iOS unpacking the app, so don't cancel it.

## Sign an app

`tools/sign-ipa.sh unsigned.ipa profile.mobileprovision "Signed Apps/My App 1.0.ipa"`

## Keep your saves

Install a new version **over** the old one. **Deleting an app deletes its saves.** Back up anything you care about first.

## If something goes wrong

| What you see | What to do |
|---|---|
| Looking for your Mac | Open the helper. Check that both are on the same Wi-Fi |
| The certificate isn't in Settings | iOS drops it after a few minutes. AirDrop `local/ca.cer` to the phone |
| Cannot connect | Turn on the switch in Certificate Trust Settings, then close and reopen the app |
| Not signed yet | The IPA has no profile that matches it. Sign it first |

## How it works and what it can access

- **Wi-Fi:** the helper runs Apple's own `devicectl` tool. After an install it deletes the copy of that app that Apple's tool leaves in its cache.
- **Drive:** iOS wants a small info file from another computer, so the helper serves only that. The app itself goes from the drive to iOS inside your phone.
- **The certificate** is made on your Mac during setup. It works only for `localhost` and your Mac's local name, and the key that could make more is deleted. To remove it, delete the profile in Settings › General › VPN & Device Management.
- The phone and Mac talk over an encrypted connection with a key only they have. Nothing is sent to the internet.
- **Never share the `local` folder.** It holds your keys and your phone's ID.

This project contains no games and no links to any.

## License

MIT. See [LICENSE](LICENSE).
