# Reading guide

This is for anyone checking whether Nearside is safe before installing it or giving it to someone else. The app's own code is short enough to read in an afternoon. If you only have half an hour, read the files in the first table.

## Read these first

| File | What to check |
| --- | --- |
| [HostConnection.swift](../App/Net/HostConnection.swift) | Every request to the PC goes through here. `didReceive challenge` must compare the PC's certificate with the one saved at pairing, and refuse anything else. |
| [Pairing.swift](../App/Net/Pairing.swift) | Runs once per PC and saves that certificate. |
| [ClientIdentity.swift](../App/Net/ClientIdentity.swift) | The phone's private key. It should only ever go into the keychain, marked "this device only". |
| [HostStore.swift](../App/Net/HostStore.swift) | Everything the app saves to a file. There should be no keys or passwords in it. |
| [setup.sh](../Scripts/setup.sh) | What gets downloaded to build the app. Each download is tied to an exact version or fingerprint. |

[SecurityTests.swift](../Tests/App/SecurityTests.swift) checks the most important promises automatically on every change.

## What the app sends, and where

It talks to your PC and nothing else. There are no analytics, accounts, ads or servers of ours. To check, search the code for `http`: the only addresses built are the ones you typed or that your network announced. With a VPN on, the app also tries your PC's name as an address. Whichever address answers has to show your PC's certificate.

| To the PC | Protected by |
| --- | --- |
| Asking an unpaired PC for its name, and the first steps of pairing | Nothing. This is plain HTTP, as the PC's software requires. |
| Everything else about games and settings | HTTPS, with certificates checked in both directions |
| Controller, touch and keyboard input | Encryption with a new key for every stream |
| Picture and sound | Encryption, if the PC has it turned on. See below. |

## Known weak spots

These come from the way Sunshine-style hosts work, so they apply to every app that connects to one.

- **Pairing uses a four-digit PIN.** Someone already intercepting your network at that moment could work it out. Pair at home, not in a café.
- **Picture and sound may be unencrypted on a local network.** The app always asks for encryption, but Sunshine leaves it off by default for local connections (`lan_encryption_mode`). On a network you share with strangers, use a VPN such as Tailscale, which encrypts everything.
- **Never open the PC's streaming ports to the internet.** Use a VPN instead.
- **The connection library is written in C**, where mistakes with memory can be serious. It is [moonlight-common-c](https://github.com/moonlight-stream/moonlight-common-c), the library Moonlight itself uses, unmodified. The tests here also run it with memory checking turned on.

## What the app can do on the phone

It asks for one permission, the local network, to find your PC. It has no access to photos, contacts, location, the microphone or the camera, and doesn't request them. The full list of what it declares is in [project.yml](../project.yml), under `info`.

## The rest

| Folder | What it is |
| --- | --- |
| `App/Stream` | The stream itself: picture, sound, controllers and reconnecting |
| `App/Views` | The screens |
| `Core` | Logic with no screens or networking, such as choosing the quality |
| `Bridge` | A little C that connects Swift to the library, and the sound buffer |
| `Tests` | Tests, including a rig that streams over deliberately bad connections |
