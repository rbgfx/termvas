# Changelog

## [0.11.0] - 2026-12-30

- Print errors of the command also with `RUBYOPT=-W0`, which turns warnings off.
- Play a video from ffmpeg, or other PNG or PPM images that follow each other, with `termvas play -`.
- Keep the terminal as it is when a process that the program forked ends. It left the alternate screen and turned the cursor on.

## [0.10.0] - 2026-12-28

- Print the version with `termvas -v`, and the help with `termvas help`, as the other commands of rbgfx do.
- Play long screen recordings, with up to 500 million pixels in all frames, and show the first frame of a GIF file with `termvas view` without reading the others.
- Describe `Termvas::Backend` in the RBS signatures.
- Show the other images when `termvas view` cannot read one of them, name that file, and exit with status 1. The command stopped with "unknown image format".
- Pause `termvas play` with Space, go forward and back through the frames or the photos of a folder with the arrow keys, and quit with `q` or Escape.

## [0.9.0] - 2026-12-26

- `termvas view` shows twice the detail from left to right in terminals without an image protocol, such as Terminal and tmux. It draws with characters that split into two by two pixels, such as `▚`. Pass `--protocol blocks` for the half blocks of earlier versions, and `protocol: :quadrants` to use the new ones in the backend.
- Find JPEG files such as `IMG_1.JPG` in a folder on Linux, where an ending in capital letters was missed.
- Show the images of a folder in the order of the numbers in their names, so that `frame10.png` follows `frame9.png`.
- Name the valid values when an option has an unknown one.

## [0.8.0] - 2026-12-26

- `termvas view --grid N` shows images side by side with their names.
- `termvas view` shows large JPEG photos sooner, by reading them at the size that the terminal needs. A photo of 12 megapixels takes about 0.9 seconds in place of 5.7 with half blocks. Needs a Tessel newer than 0.5.0.
- `termvas play` reads large JPEG photos in the same way, so a slide show of them no longer waits several seconds for each.
- Encode Sixel frames faster: about 20% for photos, and more than half for images with many colors. The output is the same.
- Run the command with YJIT on Ruby 3.3 or newer. `termvas view` shows a large photo in about a third of the time.

## [0.7.0] - 2026-12-25

- Turn photos upright in `termvas view` and `play`. Photos from a phone lay on their side. JPEG files work too, also in a folder. Reading JPEG files needs Tessel 0.5 or newer.

## [0.6.0] - 2026-12-25

- Limit the size of images with `termvas view icons/ --columns 30 --rows 8`, also for `play`, and with `max_columns:` and `max_rows:` in the RBGL backend.

## [0.5.0] - 2026-12-25

- Deliver pasted text as one press of Ctrl-V instead of a key press for each character, where a line break worked like Enter and a pasted `q` could quit the program. `Window#clipboard_text` returns the text, as with the other RBGL backends, and `char` of the event holds it for programs that collect characters. This needs RBGL 1.1.0.
- Add `enlarge:` to the RBGL backend, and `--enlarge` to `termvas view` and `play`, to draw small frames larger. A game with a 160x90 framebuffer was only 160 pixels wide in Kitty, iTerm2, and Sixel output.
- Send fewer bytes for half blocks. A cell of one color is now a space with a background instead of a half block with two equal colors. Frames of two test games are 41% and 46% smaller and look the same. Programs that search the output of `Termvas::Encoders::Blocks.encode` for `▀` have to expect spaces and `▄` too.
- Copy to the clipboard of the terminal with `Window#clipboard_text=`, in terminals that accept OSC 52.
- Add `pastes:` to `Termvas::Terminal`. `Termvas::InputParser` returns text between the marks of a bracketed paste as one `:paste` event.
- Print the version with `termvas --version`, and explain an empty folder in `termvas view`, which failed with a stack trace.
- Show every image that `termvas view` receives, each below its name, and read an image from standard input with `termvas view -`. It showed only the first image.

## [0.4.0] - 2026-12-24

