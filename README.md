# HaRVest

An open-source iPhone app for WHOOP 4.0 straps. It connects over Bluetooth and keeps everything on your phone, with no account, cloud or subscription.

It shows heart rate, HRV, sleep, recovery, strain and workouts, and can name detected workouts and count steps in motion recordings.

## Install

1. Open `Harvest.xcodeproj` in Xcode and choose your signing team.
2. Set your own app ID as `HARVEST_APP_ID` in a file named `Local.xcconfig`. Git ignores it.
3. Run the app on an iPhone with iOS 17 or later, then pair your strap in the Device tab.

Recovery scores need a baseline from your own WHOOP export with at least 60 nights. With Python and NumPy installed, run `python3 prepare_recovery.py --help`. Keep the export and the profile it creates private.

## Good to know

- Workout names and step counts are experimental. Neither has been checked on a WHOOP strap yet.
- This is a hobby project, not a medical device.
- HaRVest is not affiliated with or endorsed by WHOOP. WHOOP is a trademark of its owner.

[MIT License](LICENSE) · [Third-party notices](THIRD_PARTY_NOTICES.md)
