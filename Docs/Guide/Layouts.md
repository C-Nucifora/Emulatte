# Save or move a game layout

In the game window choose **Game > Edit Game Controls…**. The same Android app shares its layout across instances. A layout can contain up to 256 controls. Each control can have up to 256 inputs.

- **Save** keeps your edits for this app. **Revert** drops unsaved changes.
- **Export…** writes the current layout to a JSON file. Choose a backup folder outside Controls, Drafts and Recovered Settings. Emulatte reserves some filenames in those folders for layouts and recovery copies.
- **Import…** opens a JSON layout in the editor. Check the positions and keys. Click **Save** to keep it or **Undo** to go back. A layout file can be up to 1 MiB.

## Recover unsaved edits

If Android stops before you save, reopen the editor. Emulatte restores your draft. If two windows closed with different edits, choose **Recovered Drafts** at the bottom of the editor and select a copy by date. The newest copy appears first. Check the layout, then choose **Save** to keep it or **Undo** to return to your previous edits.

**Discard** in the close dialog drops the current edits. Other copies stay in [Recovered Settings](RecoveredSettings.md). Export any layout you want to keep to a folder outside Emulatte.

If Emulatte saved your layout but couldn't remove the old draft, make sure the folder is available and click **Save** again. If you haven't made further edits, this only retries removing the draft. If a recovery copy changes while the editor is open, reopen the editor for a fresh list.

If you save over a layout larger than 1 MiB, Emulatte moves the original to Recovered Settings. If the editor can't check a file's version because it is nested too deeply, it leaves the file alone. Use **Export…** to save your edits elsewhere.

[Edit game controls](Controls.md) · [User guide](README.md)
