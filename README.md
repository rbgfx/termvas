<h1 align="center">Termvas</h1>

<p align="center">A terminal display backend for Ruby graphics.</p>

<p align="center">
  <a href="https://rubygems.org/gems/termvas"><img src="https://badge.fury.io/rb/termvas.svg" alt="Gem Version"></a>
  <a href="https://rubygems.org/gems/termvas"><img src="https://img.shields.io/gem/dt/termvas?label=downloads" alt="Downloads"></a>
  <a href="https://www.ruby-lang.org/"><img src="https://img.shields.io/badge/ruby-%3E%3D3.1-CC342D?logo=ruby&amp;logoColor=white" alt="Ruby Version"></a>
  <a href="LICENSE.txt"><img src="https://img.shields.io/badge/license-MIT-750014.svg" alt="License"></a>
</p>

[Features](#features) · [Installation](#installation) · [Quick Start](#quick-start) · [Terminal Notes](#terminal-notes)

***

Termvas presents RGBA frames in terminals through half blocks, Kitty, iTerm2, or Sixel output. It also parses keyboard and mouse input for interactive applications.

## Features

- Automatic protocol detection with a manual override.
- Half-block and quadrant output that works in ordinary ANSI terminals.
- Kitty, iTerm2, and Sixel image protocols.
- Commands that view images and play GIF, APNG, and frame sequences.
- Split-safe CSI, keyboard, wheel, and SGR mouse input parsing.
- Key releases, reported by the terminal or detected when a key stops repeating.
- Fast nearest-neighbor or smooth area-average fitting for frames larger than the terminal.
- Small frames enlarged by a whole number, for pixel art and games.
- Terminal state restored on exit, on signals, and while the program is suspended.

## Installation

Add Termvas to your Gemfile:

~~~ruby
gem "termvas"

# For Termvas::Backend and the `termvas view` / `play` commands:
gem "rbgl"
gem "tessel", ">= 0.3.0"
~~~

Then run:

~~~sh
bundle install
~~~

Or install the released gem:

~~~sh
gem install termvas
~~~

### Requirements

- Ruby 3.1 or newer.
- Half-block and quadrant output works in ANSI terminals; Kitty, iTerm2, and Sixel output require matching terminal support.
- `require "termvas"` and `termvas doctor` need no extra gems. The RBGL backend needs `rbgl`; `view` / `play`, iTerm2 output, and median-cut Sixel quantization also need `tessel`. GIF and APNG playback needs `flipbook`.

## Quick Start

Inspect the current terminal and display an image:

~~~sh
termvas doctor
termvas view image.png
termvas view before.png after.png
termvas view icons/ --columns 30 --rows 8
termvas view photos/ --grid 4
curl -s https://example.com/image.png | termvas view -
termvas play frames/ --fps 10
termvas play frames/ --loop
termvas play animation.gif
ffmpeg -loglevel error -i video.mp4 -vf fps=12,scale=160:-2 -f image2pipe -c:v ppm - | termvas play - --fps 12
~~~

Press Space to pause playback and to go on. The right and left arrow keys pause and show the next or the previous frame, or photo of a folder. <code>q</code>, Escape, or Ctrl-C stops playback, and Ctrl-Z suspends it.

<code>play -</code> shows PNG or PPM images that follow each other in the standard input, as [ffmpeg](https://ffmpeg.org/) writes the frames of a video. It leaves frames out when the terminal is too slow, so the video keeps its speed.

GIF and APNG files play at their own speed unless you pass <code>--fps</code>.
JPEG files need Tessel 0.5 or newer.
Flipbook 0.4.1 and older read only GIF files and do not report their speed, so
those play at 10 frames per second.

Use the backend from Ruby:

~~~ruby
require "termvas/rbgl"

rgba_bytes = Array.new(180) { |y| Array.new(320) { |x| [x * 255 / 319, y * 255 / 179, 128, 255] } }.flatten.pack("C*")
backend = Termvas::Backend.new(320, 180, inline: true)
backend.set_pixels(rgba_bytes, 320, 180)
backend.close
~~~

<code>inline: true</code> prints the frame below the text that is already in the
terminal, as <code>termvas view</code> does. Without it, the backend switches to
the alternate screen, reads the keyboard and mouse, and restores the terminal
when it closes. Use that mode for an interactive program:

~~~ruby
backend = Termvas::Backend.new(320, 180)
window = RBGL::GUI::Window.new(width: 320, height: 180, backend: backend)
window.on(:key_press) { |event| window.stop if event.key == :q }
window.run { |context, delta_time| draw(context) }
~~~

The backend expects top-down RGBA8 bytes. Set
<code>TERMVAS_PROTOCOL</code> to force a protocol.
For Sixel output, pass <code>quantize: :median_cut</code> to the backend to use
Tessel's shared quantizer; the default uses the fixed palette.

The encoders, protocol detection, input parser, and terminal sizing utilities
load with <code>require "termvas"</code> alone. The optional RBGL backend is
available from <code>require "termvas/rbgl"</code>.

<code>Termvas::Terminal#size</code> returns <code>[columns, rows]</code>.
<code>#cell_size</code> returns the cell dimensions in pixels as
<code>[width, height]</code>. It uses the window size that the terminal reports
to the operating system and falls back to 8 × 16. Set
<code>TERMVAS_CELL_WIDTH</code> and <code>TERMVAS_CELL_HEIGHT</code> to override
it.

### Keyboard and mouse

This program draws its own pixels and moves a bar while an arrow key is down:

~~~ruby
require "termvas/rbgl"

window = RBGL::GUI::Window.new(width: 160, height: 90, backend: Termvas::Backend.new(160, 90))
background, bar = [15, 23, 42, 255].pack("C4"), [245, 158, 11, 255].pack("C4")
x = 70
loop do
  events = window.poll_events_raw
  break if window.should_close? || events.any? { |event| event[:type] == :key_press && event[:key] == :q }

  x -= 2 if window.key_down?(:left)
  x += 2 if window.key_down?(:right)
  x = x.clamp(0, 140)
  window.set_pixels((background * x + bar * 20 + background * (140 - x)) * 90)
  sleep 1 / 60.0
end
window.close
~~~

<code>key_down?</code>, <code>mouse_down?</code>, and
<code>mouse_position</code> need an RBGL newer than 1.0.2. Ctrl-C closes the
window. The space bar is <code>:" "</code>, and letters keep their case, such as
<code>:a</code> and <code>:A</code>. The other RBGL backends name the space bar
<code>:space</code>, so a program that runs in both checks both names:

~~~ruby
jump = window.key_down?(:space) || window.key_down?(:" ")
~~~

Terminals with the
[Kitty keyboard protocol](https://sw.kovidgoyal.net/kitty/keyboard-protocol/),
such as Kitty, Ghostty, foot, and iTerm2, report when a key is released. Termvas
turns the protocol on while the backend is open. In WezTerm, first set
<code>enable_kitty_keyboard = true</code> in its configuration.

Other terminals only repeat the last key that is down. There, Termvas releases a
key 0.15 seconds after its last repeat. Movement therefore pauses between the
first press and the first repeat, and holding two keys at once does not work. For
a game that has to work everywhere, also accept the mouse.

With half blocks, the mouse position moves in steps of a character cell. With
Kitty, iTerm2, and Sixel output, Termvas asks the terminal for positions in
pixels (mode 1016) and uses cells when the terminal does not have them.

### Paste and copy

Text that the user pastes arrives as one press of Ctrl-V, as in a window of the
other RBGL backends, and not as a key press for each character. Pasting several
lines or the letter <code>q</code> therefore does not press Enter or quit the program. Read
the text with <code>clipboard_text</code>:

~~~ruby
window.on(:key_press) do |event|
  note << window.clipboard_text if event[:key] == :v && event[:modifiers]&.include?(:control)
end
~~~

A terminal does not let programs read its clipboard, so
<code>clipboard_text</code> is the text that was last pasted or copied in the
program. <code>window.clipboard_text = "text"</code> also copies to the clipboard
of the terminal when it accepts OSC 52. Text fields of
[Twiddle](https://github.com/rbgfx/twiddle) use both without further code. This
needs RBGL 1.1.0 or newer.

## Terminal notes

<code>fit: :contain</code> is the default and reduces oversized frames to the
terminal area: one column by half a row per pixel for half blocks, and
<code>#cell_size</code> pixels per cell for the image protocols. Mouse events
always use the coordinates of the original frame. Use <code>fit: :none</code> to keep the source size.

Smaller frames keep their size, so a game with a framebuffer of 160 × 90 pixels is
tiny in Kitty, iTerm2, and Sixel output. Pass <code>enlarge: true</code> to draw
each pixel as the largest square that fits into the terminal:

~~~ruby
backend = Termvas::Backend.new(160, 90, enlarge: true)
~~~

A frame that covers a large window takes longer to encode, above all with Sixel.
Pass a number, such as <code>enlarge: 4</code>, to limit the size of the squares. On
the command line, use <code>termvas view icon.png --enlarge</code>.

<code>max_columns:</code> and <code>max_rows:</code> keep a frame smaller than the
terminal. The commands take them as <code>--columns</code> and <code>--rows</code>,
which suits a folder with many images.

The backend reduces frames with nearest-neighbor sampling, which is fast enough
for animation but drops thin lines and small text. For a photo or a screenshot,
pass <code>smooth: true</code> to average the source pixels instead, as
<code>termvas view</code> does:

~~~ruby
image = Tessel.read("screenshot.png")
backend = Termvas::Backend.new(image.width, image.height, inline: true, smooth: true)
backend.set_pixels(image.bytes, image.width, image.height)
backend.close
~~~

<code>Termvas::Scaler.area(bytes, width, height, target_width, target_height)</code>
does the same without a backend. It returns the reduced bytes, width, and height.

Inside tmux, automatic detection selects half blocks, because tmux drops image
sequences by default. To use Kitty or Sixel output there, set
<code>allow-passthrough on</code> in tmux and select the protocol explicitly.
Termvas then wraps its output in DCS passthrough.

Kitty and iTerm2 draw transparent pixels over the color of the terminal. Half
blocks and Sixel have no transparency, so Termvas draws them over black. On a
light terminal, choose another color with <code>background:</code>:

~~~ruby
backend = Termvas::Backend.new(64, 64, protocol: :blocks, inline: true, background: [255, 255, 255])
~~~

On the command line, use <code>termvas view icon.png --background "#ffffff"</code>.

Automatic detection also selects half blocks inside GNU screen. There, and in
Terminal before macOS 26, Termvas draws half blocks with the 256-color palette
because those programs misread 24-bit colors.

In a terminal without an image protocol, <code>termvas view</code> draws with
quadrants, characters such as <code>▚</code> that split into two by two pixels.
They show twice the detail of half blocks from left to right. Encoding them takes
about one and a half times as long, so <code>termvas play</code> and the backend
use half blocks unless you select <code>protocol: :quadrants</code>. If your font
draws them with gaps, use <code>--protocol blocks</code>.

## SSH

Remote environment variables may not identify the local terminal. Select a
protocol supported by that terminal explicitly, and lower the frame rate on
slow links:

~~~sh
termvas play frames/*.png --protocol blocks --fps 5
~~~

For the Ruby backend, set <code>protocol: :blocks</code> and a lower
<code>max_fps</code> value.

Half blocks send only the cells that changed, so they need the least data when
little moves. When the whole picture changes, Sixel can need less, because it
uses fewer colors. Kitty frames are compressed more when
<code>SSH_CONNECTION</code> is set.

## Development

~~~sh
bundle install
bundle exec rake verify
~~~

See [docs/keys.md](docs/keys.md) for the input event mapping.

## Contributing

Bug reports and pull requests are welcome at [rbgfx/termvas](https://github.com/rbgfx/termvas).

## License

[MIT](LICENSE.txt)