- Report mouse positions in pixels instead of whole cells with Kitty, iTerm2, and Sixel output, in terminals that support mode 1016. A line drawn with the mouse is smooth there.
- Reuse the unchanged parts of the previous Sixel frame. In a 640x360 side-scroller, a frame takes a third of the CPU time while the level scrolls and a fifth while only a sprite moves.
- Send less data with the image protocols. A Sixel frame defines only the colors that it uses, which saves up to 4 KB per frame. Over SSH, Kitty frames are compressed more, which made most test animations 22% to 67% smaller.
- Stop scaling a still image again each time the program passes it, and skip the work for frames that `max_fps` drops. A 60 fps `Window#run` loop that draws a moving 1280x720 framebuffer takes about half the CPU time.
- Report key releases, so that `Window#key_down?` becomes false again. The RBGL backend asks for the Kitty keyboard protocol, which Kitty, Ghostty, WezTerm, foot, iTerm2, and others implement. In other terminals, a key counts as released when it stops repeating. `Backend#poll_events` now also returns `:key_release` events with the same `key`. If your program reads `event[:key]` from `poll_events`, check that `event[:type]` is `:key_press`.
- Report `:focus` and `:blur` events in terminals that send them.
- Compare whole rows first in half-block frames, which halves the encoding time of a typical game frame.
- Play GIF and APNG files with `termvas play`, at their own speed. This needs Flipbook.
- Draw transparent pixels over black in half blocks and Sixel, which showed the hidden colors of those pixels. Pass `background:` to the RBGL backend or the encoders, or `--background` to `termvas view` and `play`, to choose another color.
- Add `button_name` to mouse press and release events, so that `Window#mouse_down?(:left)` works in a terminal.
- Reduce images smoothly in `termvas view`, which dropped thin lines and small text. Pass `smooth: true` to the RBGL backend for the same result, or call `Termvas::Scaler.area`.
- Draw half blocks in 256 colors in GNU screen and in Terminal before macOS 26, which misread 24-bit colors.
- Select half blocks inside GNU screen, where a Kitty image filled the screen with its encoded bytes.
- Add `inline: true` to the RBGL backend, and use it in `termvas view` so that an image appears below the shell text instead of over it. A tall image leaves two rows free for the shell prompt.
- Read the terminal size from standard output when standard input is redirected.
- Add `termvas --help`, and name the gems to install when `view` or `play` cannot load them.
- Select half blocks inside tmux, where images disappeared when the outer terminal was Kitty.
- Give the terminal back to the shell when the program is suspended, redraw after `fg`, and suspend `termvas play` on Ctrl-Z.
- Put back the terminal mode that was active before the backend opened. The terminal previously kept flags that broke UTF-8 input in the shell.
- Restore the terminal when a signal interrupts a frame, which previously raised `ThreadError` and left the alternate screen open.
- Add `termvas play --loop`, and stop playback on Ctrl-C.
- Pace `termvas play` by the frame interval regardless of decoding time, honor rates above 30 fps, and print one-line errors.
- Fall back to the default terminal size when standard input is a socket.
- Fit Kitty, iTerm2, and Sixel frames to the terminal area in pixels instead of drawing one pixel per cell.
- Read the cell size from the terminal when it reports one.
- Map mouse positions to framebuffer pixels when the frame is scaled, and deliver button releases outside the image.
- Deliver terminal input to `RBGL::GUI::Window#on` handlers, which ignored the plain hashes that the backend returned. `Backend#poll_events` returns `Termvas::Event` objects, which answer the methods of a Hash. Call `to_h` where a real Hash is required.
- Include the framebuffer size in resize events so that a terminal resize no longer raises in `Window#poll_events_raw`.
- Parse UTF-8 text input, Ctrl and Alt combinations, and F5-F12.
- Draw every Kitty and Sixel frame at the top left instead of at the cursor position that the previous frame left.
- Stop full-height half-block frames from scrolling the terminal, and repaint the whole frame after a terminal resize.
- Declare square pixels in Sixel output, send only chunk flags in Kitty continuation chunks, and wrap each chunk separately for tmux.
- Deliver a lone Escape key from the RBGL backend instead of holding it until the next key.
- Recover from interrupted control sequences, which previously blocked all later input including Ctrl-C.
- Report application-mode arrows, horizontal wheel steps, and extra mouse buttons correctly.
- Encode Sixel frames many times faster and stop writing passes for colors a band does not use.
- Encode half-block and Kitty frames faster, and skip runs of unchanged half-block cells with one cursor movement.
- Paint the missing half of the last row black when a half-block frame has an odd height.

## [0.3.1] - 2026-09-26

- Skip unsupported terminal control sequences instead of reporting them as key events.
- Reject non-finite terminal frame limits.

## [0.3.0] - 2026-09-25

- Expose terminal cell-size estimates for display fitting, with environment overrides.

## [0.2.0] - 2026-09-25

- Make RBGL an optional backend loaded with `termvas/rbgl`.
- Use Tessel's shared quantizer for median-cut Sixel output.

## [0.1.0] - 2026-09-23

- Initial release.
