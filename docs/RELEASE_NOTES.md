**RetroBitchat 1.2**: a bitchat-compatible client for iPhones on iOS 12.2 and later (AppSync on jailbroken devices, TrollStore up to iOS 17.0).

Offline Bluetooth mesh for crisis communication: public chat, encrypted private messages (Noise), photos and voice notes, catch-up of missed messages, hand-carried courier, background Bluetooth, energy modes and relay-only mode.

Recent changes: unread count per conversation and on the app icon, swipe to delete a conversation, fixed Bluetooth after iOS relaunched the app (messages were stuck on "connecting"). Encryption with the official app: handshake retries spaced out (the official refuses more than 10 per minute), handshake messages sent in one Bluetooth frame on narrow links, handshake restarted when the other side writes with a session we lost, and unacknowledged private messages, photos and voice notes re-sent after a session renewal. Voice notes at 16 kbit/s like the official app. Private photos and voice notes with no receipt are sent again after 45 s plus 1 s per KB, up to 3 times (the end of a voice note could be lost when the link closed right after). Photos and voice notes to the official app: Bluetooth frames capped at 512 bytes (iOS offers 514 on recent iPhones, above the 512-byte Bluetooth attribute limit that the official app also respects). Bluetooth: phones are found again after a link closes (scan with duplicates in the foreground, like the official app), and every link failure is now explained in the log.

Known issue: photos and voice notes sent to the official app do not arrive yet (receiving works).

Not implemented: Tor, push, LoRa, groups, live walkie-talkie. Details in the README.

Install: download the `.ipa` below, then install it with TrollStore or AppSync.
