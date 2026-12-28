# frozen_string_literal: true

require "io/console"
require "zlib"

require_relative "termvas/version"

module Termvas
  class Error < StandardError; end

  module Scaler
    WEIGHT_BITS = 16
    private_constant :WEIGHT_BITS

    module_function

    def contain(width, height, columns, rows)
      raise ArgumentError, "dimensions must be positive" unless [width, height, columns, rows].all?(&:positive?)
      scale = [1.0, columns.to_f / width, (rows * 2).to_f / height].min
      [[(width * scale).floor, 1].max, [[((height * scale).floor / 2) * 2, 2].max, rows * 2].min]
    end

    def nearest(bytes, width, height, target_width, target_height)
      bytes, width, height, target_width, target_height = validate(bytes, width, height, target_width, target_height)
      return [bytes, width, height] if width == target_width && height == target_height
      stride = width * 4
      columns = Array.new(target_width) { |x| x * width / target_width }
      output = String.new(capacity: target_width * target_height * 4, encoding: Encoding::BINARY)
      row = source_y = nil
      target_height.times do |y|
        if source_y != y * height / target_height
          source_y = y * height / target_height
          row = bytes.byteslice(source_y * stride, stride).unpack("N*").values_at(*columns).pack("N*")
        end
        output << row
      end
      [output, target_width, target_height]
    end

    # Averages the source pixels under each target pixel, which is slower than nearest but keeps thin lines and text visible.
    def area(bytes, width, height, target_width, target_height)
      bytes, width, height, target_width, target_height = validate(bytes, width, height, target_width, target_height)
      return [bytes, width, height] if width == target_width && height == target_height

      output = average_opaque(bytes, width, height, target_width, target_height) ||
        average(bytes, width, height, spans(width, target_width), spans(height, target_height))
      [output, target_width, target_height]
    end

    def validate(bytes, *dimensions)
      dimensions = dimensions.map(&:to_i)
      raise ArgumentError, "dimensions must be positive" unless dimensions.all?(&:positive?)
      bytes = String.try_convert(bytes)
      raise ArgumentError, "pixel buffer must be a String" unless bytes
      raise ArgumentError, "pixel buffer size mismatch" unless bytes.bytesize == dimensions[0] * dimensions[1] * 4
      [bytes, *dimensions]
    end
    private_class_method :validate

    # The source positions under each target position, weighted by their overlap in units of 1 / target.
    def spans(source, target)
      Array.new(target) do |position|
        first = position * source
        last = first + source
        (first / target..(last - 1) / target).map { |index| [index, [last, (index + 1) * target].min - [first, index * target].max] }
      end
    end
    private_class_method :spans

    # Averages the rows and then the columns, which holds a whole row in one Integer with 32 bits for each pixel.
    # The rounding in between can move a channel by one level.
    # Returns nil for an image with transparent pixels, whose colors need a weight per pixel.
    def average_opaque(bytes, width, height, target_width, target_height)
      stride = width * 4
      rows = Array.new(height) { |y| row_to_integer(bytes.byteslice(y * stride, stride)) }
      alpha = row_to_integer("\0\0\0\xFF".b * width)
      return unless rows.all? { |row| row & alpha == alpha }

      columns = transpose(average_rows(rows, width, target_height, 8, 10)).map { |column| row_to_integer(column) }
      transpose(average_rows(columns, target_height, target_width, 10, 8)).join
    end
    private_class_method :average_opaque

    # Reads channels of `bits` bits and writes channels of `target_bits` bits. All higher bits of a pixel are set, so 8 bits give an opaque pixel.
    def average_rows(rows, width, target, bits, target_bits)
      ones = row_to_integer("\1\0\0\0".b * width)
      mask = ones * ((1 << bits) - 1)
      shift = WEIGHT_BITS + bits - target_bits
      target_mask = ones * ((1 << target_bits) - 1)
      half = ones << (shift - 1)
      high_bits = ones * (0xffffffff >> target_bits * 3 << target_bits * 3)
      spans(rows.length, target).map do |span|
        red = green = blue = half
        covered = weighted = 0
        span.each do |index, overlap|
          row = rows[index]
          covered += overlap
          weight = (covered << WEIGHT_BITS) / rows.length - weighted
          weighted += weight
          red += (row & mask) * weight
          green += (row >> bits & mask) * weight
          blue += (row >> bits * 2 & mask) * weight
        end
        channels = [red, green, blue].map { |sum| sum >> shift & target_mask }
        integer_to_row(channels[0] | channels[1] << target_bits | channels[2] << target_bits * 2 | high_bits, width)
      end
    end
    private_class_method :average_rows

    def transpose(rows)
      rows.map { |row| row.unpack("V*") }.transpose.map { |column| column.pack("V*") }
    end
    private_class_method :transpose

    # Marshal copies the bytes of an Integer, which is many times faster than going through a hexadecimal String.
    def row_to_integer(bytes)
      length = Marshal.dump(bytes.bytesize / 2).byteslice(3..)
      Marshal.load("\x04\bl+".b << length << bytes)
    end
    private_class_method :row_to_integer

    def integer_to_row(integer, width)
      Marshal.dump(integer).byteslice(-width * 4, width * 4)
    end
    private_class_method :integer_to_row

    def average(bytes, width, height, columns, rows)
      area = width * height
      output = String.new(capacity: columns.length * rows.length * 4, encoding: Encoding::BINARY)
      rows.each do |span|
        columns.each do |column|
          red = green = blue = alpha = 0
          span.each do |y, row_weight|
            column.each do |x, column_weight|
              pixel = (y * width + x) * 4
              coverage = bytes.getbyte(pixel + 3) * row_weight * column_weight
              next if coverage.zero?

              alpha += coverage
              red += bytes.getbyte(pixel) * coverage
              green += bytes.getbyte(pixel + 1) * coverage
              blue += bytes.getbyte(pixel + 2) * coverage
            end
          end
          if alpha.zero?
            output << 0 << 0 << 0 << 0
          else
            output << red.fdiv(alpha).round << green.fdiv(alpha).round << blue.fdiv(alpha).round << alpha.fdiv(area).round
          end
        end
      end
      output
    end
    private_class_method :average
  end

  module Encoders
    BLACK = [0, 0, 0].freeze
    private_constant :BLACK

    # Half blocks and Sixel have no alpha, so a transparent pixel needs the color behind it.
    def self.composite(pixel, background)
      alpha = pixel & 255
      return pixel if alpha == 255

      red, green, blue = background.each_with_index.map do |channel, index|
        (((pixel >> (24 - index * 8)) & 255) * alpha + channel * (255 - alpha) + 127) / 255
      end
      red << 24 | green << 16 | blue << 8 | 255
    end

    module Blocks
      CHANNELS = Array.new(256) { |value| value.to_s.freeze }.freeze
      CUBE_LEVELS = [0, 95, 135, 175, 215, 255].freeze
      private_constant :CHANNELS, :CUBE_LEVELS

      module_function

      def encode(bytes, width, height, previous: nil, truecolor: Detector.truecolor?, background: BLACK)
        pixels = bytes.unpack("N*")
        indexed = Hash.new { |cache, pixel| cache[pixel] = "5;#{palette_index(Encoders.composite(pixel, background))}" } unless truecolor
        old = previous&.unpack("N*")
        cells = "\e[H".dup
        (0...height).step(2) do |y|
          last_top = last_bottom = nil
          unchanged = 0
          top_offset = y * width
          bottom_offset = top_offset + width
          if previous && bytes.byteslice(top_offset * 4, width * 8) == previous.byteslice(top_offset * 4, width * 8)
            cells << "\r\n"
            next
          end
          width.times do |x|
            top = pixels[top_offset + x] || 0
            bottom = pixels[bottom_offset + x] || 0
            if old && (old[top_offset + x] || 0) == top && (old[bottom_offset + x] || 0) == bottom
              unchanged += 1
              next
            end
            if unchanged.positive?
              cells << "\e[#{unchanged}C"
              unchanged = 0
            end
            # A cell of one color needs only a background. The lower half block swaps the colors that are already set.
            if top == bottom
              cells << "\e[48;#{indexed ? indexed[bottom] : color(bottom, background)}m" if last_bottom != bottom
              last_bottom = bottom
              cells << " "
              next
            end
            block = "▀"
            top, bottom, block = bottom, top, "▄" if last_top != top && last_bottom != bottom && (last_top == bottom || last_bottom == top)
            cells << "\e[38;#{indexed ? indexed[top] : color(top, background)}m" if last_top != top
            cells << "\e[48;#{indexed ? indexed[bottom] : color(bottom, background)}m" if last_bottom != bottom
            last_top = top
            last_bottom = bottom
            cells << block
          end
          cells << "\e[0m" if last_bottom
          cells << "\r\n"
        end
        cells
      end

      def color(pixel, background)
        pixel = Encoders.composite(pixel, background) if pixel & 255 != 255
        "2;#{CHANNELS[pixel >> 24]};#{CHANNELS[(pixel >> 16) & 255]};#{CHANNELS[(pixel >> 8) & 255]}"
      end

      # The nearest color of the xterm palette, from its 6 x 6 x 6 cube at 16 or its gray ramp at 232.
      def palette_index(pixel)
        rgb = [pixel >> 24, (pixel >> 16) & 255, (pixel >> 8) & 255]
        cube = rgb.map { |channel| channel < 48 ? 0 : channel < 115 ? 1 : (channel - 35) / 40 }
        gray = ((rgb.sum / 3 - 3) / 10).clamp(0, 23)
        cube_error = rgb.zip(cube).sum { |channel, level| (channel - CUBE_LEVELS[level])**2 }
        gray_error = rgb.sum { |channel| (channel - 8 - gray * 10)**2 }
        gray_error < cube_error ? 232 + gray : 16 + cube[0] * 36 + cube[1] * 6 + cube[2]
      end
    end

    # Splits a character into two by two pixels, which shows twice the detail of a half block from left to right.
    module Quadrants
      # The pixels at the top left, top right, bottom left, and bottom right count 1, 2, 4, and 8.
      SHAPES = [" ", "▘", "▝", "▀", "▖", "▌", "▞", "▛", "▗", "▚", "▐", "▜", "▄", "▙", "▟", "█"].map(&:freeze).freeze
      private_constant :SHAPES

      module_function

      # The width counts two pixels for each character.
      def encode(bytes, width, height, previous: nil, truecolor: Detector.truecolor?, background: BLACK)
        raise ArgumentError, "width and height must be even" if width.odd? || height.odd?

        colors = Hash.new { |cache, pixel| cache[pixel] = truecolor ? Blocks.color(pixel, background) : "5;#{Blocks.palette_index(pixel)}" }
        cells = "\e[H".dup
        size = width * 8
        (0...height / 2).each do |row|
          frames = [bytes, previous].compact.map { |frame| frame.byteslice(row * size, size) }
          append_row(cells, *frames.map { |frame| pairs(frame, width, background) }, colors) if frames.first != frames[1]
          cells << "\r\n"
        end
        cells
      end

      # Returns the two upper and the two lower pixels of each character.
      def pairs(bytes, width, background)
        pixels = bytes.unpack("N*").map! { |pixel| pixel & 255 == 255 ? pixel : Encoders.composite(pixel, background) }
        top, bottom = pixels.each_slice(2).each_slice(width / 2).to_a
        top.zip(bottom)
      end
      private_class_method :pairs

      def append_row(cells, now, before = nil, colors)
        foreground = background = nil
        unchanged = 0
        now.each_with_index do |((a, b), (c, d)), index|
          if before && before[index] == now[index]
            unchanged += 1
            next
          end
          if unchanged.positive?
            cells << "\e[#{unchanged}C"
            unchanged = 0
          end
          shape, front, back = a == b && c == d && a == c ? [0, foreground, a] : split(a, b, c, d)
          # The opposite shape swaps the colors that are already set.
          shape, front, back = 15 - shape, back, front if shape.positive? && (front == background || back == foreground)
          cells << "\e[38;#{colors[front]}m" if front != foreground
          cells << "\e[48;#{colors[back]}m" if back != background
          foreground, background = front, back
          cells << SHAPES[shape]
        end
        cells << "\e[0m" if background
      end
      private_class_method :append_row

      # Returns the shape and its two colors. The channel that varies most tells which pixels belong together,
      # and each color is the average of its pixels.
      def split(*pixels)
        low, high, shift = [24, 16, 8].map { |place| [*pixels.map { |pixel| (pixel >> place) & 255 }.minmax, place] }.max_by { |least, most, _| most - least }
        shape = 0
        pixels.each_with_index { |pixel, index| shape |= 1 << index if ((pixel >> shift) & 255) * 2 > low + high }
        [shape, *pixels.partition.with_index { |_, index| shape[index] == 1 }.map { |group| average(group) }]
      end
      private_class_method :split

      def average(pixels)
        count = pixels.length
        return pixels.first if count == 1

        [24, 16, 8].sum(255) { |shift| (pixels.sum { |pixel| (pixel >> shift) & 255 } + count / 2) / count << shift }
      end
      private_class_method :average
    end

    module Kitty
      # Level 3 deflates a frame about four times faster than the default level for a third more bytes.
      COMPRESSION_LEVEL = 3
      # Over SSH, sending the extra bytes takes longer than compressing them.
      REMOTE_COMPRESSION_LEVEL = 6
      private_constant :COMPRESSION_LEVEL, :REMOTE_COMPRESSION_LEVEL

      module_function

      def encode(bytes, width, height, id: 1, compress: true, remote: Detector.remote?)
        payload = compress ? Zlib::Deflate.deflate(bytes, remote ? REMOTE_COMPRESSION_LEVEL : COMPRESSION_LEVEL) : bytes
        encoded = [payload].pack("m0")
        chunks = encoded.scan(/.{1,4096}/m)
        chunks.each_with_index.map do |chunk, index|
          more = index == chunks.length - 1 ? 0 : 1
          next "\e_Gq=2,m=#{more};#{chunk}\e\\" if index.positive?

          control = "a=T,f=32,s=#{width},v=#{height},i=#{id},q=2,m=#{more}"
          control << ",o=z" if compress
          "\e_G#{control};#{chunk}\e\\"
        end.join
      end
    end

    module ITerm2
      module_function

      def encode(png_bytes, width:, height:)
        "\e[H\e]1337;File=inline=1;width=#{width}px;height=#{height}px;preserveAspectRatio=1:#{[png_bytes].pack("m0")}\a"
      end
    end

    module Sixel
      # For each channel value the nearest of the six levels of the color cube, and the square of the
      # distance to it. For each sum of the channels the nearest of the 40 grays.
      LEVELS = Array.new(256) { |value| (value * 5.0 / 255).round }.freeze
      ERRORS = LEVELS.each_with_index.map { |level, value| (value - level * 51)**2 }.freeze
      GRAYS = Array.new(766) { |sum| (sum / 3.0 * 39 / 255).round }.freeze
      private_constant :LEVELS, :ERRORS, :GRAYS

      module_function

      # `bands` keeps the encoded bands of the previous frame, which has to have the same width, palette, and background.
      def encode(bytes, width, height, palette: nil, quantize: :fixed, background: BLACK, bands: {})
        quantize = quantize.to_sym
        raise ArgumentError, "unsupported Sixel quantizer: #{quantize}; use :fixed or :median_cut" unless %i[fixed median_cut].include?(quantize)
        if quantize == :median_cut
          raise ArgumentError, "palette cannot be combined with median cut" if palette
          require "tessel"
          bytes = bytes.unpack("N*").map { |pixel| Encoders.composite(pixel, background) }.pack("N*")
          quantized, palette = Tessel::Quantize.quantize(Tessel::Image.from_rgba(width, height, bytes), colors: 256)
        end
        fixed_palette = palette.nil?
        palette ||= default_palette
        nearest = Hash.new do |cache, pixel|
          opaque = Encoders.composite(pixel, background)
          rgb = [opaque >> 24, (opaque >> 16) & 255, (opaque >> 8) & 255]
          cache[pixel] = fixed_palette ? fixed_index(*rgb) : palette.each_index.min_by { |index| distance(rgb, palette[index]) }
        end
        source, stride = quantized ? [quantized, width] : [bytes, width * 4]
        used = {}
        encoded = {}
        pixels = (0...height).step(6).map do |top|
          band = source.byteslice(top * stride, stride * 6)
          colors, sixels = encoded[band] ||= bands[band] ||
            encode_band(quantized ? band : band.unpack("N*").map { |pixel| nearest[pixel] }.pack("C*"), width)
          colors.each { |index| used[index] = true }
          sixels
        end.join("-")
        bands.replace(encoded)
        output = +"\ePq\"1;1;#{width};#{height}"
        palette.each_with_index { |(r, g, b), index| output << "##{index};2;#{r * 100 / 255};#{g * 100 / 255};#{b * 100 / 255}" if used[index] }
        output << pixels << "\e\\"
      end

      # Returns the colors of six rows of pixels and their Sixel data.
      def encode_band(indices, width)
        rows = sixel_rows(indices, width)
        [rows.keys, rows.map { |index, row| "##{index}#{row.gsub(/(.)\1{3,}/) { "!#{$&.length}#{$1}" }}$" }.join]
      end
      private_class_method :encode_band

      def sixel_rows(indices, width)
        rows = Hash.new { |colors, index| colors[index] = "?" * width }
        6.times do |offset|
          bit = 1 << offset
          (indices.byteslice(offset * width, width) || "").each_byte.with_index do |index, x|
            row = rows[index]
            row.setbyte(x, row.getbyte(x) + bit)
          end
        end
        rows
      end
      private_class_method :sixel_rows

      def fixed_index(red, green, blue)
        gray = GRAYS[red + green + blue]
        value = gray * 255 / 39
        if ERRORS[red] + ERRORS[green] + ERRORS[blue] <= (red - value)**2 + (green - value)**2 + (blue - value)**2
          LEVELS[red] * 36 + LEVELS[green] * 6 + LEVELS[blue]
        else
          216 + gray
        end
      end
      private_class_method :fixed_index

      def distance(left, right)
        left.zip(right).sum { |a, b| (a - b)**2 }
      end
      private_class_method :distance

      def default_palette
        6.times.flat_map { |r| 6.times.flat_map { |g| 6.times.map { |b| [r * 51, g * 51, b * 51] } } } + Array.new(40) { |index| value = index * 255 / 39; [value, value, value] }
      end
      private_class_method :default_palette
    end
  end

  class InputParser
    CSI_KEYS = { "A" => :up, "B" => :down, "C" => :right, "D" => :left, "H" => :home, "F" => :end,
                 "P" => :f1, "Q" => :f2, "R" => :f3, "S" => :f4 }.freeze
    CSI_TILDE_KEYS = { 1 => :home, 2 => :insert, 3 => :delete, 4 => :end, 5 => :page_up, 6 => :page_down, 7 => :home, 8 => :end,
                       11 => :f1, 12 => :f2, 13 => :f3, 14 => :f4, 15 => :f5, 17 => :f6, 18 => :f7, 19 => :f8, 20 => :f9,
                       21 => :f10, 23 => :f11, 24 => :f12 }.freeze
    BUTTON_NAMES = { 0 => :left, 1 => :middle, 2 => :right }.freeze
    FOCUS_EVENTS = { "I" => :focus, "O" => :blur }.freeze
    # The Kitty keyboard protocol numbers the keypad from 57399, inside the private codes of keys without a character.
    KEYPAD_KEYS = [*"0123456789./*-+\r=,".chars, :left, :right, :up, :down, :page_up, :page_down, :home, :end, :insert, :delete]
      .each_with_index.to_h { |key, index| [57_399 + index, key] }.freeze
    PRIVATE_CODES = (0xE000..0xF8FF)
    # Positions in pixels can be negative while a button is held outside the window.
    MOUSE = /\A\e\[<(\d+);(-?\d+);(-?\d+)([Mm])/
    MOUSE_START = /\A\e\[<[\d;-]*\z/
    PASTE_START = "\e[200~".b.freeze
    PASTE_END = "\e[201~".b.freeze
    private_constant :BUTTON_NAMES, :FOCUS_EVENTS, :KEYPAD_KEYS, :PRIVATE_CODES, :MOUSE, :MOUSE_START, :PASTE_START, :PASTE_END

    def initialize
      @buffer = "".b
      @held = {}
      @reports_releases = false
      @pixel_mode = nil
      @paste = nil
    end

    # Whether the terminal answered that it can report mouse positions in pixels.
    def pixel_mode?
      !@pixel_mode.nil?
    end

    # Whether the key is down and the terminal will report its release.
    def held?(key)
      @held.value?(key)
    end

    def feed(bytes)
      @buffer << bytes.b
      events = []
      loop do
        if @paste
          break unless take_paste
          events.concat(paste_events)
        end
        mouse = @buffer.match(MOUSE)
        break if @buffer.match?(MOUSE_START)
        if !mouse && @buffer.start_with?("\e[")
          sequence = @buffer.match(/\A\e\[[0-?]*[ -\/]*[@-~]/)
          unless sequence
            prefix = @buffer[/\A\e\[[0-?]*[ -\/]*/]
            break if prefix.bytesize == @buffer.bytesize
            @buffer = @buffer.byteslice(prefix.bytesize..).to_s.b
            next
          end
          if [PASTE_START, PASTE_END].include?(sequence[0])
            @paste = "".b if sequence[0] == PASTE_START
            @buffer = @buffer.byteslice(sequence[0].bytesize..).to_s.b
            next
          end
          unless sequence[0].match?(/\A\e\[[0-9;:]*[A-Za-z~]\z/)
            @reports_releases = $1.to_i.anybits?(2) if sequence[0] =~ /\A\e\[\?(\d+)u\z/
            # The answer is 1 when the mode is on and 2 when it is off. Other values mean that the terminal does not have it.
            @pixel_mode = { "1" => :on, "2" => :off }[$1] if sequence[0] =~ /\A\e\[\?1016;(\d+)\$y\z/
            @buffer = @buffer.byteslice(sequence[0].bytesize..).to_s.b
            next
          end
        end
        if mouse
          @buffer = mouse.post_match.b
          button = mouse[1].to_i
          event = { x: mouse[2].to_i - 1, y: mouse[3].to_i - 1, modifiers: mouse_modifiers(button) }
          event[:pixels] = true if @pixel_mode == :on
          if button & 64 != 0
            step = (button & 1).zero? ? 1.0 : -1.0
            horizontal = button & 2 != 0
            event.merge!(type: :scroll, dx: horizontal ? step : 0.0, dy: horizontal ? 0.0 : step)
          elsif button & 32 != 0
            event.merge!(type: :mouse_move, button: mouse_button(button))
          else
            event.merge!(type: mouse[4] == "M" ? :mouse_press : :mouse_release, button: mouse_button(button))
            event[:button_name] = BUTTON_NAMES[event[:button]]
          end
          events << event
        elsif @buffer.start_with?("\e[")
          match = @buffer.match(/\A\e\[([0-9;:]*)([A-Za-z~])/)
          break unless match
          @buffer = @buffer.byteslice(match[0].bytesize..).to_s.b
          events.concat(control_sequence_events(match[1], match[2]))
        elsif @buffer.start_with?("\eO") && (@buffer.bytesize < 3 || @buffer.getbyte(2).between?(64, 126))
          break if @buffer.bytesize < 3
          final = @buffer.getbyte(2).chr
          @buffer = @buffer.byteslice(3..).to_s.b
          events << { type: :key_press, key: CSI_KEYS[final] || final.to_sym }
        elsif @buffer.start_with?("\e\e")
          @buffer = @buffer.byteslice(1..).to_s.b
          events << { type: :key_press, key: :escape }
        else
          alt = @buffer.start_with?("\e")
          text = alt ? @buffer.byteslice(1..) : @buffer
          length = character_length(text)
          break if length.zero?
          @buffer = text.byteslice(length..).to_s.b
          event = character_event(text.byteslice(0, length))
          next unless event
          event = event.merge(modifiers: [:alt, *event[:modifiers]]) if alt
          events << event
        end
      end
      events
    end

    # Ends a paste or an Escape key whose remaining bytes did not arrive.
    def flush
      if @paste
        @paste << @buffer
        @buffer = "".b
        return paste_events
      end
      return [] if @buffer.empty?
      @buffer = "".b
      [{ type: :key_press, key: :escape }]
    end

    def escape_pending?
      @paste.nil? && @buffer == "\e"
    end

    # Whether the end of a paste has not arrived yet.
    def paste_pending?
      !@paste.nil?
    end

    private

    # Moves pasted bytes out of the buffer and returns whether the paste is complete.
    def take_paste
      finish = @buffer.index(PASTE_END)
      # The last bytes can be the start of the end marker.
      length = finish || [@buffer.bytesize - PASTE_END.bytesize + 1, 0].max
      @paste << @buffer.byteslice(0, length)
      @buffer = @buffer.byteslice((finish ? length + PASTE_END.bytesize : length)..).b
      !finish.nil?
    end

    def paste_events
      text = @paste.force_encoding(Encoding::UTF_8).scrub.gsub(/\r\n?/, "\n")
      @paste = nil
      text.empty? ? [] : [{ type: :paste, text: text }]
    end

    # The parameters are "code:shifted code;modifiers:action;text". Only the Kitty keyboard protocol sends the parts after a colon and the text.
    def control_sequence_events(parameters, final)
      if parameters.empty? && FOCUS_EVENTS.key?(final)
        @held.clear if final == "O"
        return [{ type: FOCUS_EVENTS[final] }]
      end

      codes, (modifiers, action), text = parameters.split(";", -1).map { |part| part.split(":").map(&:to_i) }
      codes ||= []
      modifiers = [modifiers.to_i, 1].max
      released = action == 3
      # Without the protocol, a terminal sends nothing for a character with Super, Hyper, or Meta.
      return [] if final == "u" && !released && (modifiers - 1).anybits?(56)

      events = final == "u" ? code_events(codes, modifiers, text.to_a) : [function_key_event(codes, modifiers, final)]
      return events if events.empty? || codes.first == 0

      @reports_releases ||= !action.nil? || (final == "u" && !text.nil?)
      # Shift can change the character of a key while it is down, but not its position.
      position = "#{codes.first if final.match?(/[u~]/)}#{final}"
      return [release_event(@held.delete(position) || events.first[:key], events.first[:modifiers])] if released
      return events unless @reports_releases

      previous = @held[position]
      @held[position] = events.last[:key]
      previous && previous != @held[position] ? [release_event(previous), *events] : events
    end

    def release_event(key, modifiers = nil)
      { type: :key_release, key: key, modifiers: modifiers }.compact
    end

    def function_key_event(codes, modifiers, final)
      key = case final
      when "~" then CSI_TILDE_KEYS[codes.first] || :unknown
      when "Z" then :tab
      else CSI_KEYS[final] || final.to_sym
      end
      with_modifiers({ type: :key_press, key: key }, final == "Z" ? [:shift] : csi_modifiers(modifiers))
    end

    # Gives a key the event that its bytes have in a terminal without the protocol, with any modifiers that those bytes lose.
    def code_events(codes, modifiers, text)
      names = csi_modifiers(modifiers)
      text = text.select { |code| character_code?(code) }
      if text.any?
        # Option on macOS and AltGr can make a character that is not on the key itself.
        names = codes.include?(text.first) ? names - [:shift] : []
        return text.map { |code| with_modifiers(character_event([code].pack("U").b), names) }
      end

      code = codes.first.to_i
      key = code == 27 ? :escape : KEYPAD_KEYS[code]
      event = if key.is_a?(Symbol)
        { type: :key_press, key: key }
      elsif names.include?(:control) && code.between?(97, 122)
        { type: :key_press, char: (code & 31).chr, key: code == 99 ? :close : code.chr.to_sym }
      elsif key || [9, 13, 127].include?(code)
        character_event(key || code.chr)
      elsif character_code?(code)
        shifted = codes[1] if names == [:shift] || names == %i[shift alt]
        names -= [:shift] if shifted
        character_event([shifted || code].pack("U").b)
      end
      event ? [with_modifiers(event, names)] : []
    end

    def character_code?(code)
      code.between?(32, 0x10FFFF) && code != 127 && !code.between?(0xD800, 0xDFFF) && !PRIVATE_CODES.cover?(code)
    end

    def with_modifiers(event, names)
      names.empty? ? event : event.merge(modifiers: names)
    end

    # Bytes of the next character, 1 for a byte that cannot start one, or 0 when more input is needed.
    def character_length(bytes)
      return 0 if bytes.empty?
      length = case bytes.getbyte(0)
      when 0xC2..0xDF then 2
      when 0xE0..0xEF then 3
      when 0xF0..0xF4 then 4
      else return 1
      end
      available = bytes[/\A.[\x80-\xBF]{0,#{length - 1}}/mn].bytesize
      return length if available == length
      available == bytes.bytesize ? 0 : 1
    end

    def character_event(bytes)
      if bytes.bytesize > 1
        character = bytes.dup.force_encoding(Encoding::UTF_8)
        return character.valid_encoding? ? { type: :key_press, key: character.to_sym, char: character } : nil
      end
      byte = bytes.getbyte(0)
      event = { type: :key_press, char: byte.chr }
      case byte
      when 3 then event.merge(key: :close)
      when 8, 127 then event.merge(key: :backspace)
      when 9 then event.merge(key: :tab)
      when 10, 13 then event.merge(key: :enter)
      when 1..26 then event.merge(key: (byte + 96).chr.to_sym, modifiers: [:control])
      when 32..126 then event.merge(key: byte.chr.to_sym)
      end
    end

    def mouse_button(button)
      (button & 3) + (button & 128 != 0 ? 8 : 0)
    end

    def csi_modifiers(value)
      modifier_bits(value.to_i - 1)
    end

    def mouse_modifiers(button)
      modifier_bits((button >> 2) & 7)
    end

    def modifier_bits(value)
      [[:shift, 1], [:alt, 2], [:control, 4]].filter_map { |name, bit| name if value & bit != 0 }
    end
  end

  class Detector
    def self.protocol(env = ENV)
      forced = env["TERMVAS_PROTOCOL"]
      return forced.to_sym if forced
      # The outer terminal's variables survive inside tmux and GNU screen, which do not pass images on by default.
      return :blocks if env["TMUX"] || env["STY"]
      return :kitty if env["TERM"] == "xterm-kitty" || env["KITTY_WINDOW_ID"] || %w[WezTerm ghostty].include?(env["TERM_PROGRAM"])
      return :iterm2 if env["TERM_PROGRAM"] == "iTerm.app"
      :blocks
    end

    def self.remote?(env = ENV)
      env.key?("SSH_CONNECTION")
    end

    # GNU screen before version 5 and Terminal before macOS 26 misread 24-bit colors.
    def self.truecolor?(env = ENV)
      return false if env["STY"]

      env["TERM_PROGRAM"] != "Apple_Terminal" || %w[truecolor 24bit].include?(env["COLORTERM"])
    end
  end

  class Terminal
    # TIOCGWINSZ
    WINDOW_SIZE_REQUEST = RUBY_PLATFORM.include?("linux") ? 0x5413 : 0x40087468
    private_constant :WINDOW_SIZE_REQUEST

    attr_reader :input, :output

    # Events of these flags name every key and report its release: 1 disambiguates, 2 adds releases, 4 adds shifted codes, 8 covers text keys, 16 adds text.
    KEY_REPORTS = 31
    private_constant :KEY_REPORTS

    # `key_releases` asks the terminal for the Kitty keyboard protocol and focus events, which InputParser reads. Other terminals ignore the request.
    # `mouse_pixels` lets query_support ask for mouse positions in pixels. `pastes` asks the terminal to mark pasted text.
    def initialize(input: $stdin, output: $stdout, alt_screen: true, tmux: false, env: ENV, key_releases: false, mouse_pixels: false, pastes: false)
      @input = input
      @output = output
      @alt_screen = alt_screen
      @env = env
      @key_releases = key_releases
      @mouse_pixels = mouse_pixels
      @pastes = pastes
      @pixel_mode = false
      @queried = false
      @closed = false
      @opened = false
      @raw = false
      @tmux = tmux
      @resized = false
      @suspend_requested = false
      @signal_handlers = {}
    end

    def size
      window_size(@input) || window_size(@output) || fallback_size
    end

    def cell_size
      width, height = reported_cell_size(@input) || reported_cell_size(@output) || [8, 16]
      [environment_dimension("TERMVAS_CELL_WIDTH", width), environment_dimension("TERMVAS_CELL_HEIGHT", height)]
    end

    def open
      return self if @opened
      @opened = true
      @mouse_tracking = false
      @owner = Process.pid
      at_exit { restore }
      install_signal_handlers
      enter
      self
    end

    def write(value)
      value = value.gsub(/\e[P_].*?\e\\/m) { |sequence| "\ePtmux;\e#{sequence.gsub("\e", "\e\e")}\e\\" } if @tmux
      @output.write(value)
      @output.flush
    end

    def restore
      return if @closed
      @closed = true
      # A forked process that ends must not reset the terminal, which its parent still uses.
      return if @owner && @owner != Process.pid

      restore_signal_handlers
      leave
    end

    alias close restore

    # Asks which of the requested reports the terminal has. InputParser reads the answers, so call this only when more input will be read.
    def query_support
      return if @queried || !@mouse_tracking
      @queried = true
      @output.write("\e[?u") if @key_releases
      @output.write("\e[?1016$p") if @mouse_pixels
      @output.flush
    end

    # Turns on mouse positions in pixels. The second query marks the place in the input where they start.
    def enable_mouse_pixels
      return if @pixel_mode || !@mouse_pixels || !@mouse_tracking
      @pixel_mode = true
      @output.write("\e[?1016h\e[?1016$p")
      @output.flush
    end

    # Returns true after the program was suspended and continued, when the screen has to be drawn again.
    def suspend_if_requested
      return false unless @suspend_requested
      @suspend_requested = false
      leave
      handler = Signal.trap("TSTP", @signal_handlers["TSTP"] || "DEFAULT")
      Process.kill(:TSTP, Process.pid)
      Signal.trap("TSTP", handler)
      enter
      @queried = false
      @resized = true
    end

    def resized?
      suspend_if_requested
      resized = @resized
      @resized = false
      resized
    end

    private

    def enter
      if @input.respond_to?(:tty?) && @input.tty?
        if @input.respond_to?(:raw!)
          @console_mode = @input.console_mode if @input.respond_to?(:console_mode)
          @input.raw!
          @raw = true
        end
        @output.write("\e[?1000h\e[?1003h\e[?1006h")
        @mouse_tracking = true
      end
      @output.write("\e[?1049h") if @alt_screen
      # Each screen has its own keyboard mode, so this follows the switch to the alternate screen.
      @output.write("\e[>#{KEY_REPORTS}u\e[?1004h") if @key_releases && @mouse_tracking
      @output.write("\e[?2004h") if @pastes && @mouse_tracking
      @output.write("\e[?25l")
      @output.flush
    end

    # A signal can end the program in the middle of a frame, which leaves the colors of a cell active.
    def leave
      @output.write("\e[?2004l") if @pastes && @mouse_tracking
      @output.write("\e[?1004l\e[<u") if @key_releases && @mouse_tracking
      @output.write("\e[0m\e[?25h")
      @output.write("\e[?1016l") if @pixel_mode
      @pixel_mode = false
      @output.write("\e[?1000l\e[?1003l\e[?1006l") if @mouse_tracking
      @output.write("\e[?1049l") if @alt_screen
      @output.flush
    ensure
      if @raw
        # IO#cooked! sets its own flags, such as ISTRIP, which strips the high bit of UTF-8 input.
        @console_mode ? @input.console_mode = @console_mode : @input.cooked!
      end
      @raw = false
    end

    def window_size(io)
      rows, columns = io.winsize
      [columns, rows] if rows.to_i.positive? && columns.to_i.positive?
    rescue SystemCallError, IOError, NoMethodError
      nil
    end

    def reported_cell_size(io)
      size = [0, 0, 0, 0].pack("S4")
      io.ioctl(WINDOW_SIZE_REQUEST, size)
      rows, columns, width, height = size.unpack("S4")
      return unless rows.positive? && columns.positive?

      cell = [width / columns, height / rows]
      cell if cell.all?(&:positive?)
    rescue SystemCallError, IOError, NoMethodError, NotImplementedError
      nil
    end

    def install_signal_handlers
      # The at_exit hook restores the terminal, because a trap cannot write while it interrupts a write.
      exit_codes = { "INT" => 130, "TERM" => 143 }
      %w[WINCH INT TERM].each do |signal|
        previous = nil
        previous = Signal.trap(signal) do |number|
          @resized = true if signal == "WINCH"
          previous.call(number) if previous.respond_to?(:call)
          exit(exit_codes[signal]) if exit_codes.key?(signal)
        end
        @signal_handlers[signal] = previous
      end
      @signal_handlers["TSTP"] = Signal.trap("TSTP") { @suspend_requested = true } if Signal.list.key?("TSTP")
    rescue ArgumentError, Errno::EINVAL
      restore_signal_handlers
    end

    def restore_signal_handlers
      @signal_handlers.each { |signal, previous| Signal.trap(signal, previous) }
      @signal_handlers.clear
    rescue ArgumentError, Errno::EINVAL
      @signal_handlers.clear
    end

    def fallback_size
      columns = Integer(@env.fetch("COLUMNS", 80))
      rows = Integer(@env.fetch("LINES", 24))
      [columns.positive? ? columns : 80, rows.positive? ? rows : 24]
    rescue ArgumentError, TypeError
      [80, 24]
    end

    def environment_dimension(name, fallback)
      value = Integer(@env.fetch(name, fallback))
      value.positive? ? value : fallback
    rescue ArgumentError, TypeError
      fallback
    end
  end

end
