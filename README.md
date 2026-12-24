# HaRVest

An open-source iPhone app compatible with the 4.0 strap. It connects over Bluetooth and keeps everything on your phone, with no account, cloud or subscription.

It shows heart rate, HRV, sleep, breathing rate, skin temperature changes, recovery, strain, calories, workouts and strap battery history, and can name detected workouts and count steps in motion recordings.

Motion records by itself while you move and during workouts, and rests when you are still.

## Install

1. Open `Harvest.xcodeproj` in Xcode and choose your signing team.
2. Set your own app ID as `HARVEST_APP_ID` in a file named `Local.xcconfig`, next to `Harvest.xcodeproj`. Git ignores it.
3. Run the app on an iPhone with iOS 17 or later, then pair your strap in the Device tab.

Recovery scores need a baseline from at least 60 nights of your own exported history. With Python and NumPy installed, run `python3 scripts/prepare_recovery.py --help`. Keep the export and the profile it creates private.

## Good to know

- HRV, breathing rate, skin temperature, calories, workout names, step counts and automatic motion are experimental. None has been checked on a 4.0 strap yet, and battery use is unknown.
- Skin temperature needs "Continue past the first batch" turned on in the Device tab. The strap may then clear its own copy of records once your phone has saved them.
- Before using another strap app, choose Device > Disconnect strap so motion is turned off first.
- This is a hobby project, not a medical device.

[MIT License](LICENSE) · [Third-party notices](THIRD_PARTY_NOTICES.md)
