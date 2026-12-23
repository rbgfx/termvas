# Terminal input

`Termvas::InputParser` emits `key_press` events. Characters include a `char`,
which holds one UTF-8 character. Ctrl-C emits `key: :close`. CSI and SS3 arrows,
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
extra buttons. RBGL's `Window#mouse_down?` uses these names. Terminals do not report
key release events, so Termvas emits presses only.
