# People in a message

Status: Implemented — PR to follow
Related: `docs/specs/reply-recipients.md`, `docs/specs/message-advanced.md`

## What and why

Reading an email, the user wants to see who exactly wrote and to whom
(a display name is the sender's to choose and says nothing about the
address), copy an address, write to that person, find their other mail
or block them, without leaving the thread for the More menu. And the
app should answer an emptied list with a tap of its own.

**Out of scope:** contacts (no Contacts permission), adding a person to
a list, and anything sent to a server: every action here is local or
the app's existing search, block and compose.

## Behaviour

- R1. In an open message of a thread, the sender's name is a menu. Its
  title is the sender's address; its items are Copy address, New
  message and Search mail from them, then Block sender when the address
  can be blocked (R5). The user's own message ("Me") has Copy address
  and New message only.
- R2. Copy address puts the address on the clipboard, taps lightly and
  says "Address copied". New message opens the composer addressed to
  them; nothing is sent.
- R3. The "to" line of an open message is a menu of everyone the
  message went to, To before Cc, each address once whatever its case
  (`ThreadDetail.people`). Each person is a submenu titled by their name
  where the thread knows it and their address, with Copy address and New
  message.
- R4. Search mail from them closes the thread and opens the search with
  its From filter on that person and no words (`AppModel.searchMail`),
  over the list the thread was opened from; the Bundles cover or page
  closes first. A sender with no name is searched by the address.
- R5. Block sender is the app's own block (`AppModel.block`): this
  thread goes to Spam with an Undo, and the thread closes, as Block in
  the More menu does. It is not offered for an empty address, one
  already blocked, one of the user's own, or while the folder on screen
  is Spam (`AppModel.blockable`).
- R6. When an action takes the last row out of a list (Mark done,
  delete, spam, a move) and no page is left to load and no parcel card
  stands in it, the phone gives a success tap just after the action's
  own (`AppModel.clearsList`). Opening a list that is already empty
  does nothing.
- R7. A list row's long-press (right-click on the Mac) menu has Copy
  sender's address: the thread's newest sender.
- R8. A bare email address in an HTML body becomes a `mailto:` link
  (`MailDocument.linkifyScript`), which opens the composer as any
  `mailto:` link in mail does. An address inside a URL stays the URL's;
  text already in a link is left alone. Plain-text bodies already did
  this through the data detector.

## Where it lives

| Layer | What goes here |
| --- | --- |
| Core, bridge | nothing |
| Shared shell (`ios-app/HeyPigeon`) | `MessageHeaderLine` (the two menus, `PersonMenu`, `PersonAction`), `ThreadView.act`, `AppModel.copyAddress` · `searchMail` · `blockable` · `clearsList`, `RowMenu`, `MailDocument.linkifyScript`, `ThreadDetail.people` |
| iPhone / iPad only | the success tap (`Haptics`: none on the Mac) |
| Mac only (`macos-app/HeyPigeonMac`) | `MainWindow` closes the Bundles page when a search starts |

Syncs between devices: a block does, as before (`block.senders`).
Leaves the device: nothing new.

## Platform matrix

| | iPhone | iPad | Mac |
| --- | --- | --- | --- |
| Surface | sender name, "to" line, row menu | same | same, menus from a click |
| Entry points | tap; long-press a row | tap, pointer; long-press | click; right-click a row |
| Settings | none | none | none |
| Status | Implemented | Implemented | Implemented |

## Platform differences

- R6's tap is the phone's: the Mac has no haptic for it (`Haptics`).
