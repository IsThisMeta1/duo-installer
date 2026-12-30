<img src="icon/icon.png" width="128" alt="">

# Duo Installer

**Tired of plugging in and copying the same builds over and over?** Save your signed apps in one folder, point this tool at it, and install them from your iPhone with a tap.

A companion for people who make their own builds with nxnative. It works with any app you have signed yourself. This is an unofficial project and is not connected to nxnative.

> **Early version.** All three ways of installing work on the author's iPhone Duo and Mac, but `setup.sh` has not yet been run from start to finish on another Mac. Back up your saves, and please open an issue if a step fails.

- **No VPN and no pairing file.**
- **Your certificate stays with you.** You build and sign it with your own Apple account.
- **Three ways to install:** from a USB-C drive plugged into your iPhone, from your own Google Drive, or over Wi-Fi from your Mac.
- **Turn off what you don't use.** Each way has its own switch.

> **You still need your Mac for all three.** Keep **Duo Installer Helper** open on it, on the same Wi-Fi as your iPhone. With a USB-C drive or Google Drive the app itself never passes through the Mac, but iOS needs a small info file from it.

| iPhone Duo | Measured speed | A 12.5 GB app |
|---|---|---|
| Drive in the phone | About 900 MB/s | 14 seconds |
| Google Drive | 30–35 MB/s | About 6–7 minutes (estimate) |
| Wi-Fi from the Mac | 19 MB/s | About 11 minutes (estimate) |

Google Drive depends on your internet speed.

iOS then needs a few minutes to unpack a big app.

## What you need

- A Mac with macOS 15 or newer and Xcode, with your Apple account added in Xcode › Settings › Accounts
- A paid Apple developer account (free accounts only sign apps for 7 days)
- An iPhone with Developer Mode turned on. Tested only on an iPhone Duo with iOS 27.3
- Apps that are **already signed** for your iPhone
- For Google Drive only: a Google account with enough free space

## Set it up (once)

1. Connect your iPhone to your Mac with a cable and unlock it.
2. Open Terminal in this folder and run `./setup.sh`. It asks for the folder with your signed apps.
3. Do the three steps it shows at the end: pair the phone, install the certificate, turn on its trust switch.

## Install an app

**From a drive (fastest)**
1. Open **Duo Installer Helper** on your Mac, on the same Wi-Fi as your iPhone.
2. Plug the drive into your iPhone. Open **Duo Installer** and choose the folder on the drive.
3. Tap **Install** and keep the app open until it says **Sent**.

**From Google Drive**
1. Connect Google Drive once (see the next section).
2. Open **Duo Installer Helper** on your Mac and leave it open.
3. In **Duo Installer**, tap **Install** under **From Google Drive**. Stay in the app until it says **Sent**.

**Over Wi-Fi**
1. Open **Duo Installer Helper** on your Mac and leave it open.
2. In **Duo Installer**, tap **Install** under **From your Mac**.

The icon can sit near 60% for a few minutes. That is iOS unpacking the app, so don't cancel it.

## Connect your Google Drive (optional, once)

You make your own free Google project, so nobody else is involved. It needs no payment: skip Google's **Start free** offer, which asks for a card.

**1. Upload your signed apps** to a private folder on [drive.google.com](https://drive.google.com). Don't share the folder or the files.

**2. Make a Google project** at [console.cloud.google.com](https://console.cloud.google.com), with the same Google account:
1. Click **Select a project › New project**, name it, click **Create**, then select it.
2. Turn on the [Google Drive API](https://console.cloud.google.com/apis/library/drive.googleapis.com) and the [Google Picker API](https://console.cloud.google.com/apis/library/picker.googleapis.com).
3. Open **Google Auth Platform › Get started**. Enter an app name and your email, and choose **External**.
4. Under **Audience › Test users**, add your own Google address. Without this, Google blocks the sign-in.
5. Under **Clients › Create client**, choose **Desktop app**, then click **Download JSON**. Google shows this file only once.

**3. Connect it on your Mac:**
1. In **Duo Installer Helper**, click **Connect…** next to Google Drive and choose the `client_secret` file.
2. Sign in. Google may say the app is unverified or being tested. That is your own project: check its name before you continue.
3. Pick the **app files themselves**, not the folder, and click **Insert**.

Then open **Duo Installer** on your iPhone and pull down to refresh.

**Good to know**
- **New uploads don't appear by themselves.** Click **Add Apps…** in the helper and pick them. The ones you picked before stay.
- **The sign-in ends after 7 days** while your Google project is in "Testing". Click **Add Apps…** and sign in again. Publishing your Google project should remove this limit, but Google asks for more details first.
- New Google settings can take from 5 minutes to a few hours to work.
- Downloads use Wi-Fi only, never mobile data.
- **Keep the `client_secret` file private.** Never upload, share or post it. The helper keeps its own copy, so you can delete the download.

## Turn sections on or off

- **iPhone:** tap the switches button at the top of **Duo Installer**.
- **Mac:** use the switches in **Duo Installer Helper**.

Off only hides or pauses a section. Your folder, sign-in and picked apps are kept. You need the helper open even when **Your Mac** is off on the iPhone.

## Update Duo Installer

Quit **Duo Installer Helper**, get the new version (`git pull`), and run `./setup.sh` again. It keeps your settings.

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
| Turned off in Duo Installer Helper | Turn the switch on in the helper on your Mac |
| The Google sign-in has ended | Click **Add Apps…** in the helper and sign in again |
| Google blocks the sign-in | Add your address under **Audience › Test users**, wait a few minutes, try again |
| An app from Google Drive is missing | Pick the file itself with **Add Apps…**, then pull down to refresh |
| Not signed yet | The IPA has no profile that matches it. Sign it first |

## How it works and what it can access

- **Wi-Fi:** the helper runs Apple's own `devicectl` tool. After an install it deletes the copy of that app that Apple's tool leaves in its cache.
- **Drive:** iOS wants a small info file from another computer, so the helper serves only that. The app itself goes from the drive to iOS inside your phone.
- **Google Drive:** your iPhone downloads the app straight from Google and hands it to iOS. Neither the Mac nor Duo Installer saves a copy. The helper can only see the files you pick, not the rest of your Drive (Google's `drive.file` permission).
- **Your Google sign-in** stays on your Mac, in `~/Library/Application Support/Duo Installer Helper`, readable only by your account. Your iPhone gets a pass that ends after about an hour. To disconnect, remove your project at [myaccount.google.com/connections](https://myaccount.google.com/connections), then delete the files `google` and `google-client` from that folder.
- **The certificate** is made on your Mac during setup. It works only for `localhost` and your Mac's local name, and the key that could make more is deleted. To remove it, delete the profile in Settings › General › VPN & Device Management.
- The phone and Mac talk over an encrypted connection with a key only they have. Nothing is sent to the internet, unless you connect Google Drive. Then they talk only to Google.
- **Never share the `local` folder.** It holds your keys and your phone's ID.

This project contains no games and no links to any.

## License

MIT. See [LICENSE](LICENSE).
