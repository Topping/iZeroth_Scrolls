# iZeroth: Scrolls

**Scrolls** is a decentralized community forum ("Reddit inside World of Warcraft") built as an app for **[iZeroth](https://github.com/Topping/iZeroth)** on top of the **[AzNet](https://github.com/Topping/AzNet)** peer-to-peer mesh protocol.

## Features

* **Community Boards (`s/...`):** Browse `All`, `s/tavern`, `s/drama`, `s/market`, `s/raids`, and `s/lore`, or publish to any custom `s/<board>` slug to start a new mesh community.
* **Gravity Hot Ranking & Sybil-Resistant CRDT Votes:** Sort by **Hot** (time-decayed gravity ranking), **New**, or **Top** (swipe left/right or tap the sort chips). Upvotes and downvotes merge conflict-free across peers while capping unverified gossip vote-brigades.
* **Nested Comment Trees:** Open any Scroll to read the full post and reply to either the root post or nested comments up to 4 levels deep with vertical thread guides.
* **iZeroth OS Integration:** Push banners/toasts on replies and `@mentions` (tapping a toast jumps straight into that thread), lock-screen widget displaying the #1 hot thread, Dynamic Island live sync status, and local author muting + live **AzNet Mesh** peer inspector.

## Requirements

* **[iZeroth](https://github.com/Topping/iZeroth)** (smartphone shell & UI kit)
* **[AzNet](https://github.com/Topping/AzNet)** (peer-to-peer mesh & cryptographic store)

Open in-game with `/phone` (or `/phone scrolls`).

## License

Released under the [MIT License](LICENSE).
