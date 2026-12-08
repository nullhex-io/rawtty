# Honor MagicOS Background Push Checklist (Honor Magic V6)

Honor MagicOS aggressively restricts background FCM receivers after force-quit unless the app is whitelisted for manual launch and exempted from battery optimization.

## Required Settings on Honor Magic V6

1. **App Launch (MagicOS power manager):**
   - Open `Settings -> Battery -> App launch`
   - Locate `rawtty`
   - Toggle **Manage automatically** OFF -> switch to **Manage manually**
   - Enable all three toggles:
     - **Auto-launch**
     - **Secondary launch**
     - **Run in background**
2. **Battery Optimization:**
   - Open `Settings -> Apps -> Apps -> rawtty -> Battery -> Battery optimization` (or `Settings -> Apps -> Special access -> Battery optimization -> All apps -> rawtty`)
   - Select **Don't allow** (unrestricted)
3. **Notifications & Lock Screen:**
   - Open `Settings -> Notifications & status bar -> rawtty`
   - Enable **Allow notifications**, **Lock screen notifications**, **Banners**, and **Sound/Vibration**
   - Under category `rawtty Agent Alerts` (`rawtty_alerts`), ensure Importance is **Urgent / High**

## Verification (Spike B Gate 2)

1. Confirm app registers FCM token and seals handle in the Spike B debug drawer.
2. Swipe `rawtty` away from Recents (or force-stop via `adb shell am force-stop io.nullhex.rawtty` only for testing — note: Android blocks *all* broadcasts including FCM after explicit `Force Stop` until next user launch; test backgrounded / swiped-away-from-recents and locked-screen delivery!).
3. Lock the Honor Magic V6 screen and run `scripts/spike-b-send.sh` from `dex`.
4. Confirm decrypted alert appears on lock screen and tapping launches directly into `terminal_id`.
