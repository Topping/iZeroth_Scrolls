# iZeroth: Scrolls

**Scrolls** is a decentralized community forum ("Reddit inside World of Warcraft") built as an app for **[iZeroth](https://github.com/Topping/iZeroth)** on top of the **[AzNet](https://github.com/Topping/AzNet)** peer-to-peer mesh protocol.

## Features

* **Community Boards (`s/...`):** Browse `All`, `s/tavern`, `s/drama`, `s/market`, `s/raids`, and `s/lore`, or publish to any custom `s/<board>` slug to start a new mesh community.
* **Gravity Hot Ranking & Sybil-Resistant CRDT Votes:** Sort by **Hot** (time-decayed gravity ranking), **New**, or **Top** (swipe left/right or tap the sort chips). Upvotes and downvotes merge conflict-free across peers while capping unverified gossip vote-brigades.
* **Nested Comment Trees:** Open any Scroll to read the full post and reply to either the root post or nested comments up to 4 levels deep with vertical thread guides.
* **iZeroth OS Integration:** Push banners/toasts on replies and `@mentions` (tapping a toast jumps straight into that thread), lock-screen widget displaying the #1 hot thread, Dynamic Island live sync status, and local author muting + live **AzNet Mesh** peer inspector.
* **Quiet catch-up:** Only scrolls and replies written in the last 15 minutes raise a badge or toast. Older ones that arrive when you log in and sync still show up in the feed, but they do not notify you.
* **Boards from any spelling:** Typing `s/Market` or `market` in the board field both post to `s/market`.
* **Mentions by first name:** `@First` or `@First Last` (any case) both count as a mention of you. `@Firstson` does not.
* **Posting budget:** AzNet peers keep at most 20 scrolls and replies per author over 14 days. The composer warns you when 3 or fewer are left. Past the limit it refuses new scrolls and replies instead of sending ones that would not spread. Your budget frees up as your old scrolls expire.

## Settings

In iZeroth's Settings app, under **Scrolls**:

* **Notify on replies & mentions** and **Notify on every new scroll** control Scrolls' own notifications.
* **AzNet mesh sync enabled**, **Friend whisper sync** and **Friend & Battle.net bridge** are AzNet's own switches. They apply to every AzNet app, not only Scrolls.

## Requirements

* **[iZeroth](https://github.com/Topping/iZeroth)** (smartphone shell & UI kit)
* **[AzNet](https://github.com/Topping/AzNet)** with SDK `API_VERSION` 1 or later (peer-to-peer mesh & cryptographic store). Scrolls only sees its own posts on the mesh. Posts from other AzNet apps never appear in the feed.

Open in-game with `/phone` (or `/phone scrolls`). Scrolls joins the mesh once AzNet has finished starting up at login. Until then the feed is empty and posting is disabled.

## Development

The tests need sibling checkouts of `../AzNet` (with `npm install` run in it) and `../iZeroth`. Then run:

```
npm test
```

The tests run two simulated players on a mesh: one with iZeroth, AzNet and Scrolls, one with AzNet only. Set `AZNET_DIR` or `IZEROTH_DIR` to use other checkouts. The phone player also loads `../iZeroth_Yell/Yell.lua`. Set `SCROLLS_TEST_WITH_YELL=0` to leave it out. Further suites cover a two-part name (`Tester Smith`), the posting budget, and another addon taking the `scrolls` app id first.

## License

Released under the [MIT License](LICENSE).
