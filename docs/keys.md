# Terminal input

`Termvas::InputParser` emits `key_press` events. Characters include a `char`,
which holds one UTF-8 character. The `key` of a character is that character, so
the space bar is `:" "`, while the other RBGL backends report `:space`. Ctrl-C
emits `key: :close`. CSI and SS3 arrows,
Home/End, Insert, Delete, Page Up/Down, F1-F12, and SGR mouse events are
supported.

CSI modifier parameters and SGR mouse modifier bits become `:shift`, `:alt`,
and `:control`. Ctrl with a letter emits that letter with `:control`, except for
the letters that terminals send as Backspace, Tab, and Enter (H, I, J, and M).
Alt with a character emits that character with `:alt`.

Raw input also delivers Ctrl-Z as a key instead of suspending the program. To
suspend, call `Process.kill(:TSTP, Process.pid)`. The backend gives the terminal
back to the shell and draws the whole frame again after `fg`.

A terminal sends the same byte for the Escape key and for the start of a
sequence. The parser holds a trailing Escape until more input arrives. The RBGL
backend releases it after 50 ms; code that uses the parser directly calls
`flush` when `escape_pending?` is true.

SGR wheel events become `scroll` events with `dx` and `dy`; the parser reports
one logical wheel step per terminal event. Mouse buttons are 0 (left), 1
(middle), 2 (right), and 8 or higher for extra buttons. Press and release events
also have a `button_name` of `:left`, `:middle`, or `:right`, which is `nil` for
extra buttons. RBGL's `Window#mouse_down?` uses these names.

With an image protocol, the RBGL backend turns on mouse positions in pixels (mode
1016) when the terminal reports that it has them. `InputParser` marks events in
that mode with `pixels: true`, because their `x` and `y` are pixels and not cells.
The backend maps both to the framebuffer and removes the mark.

`key_release` events have the `key` of the press that they end, and no `char`.
`InputParser` emits them only for terminals that report releases through the
Kitty keyboard protocol, which `Termvas::Terminal.new(key_releases: true)` asks
for. The RBGL backend does so, and in other terminals it emits `key_release` when
a key has not repeated for 0.15 seconds. A key that repeats emits `key_press`
again in every terminal.

The protocol describes keys in another way, but `InputParser` emits the same
`key` and `char` for them. It ignores keys that other terminals do not send, such
as Shift alone. Ctrl-H, Ctrl-I, Ctrl-J, and Ctrl-M become `:h`, `:i`, `:j`, and
`:m` with `:control`, because the protocol distinguishes them from Backspace, Tab,
and Enter.

`InputParser` emits text between the marks of a bracketed paste as one
`{ type: :paste, text: "..." }` event with `\n` line ends. Pasted control
characters are text, so Ctrl-C and Enter in a paste do nothing.
`Termvas::Terminal.new(pastes: true)` asks the terminal for the marks. `flush`
ends a paste whose end mark is missing, and `paste_pending?` tells whether the
parser waits for it.

The RBGL backend turns the event into what the other RBGL backends report: the
key press of the paste shortcut, `:v` with `:control`, after which the program
reads `Window#clipboard_text`. `char` holds the whole text. One pasted character
is a normal key press. The backend asks for the marks when RBGL is 1.1.0 or newer.

`focus` and `blur` events report that the terminal window gained or lost the
keyboard. After `blur`, all keys count as released.
