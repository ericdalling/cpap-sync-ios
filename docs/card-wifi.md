# Connect to an ez Share card from the iPhone or iPad app

Use the card and app only outside active therapy. Tap **Start Sync**. The app checks the supported card’s local directory endpoint before asking you to switch networks. If it can already list the card, it uses the existing connection and does not disconnect it afterward.

If the card isn’t reachable and no credentials are stored, enter the exact Wi-Fi name (SSID) and the card password in **Card Wi-Fi Settings**. Leave the password blank for an open network. The app stores both values in this device’s Keychain; **Forget saved credentials** removes only the app’s Keychain item, not any saved networks. No credentials are uploaded or copied to diagnostics.

iOS may prompt to join the configured Wi-Fi. The app requests a temporary join and only starts reading files after the local directory responds. Keep the app in the foreground. After completion, failure, or cancellation, the app releases a temporary configuration it successfully created; iOS decides whether and when to reconnect to regular Wi-Fi. A system consent sheet may need to be answered or dismissed before Cancel can finish.

The Wi-Fi join never grants the app access to an arbitrary remote host. This production path uses the existing supported address and read-only HTTP allowlist for `192.168.4.1`. If join fails, open Settings → Wi-Fi, join the card manually, and return to **Start Sync**. If iOS shows a captive sign-in screen, choose **Without Internet** if offered. Check **Local Network** permission and that the card is powered and nearby. A directory redirect is not a successful connection. The app does not follow HTTP redirects or treat a sign-in page as a file listing. A redirect after the Wi-Fi attempt may reflect captive handling or another responder at the same local address; it does not prove which Wi-Fi network iOS joined. Never share an app export or real CPAP data when filing a connection report.

## Test connection from Card Wi-Fi Settings

Tap **Test connection** to run a read-only directory check using the entered settings without saving them, listing names in the report, or starting a sync. If the card is already accessible, the result says the entered password was not tested. If iOS needs a temporary Wi-Fi join, the check waits for the card directory before reporting success and releases only a temporary configuration the app owns. Unexpected Apple hotspot-configuration errors include the iOS Wi-Fi code without system error details or credentials. A code from the join step is separate from an HTTP status at the directory step. The selectable report names the failed stage and distinguishes join rejection, timeouts, HTTP status (including redirects, which are not followed), and invalid directory responses. iOS does not always expose a distinct Local Network denial; an unreachable result does not prove which network is joined.

## Physical TestFlight acceptance for #5

On an iPhone or iPad and a supported card, outside active therapy:

1. Confirm the signed production app includes the Hotspot Configuration entitlement.
2. From ordinary Wi-Fi, tap **Start Sync**, provide the card network details, and accept system consent. Confirm the transfer starts only when the card responds, with no internet required.
3. Reopen the app and confirm the saved settings work without retyping. Then manually join the card and confirm **Start Sync** uses that existing connection.
4. Exercise denied join and local-network permission, wrong credentials, powered-off card, captive/no-internet behavior, and cancellation. Confirm no transfer starts unless the endpoint responds. For a temporary join, confirm the device can return to ordinary Wi-Fi as iOS permits.
5. Confirm the manual fallback still works. Record only app version, device/iOS versions, and observed behavior, not any personal files, network names, or passwords.

Apple documents [temporary Wi-Fi joins](https://developer.apple.com/documentation/technotes/tn3111-ios-wifi-api-overview) and the [foreground lifetime of joinOnce](https://developer.apple.com/documentation/networkextension/nehotspotconfiguration/joinonce). A simulator cannot establish real Wi-Fi join behavior.
