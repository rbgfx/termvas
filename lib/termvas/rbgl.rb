# frozen_string_literal: true

require "rbgl"
require "termvas"

module Termvas
  # An RBGL event that still answers the Hash methods earlier versions of Backend#poll_events exposed.
  class Event < RBGL::GUI::Event
    def initialize(attributes)
      super(attributes.fetch(:type), **attributes)
    end

    def ==(other)
      other.respond_to?(:to_h) && to_h == other.to_h
    end

    private

    def method_missing(name, *args, &block)
      return super if data.key?(name) || !data.respond_to?(name)

      data.public_send(name, *args, &block)
    end

    def respond_to_missing?(name, include_private = false)
      data.respond_to?(name) || super
    end
  end

  class Backend < RBGL::GUI::Backend
    ESCAPE_DELAY = 0.05
    # Longer than the time between two repeats of a held key, which is 0.09 seconds by default on macOS and shorter on Linux and Windows.
    RELEASE_DELAY = 0.15
    # A paste that stops for this long lost its end, which would otherwise hide all later input.
    PASTE_DELAY = 1.0
    HOME = "\e[H"
    private_constant :ESCAPE_DELAY, :RELEASE_DELAY, :PASTE_DELAY, :HOME

    attr_reader :width, :height, :protocol

    def initialize(width, height, protocol: :auto, fit: :contain, max_fps: 30, quantize: :fixed, tmux: :auto, output: $stdout, input: $stdin, alt_screen: true, inline: false, smooth: false, enlarge: false, max_columns: nil, max_rows: nil, background: [0, 0, 0], **_options)
      super(Integer(width), Integer(height), "Termvas")
      @protocol = protocol == :auto ? Detector.protocol : protocol.to_sym
      @quantize = quantize.to_sym
      tmux = ENV.key?("TMUX") if tmux == :auto
      tmux &&= %i[kitty sixel].include?(@protocol)
      raise ArgumentError, "unsupported terminal protocol: #{@protocol}; use blocks, quadrants, kitty, iterm2, or sixel" unless %i[blocks quadrants kitty iterm2 sixel].include?(@protocol)
      # The width and the height in pixels of a character, unless the terminal draws the pixels itself.
      @cell = { blocks: [1, 2], quadrants: [2, 2] }[@protocol]
      @fit = fit.to_sym
      raise ArgumentError, "fit must be :contain or :none" unless %i[contain none].include?(@fit)
      raise ArgumentError, "enlarge must be true, false, or a positive integer" unless [true, false].include?(enlarge) || (enlarge.is_a?(Integer) && enlarge.positive?)
      raise ArgumentError, "enlarge needs fit: :contain" if enlarge && @fit == :none
      @enlarge = enlarge
      limits = { max_columns: max_columns, max_rows: max_rows }.compact
      limits.each { |name, value| raise ArgumentError, "#{name} must be a positive integer" unless value.is_a?(Integer) && value.positive? }
      raise ArgumentError, "#{limits.keys.first} needs fit: :contain" if limits.any? && @fit == :none
      @max_columns = max_columns
      @max_rows = max_rows
      @max_fps = max_fps.nil? ? nil : Float(max_fps)
      raise ArgumentError, "max_fps must be positive and finite" if @max_fps && (!@max_fps.positive? || !@max_fps.finite?)
      raise ArgumentError, "background must be [red, green, blue] from 0 to 255" unless background.is_a?(Array) && background.length == 3 && background.all? { |channel| channel.is_a?(Integer) && channel.between?(0, 255) }
      @background = background.dup.freeze
      @terminal = Terminal.new(input: input, output: output, alt_screen: alt_screen, tmux: tmux, key_releases: true, mouse_pixels: @cell.nil?, pastes: RBGL::GUI::Window.method_defined?(:clipboard_text))
      @alt_screen = alt_screen
      @inline = inline
      @smooth = smooth
      # Kitty deletes an earlier image when a new one has the same identifier.
      @kitty_id = inline ? Random.rand(2..2_147_483_647) : 1
      @clear = false
      @sixel_bands = {}
      @output = output
      @input = input
      @closed = false
      @previous = nil
      @parser = InputParser.new
      @last_frame_at = nil
      @last_input_at = nil
      @pressed_at = {}
      @suspended = false
      @clipboard_text = nil
      open
    end

    def open
      @terminal.open unless @inline
      self
    end

    def present(framebuffer)
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      return if throttled?(now)

      pixels = framebuffer.respond_to?(:to_rgba_bytes) ? framebuffer.to_rgba_bytes : framebuffer
      draw(pixels, framebuffer.width, framebuffer.height, now)
    end

    def set_pixels(bytes, width = @width, height = @height)
      draw(bytes, width, height, Process.clock_gettime(Process::CLOCK_MONOTONIC))
    end

    def poll_events
      return [] unless @input.respond_to?(:read_nonblock)
      suspend_if_requested
      @terminal.query_support
      resize = if @terminal.resized?
        @previous = nil
        @clear = true
        columns, rows = @terminal.size
        { type: :resize, width: @width, height: @height, columns: columns, rows: rows }
      end
      bytes = @input.read_nonblock(4096, exception: false)
      events = release_keys(parse_input(bytes).flat_map { |event| event[:type] == :paste ? paste(event[:text]) : [event] })
      @terminal.enable_mouse_pixels if @parser.pixel_mode?
      events = map_mouse_events(events)
      events.unshift(resize) if resize
      close if events.any? { |event| event[:key] == :close }
      events.map { |event| Event.new(event) }
    rescue IOError, Errno::EIO
      []
    end

    def clipboard_available?
      true
    end

    # A terminal does not let programs read its clipboard, so this is the text that was last pasted or copied here.
    attr_reader :clipboard_text

    def clipboard_text=(text)
      @clipboard_text = String(text).dup.freeze
      # Terminals without OSC 52 ignore this, and then the text stays inside the program.
      @terminal.write("\e]52;c;#{[@clipboard_text].pack("m0")}\a") unless @inline || @closed
    end

    def should_close?
      @closed
    end

    def close
      return if @closed
      @closed = true
      return if @inline
      @terminal.write("\r\n") if @previous_size && !@alt_screen
      @terminal.close
    end

    private

    def draw(bytes, width, height, now)
      bytes = validate_rgba_buffer(bytes, width, height)
      width, height = Integer(width), Integer(height)
      suspend_if_requested
      source = bytes
      source_size = [width, height]
      target_size = @fit == :contain ? display_size(width, height) : source_size
      target_size = [target_size[0] * 2, target_size[1] + target_size[1] % 2] if @protocol == :quadrants
      if @previous_size && @previous_size != target_size
        @sixel_bands.clear
        @previous = nil
        @clear = true
      end
      # Comparing the source first saves scaling a still image again for every frame of the program.
      return if @previous && @source_size == source_size && @source == source
      return if throttled?(now)

      bytes, width, height = Scaler.area(bytes, width, height, *[source_size, target_size].transpose.map(&:min)) if @smooth && @fit == :contain
      bytes, width, height = Scaler.nearest(bytes, width, height, *target_size)
      return if @previous == bytes

      encoded = case @protocol
      when :kitty then "#{HOME}#{Encoders::Kitty.encode(bytes, width, height, id: @kitty_id)}"
      when :iterm2
        require "tessel"
        Encoders::ITerm2.encode(Tessel::PNG.encode(Tessel::Image.from_rgba(width, height, bytes)), width: width, height: height)
      when :sixel then "#{HOME}#{Encoders::Sixel.encode(bytes, width, height, quantize: @quantize, background: @background, bands: @sixel_bands)}"
      else (@protocol == :quadrants ? Encoders::Quadrants : Encoders::Blocks).encode(bytes, width, height, previous: @previous, background: @background).delete_suffix("\r\n")
      end
      encoded = place_inline(encoded, height) if @inline
      @terminal.write(@clear && !@inline ? "\e[2J#{encoded}" : encoded)
      @clear = false
      @previous = bytes.dup
      @previous_size = [width, height]
      @source = source.dup
      @source_size = source_size
      @last_frame_at = now
    end

    def throttled?(now)
      @last_frame_at && @max_fps && now - @last_frame_at < 1.0 / @max_fps
    end

    def suspend_if_requested
      return unless @terminal.suspend_if_requested
      @previous = nil
      @clear = true
      @suspended = true
    end

    # Reserving the rows first keeps the saved position valid when the image reaches the bottom of the screen.
    def place_inline(encoded, height)
      cell_height = (@cell || @terminal.cell_size).last
      rows = (height.to_f / cell_height).ceil
      reserve = "\r#{"\n" * rows}\e[#{rows}A\e7" if @previous.nil?
      "#{reserve}\e8#{encoded.delete_prefix(HOME)}\e8\e[#{rows}B"
    end

    def parse_input(bytes)
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      if @suspended
        # The shell received the releases of the keys that were down, and mouse positions are in cells again.
        @suspended = false
        interrupted = @parser.paste_pending? ? @parser.flush : []
        return interrupted + @parser.feed("\e[O\e[I\e[?1016;0$y#{bytes if bytes.is_a?(String)}")
      end
      if bytes.is_a?(String)
        @last_input_at = now
        return @parser.feed(bytes)
      end

      pause = now - @last_input_at if @last_input_at
      (@parser.escape_pending? && pause >= ESCAPE_DELAY) || (@parser.paste_pending? && pause >= PASTE_DELAY) ? @parser.flush : []
    end

    # The other RBGL backends report a paste as the key press of its shortcut, and the program then reads the clipboard.
    # `char` holds the text for programs that collect characters. One pasted character is the same as a typed one.
    def paste(text)
      return @parser.feed(text) if text.length == 1 && text.match?(/[[:print:]]/)

      @clipboard_text = text.freeze
      [{ type: :key_press, key: :v, char: @clipboard_text, modifiers: [:control] }]
    end

    # Most terminals repeat a held key but do not report its release, so a key that stops repeating counts as released.
    def release_keys(events)
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      events.each do |event|
        case event[:type]
        when :key_press then @pressed_at[event[:key]] = now
        when :key_release then @pressed_at.delete(event[:key])
        when :blur then @pressed_at.clear
        end
      end
      released = @pressed_at.select { |key, time| now - time >= RELEASE_DELAY && !@parser.held?(key) }.keys
      released.each { |key| @pressed_at.delete(key) }
      events + released.map { |key| { type: :key_release, key: key } }
    end

    def display_size(width, height)
      columns, rows = @terminal.size
      # Many shell prompts take two lines, which would scroll the top of a taller inline image away.
      rows = [rows - 2, 1].max if @inline
      # The cursor moves below an image, so an image on the last row would scroll the terminal.
      rows = [rows - 1, 1].max unless @inline || @cell
      columns = [columns, *@max_columns].min
      rows = [rows, *@max_rows].min
      if @cell
        factor = enlargement(width, height, columns, rows * 2)
        return factor > 1 ? [width * factor, height * factor] : Scaler.contain(width, height, columns, rows)
      end

      cell_width, cell_height = @terminal.cell_size
      available_height = rows * cell_height
      factor = enlargement(width, height, columns * cell_width, available_height)
      return [width * factor, height * factor] if factor > 1

      scale = [1.0, columns * cell_width.to_f / width, available_height.to_f / height].min
      [[(width * scale).floor, 1].max, [(height * scale).floor, 1].max]
    end

    # A whole number keeps the pixels of the frame square and equal in size.
    def enlargement(width, height, available_width, available_height)
      return 1 unless @enlarge

      [available_width / width, available_height / height, *(@enlarge unless @enlarge == true)].min
    end

    def map_mouse_events(events)
      return events unless @previous_size

      cell_width, cell_height = @cell || @terminal.cell_size
      events.filter_map do |event|
        next event unless event.key?(:x) && event.key?(:y)

        # The image protocols draw one pixel of the frame on one pixel of the terminal.
        column_width, row_height = event.delete(:pixels) ? [1, 1] : [cell_width, cell_height]
        x = event[:x] * column_width.to_f * @source_size[0] / @previous_size[0]
        y = event[:y] * row_height.to_f * @source_size[1] / @previous_size[1]
        inside = x >= 0 && y >= 0 && x < @source_size[0] && y < @source_size[1]
        next unless inside || event[:type] == :mouse_release

        event.merge(x: x, y: y)
      end
    end
  end
end
