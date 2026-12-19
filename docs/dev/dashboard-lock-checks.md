# The dashboard's Face ID lock: what only a Mac and an iPhone can show

The dashboard token is kept in one Keychain item that iOS opens only after Face ID or the passcode, only on this
phone, and only for the server it was issued for (`ios/App/Sources/ProtectedKeychain.swift`,
`OwnerAuthentication.swift`, `UI/DashboardTokens.swift`). The rules are tested on Linux. How iOS itself behaves is not:
these are the checks for it.

## 1. On the Mac

Run this in your Mac's checkout of the repo: the folder that holds `ios/scripts/mac-check.sh`. To find it:

```sh
find ~ -maxdepth 6 -path '*ios/scripts/mac-check.sh' 2>/dev/null
```

It prints the script's path: `cd` into the part before `/ios/scripts/mac-check.sh`, in double quotes if the path holds a
space. If it prints nothing, allow Terminal's access prompt or raise the 6. If you refused that prompt earlier, macOS
won't ask again: allow Terminal under System Settings > Privacy & Security > Files and Folders. If it prints more than one
path, use the one you update the phone from. Then, one line at a time:

```sh
git switch main
git pull --ff-only
ios/scripts/mac-check.sh --sim-run --sim-test
pbcopy < "ios/mac-results/$(git rev-parse --short=12 HEAD)/summary.md"
```

Then paste the summary into the chat. It is redacted, but read it first. It installs nothing on the iPhone.

Expected: no failed step. Two tests matter most:

- `testDeletingAServiceLeavesTheOthers`: deleting the dashboard token leaves the ring key and the server's credentials
  alone. If it fails, send the summary and install nothing.
- `testAnItemOfTheOwnerIsNotReadWithoutAsking`: if it is listed as skipped, the simulator keeps no item that needs a
  passcode, or handed one over without asking. Either way it is no proof, and check 2 on the iPhone decides. If it fails,
  send the summary and install nothing.

## 2. On the iPhone

**Not yet:** these need an install, which waits for its own go-ahead. The iPhone must have a passcode and Face ID.

Get a code on the server with `cli ring grant-dashboard` (setup.md 7.6) for checks 1 and 6.

| # | do | expected | it is a problem when |
|---|---|---|---|
| 1 | Today > **Get access**, type the code, **Continue** | Today shows a lock and **Unlock with Face ID**. Neither Face ID nor the passcode was asked for between **Continue** and that | iOS asks while the token is being saved |
| 2 | Tap **Unlock with Face ID** | The first time, iOS asks to allow Face ID, with "Checks that it is you before your dashboard is shown." Then Face ID once, and Today loads | Face ID is asked for twice, or Today stays locked after Face ID passed |
| 3 | Close the app in the app switcher and open it. Cancel the Face ID question, go to **Ring**, wait, then go back to Today | The app opens on Today, and Face ID asks once. Nothing asks on Ring. Back on Today, Face ID asks once more. Never "Dashboard access is not set up" | iOS asks on Ring, asks twice in a row on Today, or the token is not found |
| 4 | At the Face ID question, cancel | Today stays locked, shows no value and does not ask again until you leave the tab or the app; Sleep, Trends and Ring still work | any health value shows, or iOS asks again at once |
| 5 | Cover the camera until iOS offers the passcode, and type it | Today loads | the passcode is not offered |
| 6 | On the server, run `cli ring revoke-device <phone>-dash` (keep the `-dash`: without it the phone's uploads stop), then print a new code. On Today, unlock and pull down, tap **Get access** and type the code. Then **Continue**, and lock the phone with the side button at once. Wait a minute, unlock, open the app | One of three. (a) The locked Today, and Face ID opens it. (b) "Access could not be saved on this iPhone. Run the command again for a new code.", and a new code then works. (c) "No usable answer from your server. The code may be used up: if it is refused now, run the command again.", and the same code or a new one then works | any other text, or a locked Today that does not open |
| 7 | With Today unlocked, open the app switcher, then pull down the notification centre over the app | The app's card shows the tabs and the sync line, and no health value | any value, chart or the typed code shows |
| 8 | With Xcode not attached (under its debugger iOS does not suspend the app), open the app from its Home Screen icon and unlock Today. Go to the Home Screen and leave the app in the background for over 5 minutes. Open it from its icon again and watch the screen as it comes up | Today comes up without its page, then locked, and Face ID asks once. After Face ID, Today loads | any health value or the typed code shows before the lock, even for a frame |
| 9 | As check 8, but come back after about one minute | Today comes up with its page and loads again. Face ID does not ask | Face ID asks. Then open **Ring** and send the sync log from its ⋯ menu (setup.md 7.7): its newest `clocks:` line says `no monotonic clock` if the app could not read that clock. `no boot id` is normal |

Check 6 is a matter of timing. iOS still lets the app save for about 10 seconds after the phone is locked, and it may stop
the app before the answer comes, so (b) may never appear. Not seeing (b) proves nothing: note which one you saw, and do
not repeat the check to get it.

Do not turn the passcode off to test that case: iOS then also removes the cards in Wallet and other items.
