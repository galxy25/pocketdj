# Stream remote (`pocketdj remote`)

Drive PocketDJ on an iPhone (or another Mac) from the `pocketdj` tool embedded in the Mac app, during a
live stream: start a warmup, switch DJ and Mix mode, skip, and change to the live set.

The tool talks straight to the other device. PocketDJ does not have to be open on the controlling Mac.

## Use

On the phone, once: PocketDJ > Settings > Remote control > Allow remote control (allow Local Network
when iOS asks). On the Mac, once: `pocketdj remote pair`, compare the six digits, tap Allow on the phone.

```
pocketdj remote status
pocketdj remote collections
pocketdj remote play "dec 30 nia" --section Alternates --dj on      # warmup
pocketdj remote dj off | dj on | mix off | mix on
pocketdj remote next | previous | pause | resume
pocketdj remote go-live "dec 30 nia" --section Set --then Alternates
```

- A name matches exactly, or as the ONE name that contains every word. Several matches: refused, nothing changes.
- `play` and `go-live` are the same action. Both keep DJ / Mix as they are unless told otherwise. The
  change is a cut, not a blend.
- Repeating the command for the set that is already on changes only the modes given, and resumes it if it was paused;
  `--restart` starts it over.
- In DJ mode a skip blends into the next song. `next` during a blend waits for it (10 s at most), then skips.
- `--then` queues a section when two songs are left. DJ mode re-orders up to 40 upcoming songs, so a
  section queued at the start would be mixed into the live set.
- `next` on the last song is refused: ending the set lets iOS suspend the app, which ends remote control.
- After a timeout, check `status` before repeating `next`: the command may have run. The tool never repeats a
  command it has sent; a connection that drops before that is tried once more.
- `status` also gives the phone's `volume` (percent) and `output` ("Headphones", "AirPlay", …; the kind only,
  never a device's name). They are READ ONLY: iOS has no supported call that sets the system volume, so the
  remote cannot turn it up. A phone wired to a mixer can come back quieter after its adapter loses power;
  the controlling Mac should alert somebody when the number drops. The phone's log has each change (`[output]`).
- Exit codes and `--json` are the tool's usual ones (docs/design/pocketdj-cli.md).

## Reach

Bonjour `_pdjremote._tcp`, also over peer-to-peer Wi-Fi. If venue Wi-Fi hides devices from each other,
use the phone's hotspot, or `--host ADDRESS` (port 47353; a Tailscale address works). Settings ▸ Remote
control shows the address. A pairing made with `--host` remembers it; pass `--host` again after a network change.

iOS keeps the app running while music plays. A remote pause holds a silent keep-alive (at most an hour)
so a resume can arrive. If the set ends, or the app is quit, open PocketDJ on the phone. If the
controlling Mac goes away, the music carries on.

## Security

Off by default. What a paired remote can do is the switch in `RemoteCommandExecutor`: playback only.

- **Pairing** (X25519): the client commits to its key and nonce, the server sends its own, the client
  reveals. Both sides derive six digits from the whole exchange; the owner compares them and taps Allow.
  The commitment stops either end, or somebody in the middle, from searching for a matching number.
  Pairing is accepted only while the owner has the pairing window open on that screen (3 minutes), one
  at a time, one per window.
- **Commands**: fresh X25519 keys per connection, mixed with the pairing key (HKDF-SHA256), then
  ChaCha20-Poly1305 with counter nonces and a key per direction. The server proves the pairing key
  first; a command that does not open is never run. A recorded session cannot be replayed.
- **Storage**: device: one Keychain item, this device only, after first unlock. Tool: `remotes.json`,
  mode 0600, in its group container.
- **Visible on the network**: the device's Bonjour name and a random id. Nothing about the owner.
- **Not covered**: someone on the network can block the connection, and somebody with access to the
  controlling Mac's user account can use its pairing. Remove a remote on the phone to end its access.

## Code

`apple/PocketDJCLI/Core/Remote/` (wire, crypto, link, client), `Core/Commands/StreamRemoteCommand.swift`
(grammar), `Tool/RemoteRunner.swift`; app side `apple/PocketDJ/Services/Remote/` and
`Views/RemoteControlSettingsView.swift`. Tests: `apple/Tests/Unit/RemoteControlTests.swift`.
