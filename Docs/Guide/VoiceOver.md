# Use VoiceOver in Android

Start Android and unlock it. Turn on VoiceOver on the Mac. Switch Control uses the same permission. Sharing starts off and Emulatte asks for each Android instance separately.

## Allow access

1. Check the instance name and ID in the question. Choose **Allow** if you want macOS to read text and use Android controls.
2. If you previously declined, open **Emulatte > Settings…** in the library. Under **Android accessibility**, choose **Share Android Text and Controls…**.
3. Android must allow the Emulatte Guest Service accessibility service to run. Emulatte turns it on as needed. If you turn it off in Android Settings, use **Share Android Text and Controls…** on the Mac to allow it again.

While Android is unlocked, macOS can read windows that block screenshots. Opening the Android notification shade can expose private notifications even with mirroring off. Recognised passwords appear as bullets. Some revealed passwords can still be read.

## Find a field or link

You can press buttons, adjust sliders and scroll when the Android app offers those actions. VO means your VoiceOver modifier. By default, hold Control and Option together or use Caps Lock.

1. Move the VoiceOver cursor into the Android window. Press VO-U to open the rotor.
2. Use Left Arrow or Right Arrow to choose a list. Use Up Arrow or Down Arrow to find an item. You can also type part of its name.
3. Press Return to move to the item. Press VO-Space to use it. For a text field, wait for Android to focus the field before typing.

The lists depend on what the app tells VoiceOver.

- **Text Fields** finds single-line and multiline fields. Search for a label or hint. The search skips the text you entered.
- **Links** finds links, including those inside a paragraph. Pressing a link asks Android to open it. Emulatte can't send it to your Mac browser.
- **Form errors** finds fields that need attention. Search for a word in the error message.
- Use the heading and landmark rotors to find headings, named panes and groups.

**Text Fields** and **Links** skip password fields and leave webpages to VoiceOver's web navigation. Links inside editable fields don't appear in **Links**. If you can't find an item, try VO-I to open the Item Chooser.

## Read inside text

Move to a passage or text field. Press VO-Shift-Down Arrow to interact with it.
1. Press VO-Command-Left Arrow or VO-Command-Right Arrow to choose characters, words or lines when available.
2. Press VO-Command-Down Arrow to read the next one. Press VO-Command-Up Arrow to go back.

An accented letter or a combined emoji takes one character step. A line ends at a line break in the text. A long line that wraps across the window still counts as one line. VoiceOver can't tell which characters are visible or where each one sits on the screen. In a recognised password field you can read only the bullets.

## Read a table

When Android identifies a cell's headers, Emulatte gives VoiceOver the row and column names it can find and the cell's position. A cell spanning several rows or columns can include a range. Emulatte includes up to 100 characters from each header. Move to the header itself for the full text.

Emulatte skips this extra description for headers, editable fields and passwords. We haven't yet checked by ear what VoiceOver reads on a Mac. It may repeat a header or position.

## Stop sharing

Turn off both VoiceOver and Switch Control to pause sharing. To withdraw permission, return to **Android accessibility** and choose **Stop Sharing Android Text and Controls** or **Withdraw Saved Permission**, whichever appears. You can also withdraw a saved choice for a stopped local instance. Select it in **Android Runtime** first. If another program runs Android, connect to that instance first.

Turning off the service in Android Settings keeps sharing off once Emulatte detects the change. If you switch another accessibility service on or off as the session closes, Emulatte may ask for permission again.

## Restores and older versions

Before restoring a backup outside Emulatte, stop sharing in Settings. An old disk can still contain a permission you withdrew later.

If you [go back to an earlier Android version](../Instances.md), Emulatte turns off accessibility sharing. It restores your choice if the engine refuses and confirms that the disks have not changed. An automatic return from an update that never started keeps your choice. If Android gets a new identity or you switch connection modes, Emulatte won't repeat the prompt or carry over an approval. Use Settings to share again.

Older builds without the Android accessibility settings can share automatically when VoiceOver or Switch Control is on.

[Review privacy](Privacy.md) · [User guide](README.md)
