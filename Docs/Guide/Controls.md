# Set up game controls

Open the game and wait for its picture. Choose **Game > Edit Game Controls…**. The editor shows a blank canvas. You can move the controls over the live game to line them up.

## Choose a starting layout

Click **Starting Layout…** or press Tab to reach the button and Space to open it. Use the arrow keys to choose a layout. Each row shows the keys for your keyboard. The examples below use a US keyboard.

| Layout | Controls |
| --- | --- |
| Movement and Mouse Look | Move with W, A, S and D. Press Tab to capture the pointer, move the mouse to look around and left-click to fire. Press Escape to release the pointer. |
| Direction Pad and Two Buttons | The arrow keys press four directions on the pad. Z and X press two buttons on the right. |
| Movement and Skills | W, A, S and D move a joystick. J, K and L press three skill buttons. |
| Two Tap Targets | A or Left Arrow taps the left side. D or Right Arrow taps the right side. |
| Four-Way Swipes | Each arrow key swipes from the center in that direction. |
| Tilt Steering | A and D lean left and right. The arrow keys tilt in four directions. This layout appears only when the engine supports motion. |

Click **Use Layout**. If you already have controls, click **Replace Controls** to replace them or press Return to cancel. **Edit > Undo** restores your previous controls, including unsaved edits.

The layout fits the Android picture when you choose it. Rotate or resize the game first if you plan to play that way. Use **Place in Game…** to line up the markers with your game. Tilt Steering has no markers. Click **Save** when you're ready.

## Make a key tap the screen

1. Choose **Add > Tap**.
2. Click **Add Key** and press the key you want. For a mouse button, use **Add Other > Mouse**.
3. Click **Place in Game…**. Drag the marker over the button you want to tap. Click **Done** to return to the editor.
4. Click **Save**, then click inside the game. Hold the key to keep a finger down. Release it to lift the finger.

Choose **Add > Toggle** to hold a finger down until you press the key again. For repeated taps while you hold a key, choose **Add > Turbo** and set **Taps per second** from 1 to 30. Use **Add > Joystick** to assign keys for **Up**, **Down**, **Left** and **Right**.

A warning triangle can mean that two controls use the same key. The first in the list gets it. Select a marker and press Command-Delete to remove it. Use **Edit > Undo** or **Edit > Redo** to step through changes.

## Move controls over the game

If a joystick in a saved layout would reach past the picture’s edge, Emulatte moves it inward and makes it smaller only if needed, without changing the saved layout.

To adjust an existing layout, choose **Game > Place Game Controls…**. The game keeps running while you move the markers. Your clicks and drags move the controls without touching the game.

Press Tab or Shift-Tab to select a handle. An arrow key moves it one point. Hold Shift to move it ten points. If the editing bar gets in the way, click the arrow beside **Done**.

Press Command-S to save in place. If game controls were off, they stay off. Click **Done** or press Escape to finish. Unsaved changes stay in the editor. Click inside the game before you play again.

## Line up controls

In the editor or over the game, drag a button, joystick or mouse-look area close to the row or column of another button, joystick or mouse-look area. A dashed line shows when their centers line up. Hold Option to drag freely. To turn snapping off for all games, clear **Game > Snap to Controls**. Emulatte remembers your choice.

To line up two controls exactly, select the one you want to move. Choose **Game > Align Controls > Match Row With** or **Match Column With**, then choose the other control. These commands work even with snapping off. If a joystick or mouse-look area won’t fit at that position, it stays where it is.

**Edit > Undo** reverses one drag or command. Press Command-S to keep the new positions. You can still move each control independently.

## Look around with the mouse

Choose **Add > Mouse look**. Set **Left**, **Top**, **Width** and **Height** to cover the part of the game where you drag to turn. Under **Capture pointer**, add a key. Click **Save**.

Press that key in the game to capture the pointer. Move the mouse to look around. Press Escape to get the pointer back. Adjust **Sensitivity** or **Invert vertical** in the editor if needed.

## Use a game controller

Connect a compatible controller to your Mac and click inside the game. Emulatte uses one controller at a time. If the game supports a controller, try playing before you set up any controls.

For a touch game, select a tap in the editor and choose **Add Other > Controller**. Pick a button or trigger. To steer, add a **Joystick** and set **Controller stick** to **Left** or **Right**. Save and click in the game.

When an enabled layout uses the controller, the game gets the actions you assigned. Switch game controls off to use the game's own controller support again.

If you switch windows or layouts while holding a button, trigger or D-pad direction, release it and press it again to use it in the new window or layout. You can still move the sticks.

## Shake the phone

Choose **Game > Shake** to send one shake. If the command is dimmed, finish placing controls and check **Game > Enable Game Controls**. Some versions of Emulatte don't support motion.

## Switch controls off

Choose **Game > Enable Game Controls** to clear the checkmark, or press the key above Tab during play. When Android is editing text, ordinary typing takes priority. Saving a layout with controls in the separate editor turns them back on.

[Record a macro](Macros.md) · [Move a layout](Layouts.md) · [User guide](README.md)
