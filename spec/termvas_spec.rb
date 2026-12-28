# frozen_string_literal: true

require "open3"
require "pty"
require "socket"
require "stringio"
require "tessel"
require "timeout"
require "tmpdir"

RSpec.describe Termvas do
  it "loads its encoders without rbgl" do
    root = File.expand_path("..", __dir__)
    pid = Process.spawn(Gem.ruby, "-Ilib", "-e", "require 'termvas'; exit 1 if defined?(RBGL::GUI::Backend)", chdir: root, out: File::NULL)
    _, status = Process.wait2(pid)

    expect(status.success?).to be(true)
  end

  it "has a version number" do
    expect(Termvas::VERSION).not_to be nil
  end

  it "encodes two rows as half blocks" do
    bytes = [255, 0, 0, 255, 0, 0, 255, 255].pack("C*")

    output = Termvas::Encoders::Blocks.encode(bytes, 1, 2)

    expect(output).to include("▀")
    expect(output).to include("38;2;255;0;0")
  end

  it "paints a black lower half below an odd last row" do
    output = Termvas::Encoders::Blocks.encode([255, 0, 0, 255].pack("C4"), 1, 1)

    expect(output).to eq("\e[H\e[38;2;255;0;0m\e[48;2;0;0;0m▀\e[0m\r\n")
  end

  it "draws half blocks with the nearest palette colors when the terminal has no 24-bit color" do
    colors = [[255, 0, 0], [0, 0, 250], [96, 134, 1], [128, 128, 128], [0, 0, 0], [255, 255, 255]]
    pixels = colors.flat_map { |color| [*color, 255] }.pack("C*")

    output = Termvas::Encoders::Blocks.encode(pixels, 6, 1, truecolor: false)

    expect(output.scan(/38;5;(\d+)m/).flatten).to eq(%w[196 21 64 244 16 231])
    expect(output).not_to include("8;2;")
  end

  it "detects terminals that misread 24-bit colors" do
    { {} => true, { "STY" => "1.r" } => false, { "STY" => "1.r", "COLORTERM" => "truecolor" } => false,
      { "TERM_PROGRAM" => "Apple_Terminal" } => false, { "TERM_PROGRAM" => "Apple_Terminal", "COLORTERM" => "truecolor" } => true }.each do |env, expected|
      expect(Termvas::Detector.truecolor?(env)).to eq(expected)
    end
  end

  it "draws transparent pixels over the background" do
    pixels = [200, 0, 0, 0, 200, 0, 0, 128].pack("C*")
    sixel = ->(**options) { Termvas::Encoders::Sixel.encode(pixels, 1, 2, palette: [[0, 0, 0], [100, 0, 0], [200, 0, 0], [255, 255, 255]], **options) }

    expect(Termvas::Encoders::Blocks.encode(pixels, 1, 2, truecolor: true)).to include("\e[38;2;0;0;0m\e[48;2;100;0;0m")
    expect(Termvas::Encoders::Blocks.encode(pixels, 1, 2, truecolor: true, background: [255, 255, 255])).to include("\e[38;2;255;255;255m\e[48;2;227;127;127m")
    expect(Termvas::Encoders::Blocks.encode(pixels.byteslice(0, 4), 1, 1, truecolor: false, background: [255, 255, 255])).to include("\e[38;5;231m\e[48;5;231m")
    expect(sixel.call).to end_with("#0@$#1A$\e\\")
    expect(sixel.call(background: [255, 255, 255])).to match(/#3@\$#\dA\$\e\\\z/)
    expect(Termvas::Encoders::Sixel.encode(pixels * 6, 1, 12, quantize: :median_cut, background: [255, 255, 255])).to include(";2;100;100;100")
  end

  it "rounds the color of a transparent pixel over the background to the nearest level" do
    [1, 77, 128, 254].each do |alpha|
      pixels = (0..255).flat_map { |level| [level, 255 - level, 9, alpha] }.pack("C*")
      colors = Termvas::Encoders::Blocks.encode(pixels, 256, 1, truecolor: true, background: [250, 3, 40]).scan(/\e\[38;2;(\d+);(\d+);(\d+)m/).map { |color| color.map(&:to_i) }
      expected = (0..255).map { |level| [level, 255 - level, 9].zip([250, 3, 40]).map { |front, back| ((front * alpha + back * (255 - alpha)) / 255r).round } }
      expect(colors).to eq(expected)
    end
  end

  it "draws backend frames over the background" do
    draw = lambda do |**options|
      output = StringIO.new
      backend = Termvas::Backend.new(1, 2, protocol: :blocks, output: output, input: StringIO.new, alt_screen: false, **options)
      backend.set_pixels([200, 0, 0, 0].pack("C4") * 2)
      backend.close
      output.string
    end

    expect(draw.call).to include("8;2;0;0;0m")
    expect(draw.call(background: [10, 20, 30])).to include("8;2;10;20;30m")
    expect { draw.call(background: "#ffffff") }.to raise_error(ArgumentError, /background/)
  end

  it "moves over unchanged half-block cells" do
    black = [0, 0, 0, 255].pack("C4")
    first = black * 8
    second = black * 2 + [255, 0, 0, 255].pack("C4") + black * 5

    expect(Termvas::Encoders::Blocks.encode(second, 4, 2, previous: first))
      .to eq("\e[H\e[2C\e[38;2;255;0;0m\e[48;2;0;0;0m▀\e[0m\r\n")
    expect(Termvas::Encoders::Blocks.encode(first, 4, 2, previous: first)).to eq("\e[H\r\n")
  end

  it "sends one color for a cell of one color and swaps the half block instead of both colors" do
    red, blue = [255, 0, 0, 255], [0, 0, 255, 255]
    frame = [red, blue, red, blue, red, red, blue, blue, red, blue].flatten.pack("C*")
    encoded = Termvas::Encoders::Blocks.encode(frame, 5, 2, truecolor: true)

    # Column by column, the top and bottom pixels are red/red, blue/blue, red/blue, blue/red, and red/blue.
    expect(encoded).to eq("\e[H\e[48;2;255;0;0m \e[48;2;0;0;255m \e[38;2;255;0;0m▀▄▀\e[0m\r\n")

    # The second cell keeps one of the two colors in the other half.
    green = [0, 255, 0, 255]
    second = ->(top, bottom) { Termvas::Encoders::Blocks.encode([red, top, blue, bottom].flatten.pack("C*"), 2, 2, truecolor: true)[/▀(.*)\e\[0m/, 1] }
    expect([second.call(green, red), second.call(blue, green)]).to eq(["\e[48;2;0;255;0m▄", "\e[38;2;0;255;0m▄"])
  end

  it "writes one Sixel pass for each color used in a band" do
    palette = [[0, 0, 0], [255, 0, 0], [0, 255, 0]]
    pixels = [0, 0, 0, 0, 0, 1].flat_map { |index| [*palette[index], 255] }.pack("C*")

    expect(Termvas::Encoders::Sixel.encode(pixels, 6, 1, palette: palette)).to end_with("#0!5@?$#1!5?@$\e\\")
  end

  it "scales images to the available cell area" do
    bytes = Array.new(8 * 8 * 4, 255).pack("C*")

    expect(Termvas::Scaler.contain(8, 8, 3, 2)).to eq([3, 2])
    expect(Termvas::Scaler.nearest(bytes, 8, 8, 3, 2).drop(1)).to eq([3, 2])
    expect { Termvas::Scaler.nearest(bytes, 8, 8, 0, 2) }.to raise_error(ArgumentError)
    expect { Termvas::Scaler.nearest("", 8, 8, 3, 2) }.to raise_error(ArgumentError, /buffer size/)
  end

  it "averages the source pixels under each target pixel" do
    row = [[0, 0, 0, 255], [90, 0, 0, 255], [30, 60, 255, 255]].flatten.pack("C*")

    expect(Termvas::Scaler.area(row, 3, 1, 1, 1)).to eq([[40, 20, 85, 255].pack("C*"), 1, 1])
    expect(Termvas::Scaler.area(row, 3, 1, 2, 1).first.bytes).to eq([30, 0, 0, 255, 50, 40, 170, 255])
    expect(Termvas::Scaler.area(row, 1, 3, 1, 2).first.bytes).to eq([30, 0, 0, 255, 50, 40, 170, 255])
    expect(Termvas::Scaler.area(row, 3, 1, 3, 1).first).to eq(row)
    expect(Termvas::Scaler.area([10, 200, 255, 255].pack("C*") * 210, 30, 7, 11, 3).first.bytes.each_slice(4).uniq).to eq([[10, 200, 255, 255]])
    expect { Termvas::Scaler.area("", 3, 1, 1, 1) }.to raise_error(ArgumentError, /buffer size/)
  end

  it "weights averaged colors by their alpha" do
    red_and_clear = [255, 0, 0, 255, 0, 0, 255, 0].pack("C*")

    expect(Termvas::Scaler.area(red_and_clear, 2, 1, 1, 1).first.bytes).to eq([255, 0, 0, 128])
    expect(Termvas::Scaler.area("\0".b * 8, 2, 1, 1, 1).first.bytes).to eq([0, 0, 0, 0])
  end

  it "keeps thin lines when it views a large image" do
    root = File.expand_path("..", __dir__)
    Dir.mktmpdir do |directory|
      path = File.join(directory, "lines.png")
      lines = [0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255, 200, 200, 200, 255].pack("C*") * 2 * 8
      Tessel::Image.from_rgba(8, 8, lines).write(path)
      env = { "COLUMNS" => "2", "LINES" => "24", "TERMVAS_PROTOCOL" => "blocks", "TERM_PROGRAM" => nil, "STY" => nil }
      output, status = Open3.capture2(env, Gem.ruby, "-I#{root}/lib", "#{root}/exe/termvas", "view", path, stdin_data: "")

      expect(status).to be_success
      expect(output.scan(/48;2;[\d;]+m/).uniq).to eq(["48;2;50;50;50m"])
    end
  end

  it "contains images in the cells with an even height" do
    { [100, 50, 80, 24] => [80, 40], [10, 3, 80, 24] => [10, 2], [1000, 1, 10, 10] => [10, 2], [1, 1000, 10, 10] => [1, 20], [7, 7, 3, 2] => [3, 2], [8, 5, 80, 2] => [6, 4],
      [4, 5, 80, 24] => [4, 4], [1, 1, 1, 1] => [1, 2], [30, 30, 80, 10] => [20, 20] }.each do |sizes, expected|
      expect(Termvas::Scaler.contain(*sizes)).to eq(expected), sizes.inspect
    end
    4.times { |index| expect { Termvas::Scaler.contain(*Array.new(4, 1).tap { |sizes| sizes[index] = 0 }) }.to raise_error(ArgumentError, "dimensions must be positive") }
  end

  it "scales to the exact mean of the covered pixels, and to one level around it when all pixels are opaque" do
    random = Random.new(7)
    { [13, 9] => [5, 4], [7, 3] => [6, 1], [5, 20] => [2, 7], [300, 2] => [7, 1], [2, 3] => [2, 2], [3, 2] => [2, 2] }.each do |(width, height), (columns, rows)|
      [[255], [0, 60, 255]].each do |alphas|
        pixels = Array.new(width * height) { [random.rand(256), random.rand(2) * 255, random.rand(256), alphas.sample(random: random)] }
        overlap = ->(source, target, position) { (0...source).filter_map { |index| ([(index + 1r) * target, (position + 1r) * source].min - [index * target, position * source].max).then { |part| [index, part] if part.positive? } } }
        expected = rows.times.to_a.product(columns.times.to_a).map do |y, x|
          parts = overlap.call(height, rows, y).product(overlap.call(width, columns, x)).map { |(b, down), (a, right)| [pixels[b * width + a], down * right] }
          alpha = parts.sum { |pixel, part| pixel[3] * part }
          next [0, 0, 0, 0] if alpha.zero?

          [*(0..2).map { |channel| parts.sum { |pixel, part| pixel[channel] * pixel[3] * part } / alpha }, alpha / (width * height)]
        end
        scaled, *size = Termvas::Scaler.area(pixels.flatten.pack("C*"), width, height, columns, rows)
        errors = scaled.bytes.zip(expected.flatten).map { |value, mean| value - mean }

        expect(size).to eq([columns, rows])
        if alphas.one?
          expect(errors.map(&:abs).max).to be <= 1
          expect(errors.sum.fdiv(errors.length)).to be_between(-0.12, 0.12)
        else
          expect(errors.map(&:abs).max).to be <= 0.5
        end
      end
      nearest = rows.times.flat_map { |y| columns.times.map { |x| y * height / rows * width + x * width / columns } }
      expect(Termvas::Scaler.nearest([*0...width * height].pack("N*"), width, height, columns, rows).first.unpack("N*")).to eq(nearest)
    end
    expect { Termvas::Scaler.area(5, 1, 1, 2, 2) }.to raise_error(ArgumentError, "pixel buffer must be a String")
    expect(Termvas::Scaler.nearest("abcdefgh", 2.0, 1.0, 4, "1")).to eq(["abcdabcdefghefgh", 4, 1])
  end

  describe "on the screen" do
    # Shows the output of an encoder like a terminal. A character has the shape of its pixels, and "default" stands for the colors of the terminal.
    def show(output, screen = {})
      row = column = 0
      front = back = "default"
      output.dup.force_encoding("UTF-8").scan(/\e\[([\d;]*)([A-Za-z])|(\r\n)|(.)/m) do |parameters, final, line, character|
        case final
        when "H" then row = column = 0
        when "C" then column += parameters.to_i
        when "m"
          front = back = "default" if parameters == "0"
          front = parameters.delete_prefix("38;") if parameters.start_with?("38;")
          back = parameters.delete_prefix("48;") if parameters.start_with?("48;")
        end
        (row += 1) && column = 0 if line
        next unless character

        bits = " ▘▝▀▖▌▞▛▗▚▐▜▄▙▟█".index(character)
        screen[[row, column]] = Array.new(4) { |bit| bits[bit] == 1 ? front : back }
        column += 1
      end
      expect([front, back]).to eq(%w[default default])
      screen
    end

    # The two or four pixels of each character from its top left to its bottom right.
    def cells(pixels, width, height, columns)
      (0...height).step(2).to_a.product((0...width).step(columns).to_a).to_h do |y, x|
        [[y / 2, x / columns], [y, y + 1].flat_map { |b| Array.new(2) { |index| yield(pixels[b * width + x + index % columns] || [0, 0, 0, 0]) } }]
      end
    end

    def over(pixel, background)
      pixel.first(3).zip(background).map { |channel, behind| ((channel * pixel[3] + behind * (255 - pixel[3])) / 255r).round }
    end

    # The squared distance to the nearest color of the xterm palette, whose first 16 colors a user can change.
    let(:xterm) { [0, 95, 135, 175, 215, 255].repeated_permutation(3).to_a + Array.new(24) { |index| [8 + index * 10] * 3 } }

    def distance(left, right) = left.zip(right).sum { |a, b| (a - b)**2 }

    it "draws every frame over the one before, with 24-bit and with palette colors" do
      random = Random.new(9)
      nearest = Hash.new { |cache, color| cache[color] = xterm.map { |entry| distance(color, entry) }.min }
      { Termvas::Encoders::Blocks => 1, Termvas::Encoders::Quadrants => 2 }.each do |encoder, columns|
        [[8, 6], [2, 2], [12, 4], *([[7, 5]] if columns == 1)].each do |width, height|
          colors = Array.new(3) { Array.new(3) { random.rand(256) } + [[0, 255, 255, 99].sample(random: random)] }
          background = Array.new(3) { random.rand(256) }
          screens = [{}, {}]
          before = nil
          6.times do
            pixels = Array.new(width * height) { colors.sample(random: random) }
            # Quadrants have two colors, so every character gets the pixels of two.
            (0...height).step(2) { |y| (0...width).step(2) { |x| pair = colors.sample(2, random: random); [0, 1, width, width + 1].each { |place| pixels[y * width + x + place] = pair.sample(random: random) } } } if columns == 2
            pixels = pixels.zip(before).map { |now, old| random.rand(3).zero? ? now : old } if before && columns == 1
            pixels[0, width * 2] = before[0, width * 2] if before && random.rand(2).zero?
            bytes, previous = [pixels, before].map { |frame| frame&.flatten&.pack("C*") }
            true_color, palette = [true, false].zip(screens).map { |full, screen| show(encoder.encode(bytes, width, height, previous: previous, truecolor: full, background: background), screen) }

            expect(true_color).to eq(cells(pixels, width, height, columns) { |pixel| "2;#{over(pixel, background).join(";")}" })
            distances = palette.transform_values { |shown| shown.map { |color| xterm[color.delete_prefix("5;").to_i - 16] } }.flat_map do |place, shown|
              cells(pixels, width, height, columns) { |pixel| over(pixel, background) }[place].zip(shown).map { |wanted, drawn| [distance(wanted, drawn), nearest[wanted]] }
            end
            expect(distances.map(&:first)).to eq(distances.map(&:last))
            before = pixels
          end
        end
      end
    end

    it "draws a row again when only another row stayed the same" do
      red, blue = [255, 0, 0, 255], [0, 0, 255, 255]
      frame = ->(*rows) { rows.flat_map { |color| [color] * 8 }.flatten.pack("C*") }
      [[[red] * 5, [red] * 4 + [blue]], [[blue] * 4 + [red], [blue] * 5]].each do |before, now|
        [Termvas::Encoders::Blocks, Termvas::Encoders::Quadrants].each do |encoder|
          output = encoder.encode(frame.call(*now), 4, 10, previous: frame.call(*before), truecolor: true)
          expect(show(output).keys.map(&:first).uniq).to eq([4])
        end
      end
    end

    it "moves over characters that did not change, and keeps colors that are set" do
      red, blue, black, white = [255, 0, 0, 255], [0, 0, 255, 255], [0, 0, 0, 255], [255] * 4
      pack = ->(*pixels) { pixels.flatten.pack("C*") }
      expect(Termvas::Encoders::Blocks.encode(pack.call(red, red, blue), 3, 1, previous: pack.call(red, red, red), truecolor: true)).to eq("\e[H\e[2C\e[38;2;0;0;255m\e[48;2;0;0;0m▀\e[0m\r\n")

      # The second character needs one new color each time, with the opposite shape.
      { [blue, black] => "\e[38;2;0;0;0m▄", [red, white] => "\e[48;2;255;255;255m▀" }.each do |(top, bottom), second|
        output = Termvas::Encoders::Quadrants.encode(pack.call([red, red, top, top], [blue, blue, bottom, bottom]), 4, 2, truecolor: true)
        expect(output).to eq("\e[H\e[38;2;255;0;0m\e[48;2;0;0;255m▀#{second}\e[0m\r\n")
      end
    end

    it "tells pixels apart that differ by one level, and draws an almost opaque pixel over the background" do
      near = [10, 11, 11, 10].flat_map { |level| [0, level, 0, 255] }.pack("C*")
      expect(show(Termvas::Encoders::Quadrants.encode(near, 2, 2, truecolor: true)).values).to eq([%w[2;0;10;0 2;0;11;0 2;0;11;0 2;0;10;0]])
      black = [0, 0, 0, 254].pack("C*") * 4
      expect(show(Termvas::Encoders::Quadrants.encode(black, 2, 2, truecolor: true, background: [255] * 3)).values.flatten.uniq).to eq(["2;1;1;1"])
    end

    it "takes the nearest color of the xterm palette for every color" do
      random = Random.new(10)
      colors = Array.new(600) { |index| index.even? ? Array.new(3) { random.rand(256) } : Array.new(3) { (index * 255 / 599 + random.rand(-6..6)).clamp(0, 255) } }
      colors.each do |color|
        shown = xterm[Termvas::Encoders::Blocks.palette_index([*color, 255].pack("C*").unpack1("N")) - 16]
        expect(distance(shown, color)).to eq(xterm.map { |entry| distance(entry, color) }.min), color.inspect
      end
    end

    it "gives the four pixels of a character with more colors the two groups of the channel that varies most" do
      random = Random.new(11)
      60.times do
        pixels = Array.new(4) { Array.new(3) { random.rand(256) } }
        channel = (0..2).max_by { |index| pixels.map { |pixel| pixel[index] }.minmax.then { |low, high| high - low } }
        low, high = pixels.map { |pixel| pixel[channel] }.minmax
        groups = pixels.group_by { |pixel| pixel[channel] * 2 > low + high }.transform_values { |group| group.transpose.map { |values| (values.sum.fdiv(group.length)).round(half: :up) } }
        output = Termvas::Encoders::Quadrants.encode(pixels.map { |pixel| [*pixel, 255] }.flatten.pack("C*"), 2, 2, truecolor: true)

        expect(show(output).values).to eq([pixels.map { |pixel| "2;#{groups[pixel[channel] * 2 > low + high].join(";")}" }])
      end
      [[1, 2], [2, 1]].each { |size| expect { Termvas::Encoders::Quadrants.encode("\0" * 8, *size) }.to raise_error(ArgumentError, "width and height must be even") }
    end

    # Returns the palette in percent and the palette index of each pixel.
    def read_sixel(output)
      width, height = output[/\A\ePq"1;1;(\d+;\d+)/, 1].split(";").map(&:to_i)
      body = output.sub(/\A\ePq"1;1;\d+;\d+/, "").delete_suffix("\e\\")
      palette = body.scan(/#(\d+);2;(\d+);(\d+);(\d+)/).to_h { |index, *color| [index.to_i, color.map(&:to_i)] }
      pixels = Array.new(width * height)
      body.gsub(/#\d+;2;\d+;\d+;\d+/, "").split("-", -1).each_with_index do |band, top|
        color = x = 0
        band.scan(/#(\d+)|(\$)|!(\d+)(.)|(.)/) do |index, start, count, repeated, single|
          color = index.to_i if index
          x = 0 if index || start
          next unless repeated || single

          (count || 1).to_i.times do
            6.times { |bit| pixels[(top * 6 + bit) * width + x] = color if ((repeated || single).ord - 63)[bit] == 1 }
            x += 1
          end
        end
      end
      [palette, pixels, height]
    end

    it "draws Sixel images with the nearest color of the palette, and reuses bands of the frame before" do
      random = Random.new(12)
      percent = ->(color) { color.map { |channel| channel * 100 / 255 } }
      fixed = [0, 51, 102, 153, 204, 255].repeated_permutation(3).to_a + Array.new(40) { |index| [index * 255 / 39] * 3 }
      own = Array.new(9) { Array.new(3) { random.rand(256) } }
      bands = {}
      [[20, 13, nil], [20, 13, own], [3, 6, nil], [41, 1, own], [20, 13, nil]].each do |width, height, palette|
        # Some rows repeat a color, which Sixel shortens, and some grays are close to a color of the cube.
        pixels = Array.new(height) { |y| y % 3 == 0 ? [[random.rand(256)] * 3 + [255]] * width : Array.new(width) { Array.new(3) { random.rand(256) } + [[255, 128].sample(random: random)] } }.flatten(1)
        options = palette ? { palette: palette } : { bands: bands }
        output = Termvas::Encoders::Sixel.encode(pixels.flatten.pack("C*"), width, height, background: [10, 200, 30], **options)
        expect(Termvas::Encoders::Sixel.encode(pixels.flatten.pack("C*"), width, height, background: [10, 200, 30], **options)).to eq(output)
        defined_colors, drawn, = read_sixel(output)

        expect(defined_colors.keys).to eq(drawn.uniq.sort)
        choices = palette || fixed
        expect(defined_colors).to eq(defined_colors.keys.to_h { |index| [index, percent.call(choices[index])] })
        wanted = pixels.map { |pixel| over(pixel, [10, 200, 30]) }
        # The fixed grays are whole numbers, so a gray can be one level farther away than the nearest.
        errors = drawn.zip(wanted).map { |index, color| distance(choices[index], color) - choices.map { |entry| distance(entry, color) }.min }
        expect(errors.max).to be <= (palette ? 0 : 24)
        expect(errors.count(&:zero?)).to be > errors.length * 0.9
      end
      grays = Array.new(256) { |level| [level] * 3 }
      _, drawn, = read_sixel(Termvas::Encoders::Sixel.encode(grays.flat_map { |gray| [*gray, 255] }.pack("C*"), 256, 1))
      # A gray of the palette is taken only when no color of the cube is closer.
      expect(drawn.first(256).zip(grays).select { |index, gray| distance(fixed[index], gray) > fixed.first(216).map { |color| distance(color, gray) }.min }).to eq([])
      # These are nearly as close to a gray as to a color of the cube.
      between = [[72, 115, 75], [77, 105, 117], [77, 120, 102], [78, 95, 126], [25, 75, 78], [48, 75, 87], [53, 90, 78], [58, 65, 87]]
      _, drawn, = read_sixel(Termvas::Encoders::Sixel.encode(between.flat_map { |color| [*color, 255] }.pack("C*"), between.length, 1))
      expect(drawn.first(between.length).zip(between).map { |index, color| distance(fixed[index], color) }).to eq(between.map { |color| fixed.map { |entry| distance(entry, color) }.min })
      many = Array.new(256) { |index| [index, 255 - index, index / 2, 255] }.flatten.pack("C*")
      expect(read_sixel(Termvas::Encoders::Sixel.encode(many, 16, 16, quantize: :median_cut)).first.length).to eq(256)
      expect { Termvas::Encoders::Sixel.encode("\0" * 4, 1, 1, quantize: :other) }.to raise_error(ArgumentError, "unsupported Sixel quantizer: other; use :fixed or :median_cut")
      expect { Termvas::Encoders::Sixel.encode("\0" * 4, 1, 1, quantize: "median_cut", palette: own) }.to raise_error(ArgumentError, "palette cannot be combined with median cut")
    end

    it "sends images to Kitty in parts of 4096 characters, compressed or not" do
      noise = Random.new(13).bytes(4 * 60 * 40)
      { { id: 7 } => [noise, 60, 40], { compress: false } => [noise, 60, 40], { compress: true, remote: true } => [noise[0, 16], 2, 2], { compress: false, id: 9 } => [noise[0, 3072], 32, 24] }.each do |options, (bytes, width, height)|
        parts = Termvas::Encoders::Kitty.encode(bytes, width, height, **options).scan(/\e_G([^;]*);([^\e]*)\e\\/)
        controls = parts.map { |control, _| control.split(",").to_h { |pair| pair.split("=") } }
        compressed = options.fetch(:compress, true)
        expect(controls.first).to eq({ "a" => "T", "f" => "32", "s" => width.to_s, "v" => height.to_s, "i" => options.fetch(:id, 1).to_s, "q" => "2", "m" => parts.one? ? "0" : "1", **(compressed ? { "o" => "z" } : {}) })
        expect(controls.drop(1)).to eq(Array.new(parts.length - 1) { |index| { "q" => "2", "m" => index == parts.length - 2 ? "0" : "1" } })
        expect(parts.map { |_, data| data.length }.then { |*others, last| others.uniq - [4096] + [last].select { |length| length > 4096 } }).to eq([])
        data = parts.map(&:last).join.unpack1("m0")
        expect(compressed ? Zlib::Inflate.inflate(data) : data).to eq(bytes)
      end
      expect(Termvas::Encoders::ITerm2.encode("png", width: 3, height: 4)).to eq("\e[H\e]1337;File=inline=1;width=3px;height=4px;preserveAspectRatio=1:cG5n\a")
    end
  end

  it "applies contain when fit is provided as a string" do
    input = Struct.new(:winsize) do
      def read_nonblock(_size, exception:) = nil
      def tty? = false
    end.new([2, 4])
    output = StringIO.new
    backend = Termvas::Backend.new(8, 8, protocol: :blocks, fit: "contain", max_fps: nil,
                                   output: output, input: input, alt_screen: false)
    backend.set_pixels(Array.new(8 * 8 * 4, 255).pack("C*"))

    expect(backend.instance_variable_get(:@previous_size)).to eq([4, 4])
  ensure
    backend&.close
  end

  it "rejects an unknown fit mode" do
    expect do
      Termvas::Backend.new(1, 1, protocol: :blocks, fit: :stretch, output: StringIO.new, input: StringIO.new, alt_screen: false)
    end.to raise_error(ArgumentError, /fit/)
  end

  it "rejects a non-finite frame limit" do
    expect do
      Termvas::Backend.new(1, 1, protocol: :blocks, max_fps: Float::INFINITY,
                           output: StringIO.new, input: StringIO.new, alt_screen: false)
    end.to raise_error(ArgumentError, /max_fps/)
  end

  it "parses split arrow and mouse sequences" do
    parser = Termvas::InputParser.new

    expect(parser.feed("\e[")).to eq([])
    expect(parser.feed("A").first[:key]).to eq(:up)
    event = parser.feed("\e[<0;4;5M").first
    expect(event).to include(type: :mouse_press, x: 3, y: 4)
  end

  it "parses CSI modifiers, wheel events, and mouse motion" do
    parser = Termvas::InputParser.new

    expect(parser.feed("\e[1;5A").first).to include(type: :key_press, key: :up, modifiers: [:control])
    expect(parser.feed("\e[<64;4;5M").first).to include(type: :scroll, dx: 0.0, dy: 1.0, modifiers: [])
    expect(parser.feed("\e[<52;4;5M").first).to include(type: :mouse_move, button: 0, modifiers: [:shift, :control])
    expect(parser.feed("\e[3~").first[:key]).to eq(:delete)
  end

  it "continues reading keys after unsupported CSI sequences" do
    parser = Termvas::InputParser.new
    expect(parser.feed("\e[?")).to eq([])
    expect(parser.feed("25lx")).to eq([{ type: :key_press, key: :x, char: "x" }])
    expect(parser.feed("\e[<0;2;3Xy")).to eq([{ type: :key_press, key: :y, char: "y" }])
  end

  it "keeps reading keys after an interrupted control sequence" do
    parser = Termvas::InputParser.new

    expect(parser.feed("\e[")).to eq([])
    expect(parser.feed("\x03").map { |event| event[:key] }).to eq([:close])
    expect(parser.feed("\eO\x03").map { |event| event[:key] }).to eq(%i[O close])
  end

  it "parses application-mode arrows and function keys" do
    keys = Termvas::InputParser.new.feed("\eOA\eOH\eOP\e[15~\e[24~\e[1;2P")

    expect(keys.map { |event| event[:key] }).to eq(%i[up home f1 f5 f12 f1])
    expect(keys.last[:modifiers]).to eq([:shift])
  end

  describe "each key" do
    def press(bytes) = Termvas::InputParser.new.feed(bytes)

    it "has a name for the codes of xterm, VT220, and rxvt" do
      letters = { "A" => :up, "B" => :down, "C" => :right, "D" => :left, "H" => :home, "F" => :end, "P" => :f1, "Q" => :f2, "R" => :f3, "S" => :f4 }
      numbers = { 1 => :home, 2 => :insert, 3 => :delete, 4 => :end, 5 => :page_up, 6 => :page_down, 7 => :home, 8 => :end, 11 => :f1, 12 => :f2, 13 => :f3, 14 => :f4, 15 => :f5,
                  17 => :f6, 18 => :f7, 19 => :f8, 20 => :f9, 21 => :f10, 23 => :f11, 24 => :f12, 9 => :unknown, 16 => :unknown, 22 => :unknown, 25 => :unknown }
      letters.each { |letter, key| ["\e[", "\eO"].each { |start| expect(press("#{start}#{letter}")).to eq([{ type: :key_press, key: key }]) } }
      numbers.each { |number, key| expect(press("\e[#{number}~")).to eq([{ type: :key_press, key: key }]) }
      expect(press("\e[Z")).to eq([{ type: :key_press, key: :tab, modifiers: [:shift] }])
      expect(press("\e[E\eOM")).to eq([{ type: :key_press, key: :E }, { type: :key_press, key: :M }])
    end

    it "names its modifiers" do
      8.times do |bits|
        names = %i[shift alt control].each_with_index.filter_map { |name, index| name if bits[index] == 1 }
        expected = names.empty? ? {} : { modifiers: names }
        expect(press("\e[1;#{bits + 1}A")).to eq([{ type: :key_press, key: :up, **expected }])
        expect(press("\e[5;#{bits + 1}~")).to eq([{ type: :key_press, key: :page_up, **expected }])
        expect(press("\e[<#{bits * 4 + 2};10;20M")).to eq([{ x: 9, y: 19, modifiers: names, type: :mouse_press, button: 2, button_name: :right }])
      end
      expect(press("\e[1;0A\e[1;17A")).to eq([{ type: :key_press, key: :up }] * 2)
    end

    it "gives the characters of the keyboard and those with Control or Alt" do
      (32..126).each { |code| expect(press(code.chr)).to eq([{ type: :key_press, char: code.chr, key: code.chr.to_sym }]) }
      special = { 3 => :close, 8 => :backspace, 127 => :backspace, 9 => :tab, 10 => :enter, 13 => :enter }
      special.each { |code, key| expect(press(code.chr)).to eq([{ type: :key_press, char: code.chr, key: key }]) }
      ((1..26).to_a - special.keys).each { |code| expect(press(code.chr)).to eq([{ type: :key_press, char: code.chr, key: ("a".ord + code - 1).chr.to_sym, modifiers: [:control] }]) }
      expect([0, 28, 31, 128, 255].flat_map { |code| press(code.chr) }).to eq([])
      expect(press("\ex\e\x01\e\r")).to eq([{ type: :key_press, char: "x", key: :x, modifiers: [:alt] }, { type: :key_press, char: "\x01", key: :a, modifiers: %i[alt control] }, { type: :key_press, char: "\r", key: :enter, modifiers: [:alt] }])
      expect(press("\e\e[A")).to eq([{ type: :key_press, key: :escape }, { type: :key_press, key: :up }])
    end

    it "gives characters of two to four bytes whole, and skips bytes that belong to none" do
      characters = ["\u0080", "\u07FF", "\u0800", "\uFFFD", "\u{10000}", "\u{10FFFF}", "\u{1F980}"]
      parser = Termvas::InputParser.new
      events = characters.join.b.each_char.flat_map { |byte| parser.feed(byte) }

      expect(events).to eq(characters.map { |character| { type: :key_press, key: character.to_sym, char: character } })
      # A cut character, a continuation byte, an overlong form, a surrogate, and a byte that UTF-8 never uses.
      ["\xC3", "\xE6\x97", "\xF0\x9F\xA6", "\x80", "\xE0\x80\x80", "\xED\xA0\x80", "\xF5", "\xC1"].each do |bytes|
        expect(press(bytes.b + "a".b).map { |event| event[:key] }).to eq([:a]), bytes.inspect
      end
    end

    it "takes only a letter or a sign after the start of a VT100 key" do
      expect(press("\eO@\eO~")).to eq([{ type: :key_press, key: :"@" }, { type: :key_press, key: :"~" }])
      alt = { type: :key_press, char: "O", key: :O, modifiers: [:alt] }
      expect(press("\eO?\eO\x7F")).to eq([alt, { type: :key_press, char: "?", key: :"?" }, alt, { type: :key_press, char: "\x7F", key: :backspace }])
    end

    it "keeps no bytes that cannot start a character, or that belong to no other" do
      ["\xC1", "\xF5", ""].each do |bytes|
        parser = Termvas::InputParser.new
        expect([parser.feed(bytes), parser.flush]).to eq([[], []]), bytes.inspect
      end
      expect(press("\xC3\xA9\x80a".b).map { |event| event[:key] }).to eq(%i[é a])
      parser = Termvas::InputParser.new
      parser.feed("\e")
      expect([parser.flush, parser.feed("a")].flatten.map { |event| event[:key] }).to eq(%i[escape a])
    end

    it "knows which keys are down when the terminal reports releases" do
      parser = Termvas::InputParser.new
      parser.feed("\e[97u")
      expect(parser.held?(:a)).to be(false)
      expect(parser.feed("\e[97;1:1u\e[98;1:1u").map { |event| event.values_at(:type, :key) }).to eq([%i[key_press a], %i[key_press b]])
      expect([parser.feed("\e[I"), parser.held?(:a), parser.held?(:b)]).to eq([[{ type: :focus }], true, true])
      expect([parser.feed("\e[O"), parser.held?(:a), parser.held?(:b)]).to eq([[{ type: :blur }], false, false])
      # Text without a key has no release.
      expect(parser.feed("\e[0;;97u\e[0;;98u").map { |event| event.values_at(:type, :key) }).to eq([%i[key_press a], %i[key_press b]])
    end

    it "has a name on the keypad with the Kitty keyboard protocol" do
      characters = "0123456789./*-+".chars.map(&:to_sym) + %i[enter = ,]
      keys = characters + %i[left right up down page_up page_down home end insert delete]
      expect(keys.each_index.flat_map { |index| press("\e[#{57_399 + index}u") }.map { |event| event[:key] }).to eq(keys)
      expect([57_398, 57_427].flat_map { |code| press("\e[#{code}u") }).to eq([])
    end

    it "sends the character of the Kitty keyboard protocol only when it is one" do
      codes = { 31 => 0, 32 => 1, 126 => 1, 128 => 1, 0xD7FF => 1, 0xD800 => 0, 0xDFFF => 0, 0xE000 => 0, 0xF8FF => 0, 0xF900 => 1, 0x10FFFF => 1, 0x110000 => 0 }
      codes.each do |code, count|
        expect(press("\e[#{code}u").length).to eq(count), code.to_s
        expect(press("\e[0;;#{code}u").length).to eq(count), code.to_s
      end
      expect(press("\e[122;5u")).to eq([{ type: :key_press, char: "\x1A", key: :z, modifiers: [:control] }])
      expect(press("\e[97;6u")).to eq([{ type: :key_press, char: "\x01", key: :a, modifiers: %i[shift control] }])
      expect(press("\e[49;5u")).to eq([{ type: :key_press, char: "1", key: :"1", modifiers: [:control] }])
      expect(press("\e[97;2u\e[49:33;2u")).to eq([{ type: :key_press, char: "a", key: :a, modifiers: [:shift] }, { type: :key_press, char: "!", key: :! }])
      expect(press("\e[97;7u\e[97;8u").map { |event| event[:modifiers] }).to eq([%i[alt control], %i[shift alt control]])
      expect(press("\e[96;5u\e[123;5u").map { |event| event[:char] }).to eq(["`", "{"])
      expect(press("\e[0;;127u")).to eq([])
      [9, 17, 33].each { |modifiers| expect(press("\e[97;#{modifiers}u")).to eq([]) }
      expect(press("\e[97;65u")).to eq([{ type: :key_press, char: "a", key: :a }])
    end
  end

  it "reads the mouse in every state, and positions left of and above the window" do
    parse = ->(code, final = "M") { Termvas::InputParser.new.feed("\e[<#{code};-3;1#{final}").first }
    expect(parse.call(0)).to eq({ x: -4, y: 0, modifiers: [], type: :mouse_press, button: 0, button_name: :left })
    expect(parse.call(1, "m")).to eq({ x: -4, y: 0, modifiers: [], type: :mouse_release, button: 1, button_name: :middle })
    expect(parse.call(129)).to eq({ x: -4, y: 0, modifiers: [], type: :mouse_press, button: 9, button_name: nil })
    expect(parse.call(35)).to eq({ x: -4, y: 0, modifiers: [], type: :mouse_move, button: 3 })
    expect([64, 65, 66, 67].map { |code| parse.call(code).values_at(:type, :dx, :dy) }).to eq([[:scroll, 0.0, 1.0], [:scroll, 0.0, -1.0], [:scroll, 1.0, 0.0], [:scroll, -1.0, 0.0]])
  end

  it "reads the same events however the input is split" do
    bytes = "a\e[<0;-3;12M\e[1;5A\eOP\e[97:65;2;65u\e[200~x\r\ny\e[201~\u65E5\e[?25l\e[I\e[3~\e[<35;4;5m\e[O\e[?1016;1$y\e[<0;7;8mz".b
    whole = Termvas::InputParser.new.feed(bytes)
    expect(whole.map { |event| event[:type] }).to eq(%i[key_press mouse_press key_press key_press key_press paste key_press focus key_press mouse_move blur mouse_release key_press])
    expect(whole[-2]).to eq({ x: 6, y: 7, modifiers: [], pixels: true, type: :mouse_release, button: 0, button_name: :left })
    (1..9).each do |size|
      parser = Termvas::InputParser.new
      expect(bytes.scan(/.{1,#{size}}/mn).flat_map { |part| parser.feed(part) }).to eq(whole), "in parts of #{size}"
    end
  end

  it "separates horizontal wheel steps and extra buttons" do
    events = Termvas::InputParser.new.feed("\e[<66;1;1M\e[<67;1;1M\e[<128;1;1M")

    expect(events[0]).to include(type: :scroll, dx: 1.0, dy: 0.0)
    expect(events[1]).to include(type: :scroll, dx: -1.0, dy: 0.0)
    expect(events[2]).to include(type: :mouse_press, button: 8)
  end

  it "names the mouse buttons as RBGL does" do
    names = [0, 1, 2, 128].flat_map do |code|
      Termvas::InputParser.new.feed("\e[<#{code};1;1M\e[<#{code};1;1m").map { |event| event.fetch(:button_name) }
    end

    expect(names).to eq([:left, :left, :middle, :middle, :right, :right, nil, nil])
  end

  it "gives keys from the Kitty keyboard protocol the events that they have in other terminals" do
    pairs = {
      "\e[97;;97u" => "a", "\e[97:65;2;65u" => "A", "\e[97;65;65u" => "A", "\e[32;;32u" => " ", "\e[97;5u" => "\x01",
      "\e[120;3u" => "\ex", "\e[120:88;4u" => "\eX", "\e[229;3;229u" => "\e\u00E5", "\e[97;3;229u" => "\u00E5", "\e[0;;26085:26412u" => "日本",
      "\e[13u" => "\r", "\e[9u" => "\t", "\e[127u" => "\x7F", "\e[57404;129;53u" => "5", "\e[57414u" => "\r", "\e[57417u" => "\e[D"
    }
    pairs.each do |protocol, bytes|
      expect(Termvas::InputParser.new.feed(protocol)).to eq(Termvas::InputParser.new.feed(bytes)), protocol.inspect
    end
    expect(Termvas::InputParser.new.feed("\e[27u")).to eq([{ type: :key_press, key: :escape }])
    expect(Termvas::InputParser.new.feed("\e[99;5u").first[:key]).to eq(:close)
    expect(Termvas::InputParser.new.feed("\e[104;5u").first).to include(key: :h, modifiers: [:control])
  end

  it "ignores keys that send nothing without the Kitty keyboard protocol, and damaged codes" do
    ["\e[57441;2u", "\e[57441;1:3u", "\e[97;9u", "\e[55296u", "\e[99999999u", "\e[u", "\e[0u"].each do |sequence|
      expect(Termvas::InputParser.new.feed("#{sequence}b").map { |event| event[:key] }).to eq([:b]), sequence.inspect
    end
  end

  it "releases the key that was pressed when Shift changes in between" do
    parser = Termvas::InputParser.new
    expect(parser.feed("\e[97:65;2;65u").first).to include(type: :key_press, key: :A)
    expect(parser.held?(:A)).to be(true)
    expect(parser.feed("\e[97;1:3u")).to eq([{ type: :key_release, key: :A }])
    expect(parser.held?(:A)).to be(false)

    parser.feed("\e[97;;97u")
    expect(parser.feed("\e[97:65;2:2;65u").map { |event| event.values_at(:type, :key) }).to eq([%i[key_release a], %i[key_press A]])
  end

  it "holds a key until the terminal reports its release" do
    backend, input = backend_with_input
    input << "\e[1;1:2D" << "\e[97;;97u"
    expect(backend.poll_events.map(&:type)).to eq(%i[key_press key_press])
    now(1)
    expect(backend.poll_events).to eq([])

    input << "\e[1;1:3D"
    expect(backend.poll_events).to eq([{ type: :key_release, key: :left }])

    input << "\e[O"
    expect(backend.poll_events).to eq([{ type: :blur }])
    now(2)
    expect(backend.poll_events).to eq([])
  end

  it "holds the first key when the terminal answers that it reports releases" do
    { "\e[?31u" => [], "\e[?1u" => [{ type: :key_release, key: :left }] }.each do |answer, events|
      backend, input = backend_with_input
      input << answer << "\e[D"
      expect(backend.poll_events).to eq([{ type: :key_press, key: :left }])
      now(1)
      expect(backend.poll_events).to eq(events)
    end
  end

  it "releases a key when its repeats stop in a terminal that does not report releases" do
    backend, input = backend_with_input
    [0, 0.1, 0.2, 0.3].each do |time|
      now(time)
      input << "\e[D"
      expect(backend.poll_events).to eq([{ type: :key_press, key: :left }])
    end
    now(0.4)
    expect(backend.poll_events).to eq([])
    now(0.5)
    expect(backend.poll_events).to eq([{ type: :key_release, key: :left }])
    now(2)
    expect(backend.poll_events).to eq([])
  end

  def backend_with_input
    now(0)
    input = Object.new
    pending = []
    input.define_singleton_method(:<<) { |bytes| pending << bytes and self }
    input.define_singleton_method(:read_nonblock) { |*, **| pending.empty? ? :wait_readable : pending.shift(pending.length).join }
    [Termvas::Backend.new(4, 4, protocol: :blocks, output: StringIO.new, input: input, alt_screen: false), input]
  end

  def now(time)
    allow(Process).to receive(:clock_gettime).and_return(time)
  end

  describe "pasted text" do
    it "arrives as one event, however its bytes are split" do
      bytes = "a\e[200~two\r\nlin\xC3\xA9s\r\e[A\x03\e[201~b".b
      events = [{ type: :paste, text: "two\nlin\u00E9s\n\e[A\x03" }]

      [1, 2, 7, bytes.bytesize].each do |size|
        parser = Termvas::InputParser.new
        parsed = bytes.scan(/.{1,#{size}}/mn).flat_map { |part| parser.feed(part) }
        expect(parsed.map { |event| event[:key] }).to eq([:a, nil, :b])
        expect(parsed[1, 1]).to eq(events)
      end
      expect(Termvas::InputParser.new.feed("\e[200~\xFF\e[201~\e[200~\e[201~\e[201~")).to eq([{ type: :paste, text: "\uFFFD" }])
    end

    it "reaches the program as the shortcut of the clipboard" do
      backend, input = backend_with_input
      input << "\e[200~quit\rnow\e[201~"

      expect(backend.poll_events).to eq([{ type: :key_press, key: :v, char: "quit\nnow", modifiers: [:control] }])
      expect(backend.clipboard_text).to eq("quit\nnow")
    end

    it "types a single character" do
      backend, input = backend_with_input
      input << "\e[200~x\e[201~"

      expect(backend.poll_events).to eq([{ type: :key_press, key: :x, char: "x" }])
    end

    it "does not hide later input when its end is lost" do
      backend, input = backend_with_input
      input << "\e[200~lost"
      expect(backend.poll_events).to eq([])
      now(0.5)
      expect(backend.poll_events).to eq([])
      now(1.1)
      expect(backend.poll_events.map { |event| event[:char] }).to eq(["lost"])
      input << "\x03"
      expect(backend.poll_events.map { |event| event[:key] }).to eq([:close])
    end

    it "is marked by the terminal while the program runs" do
      PTY.open do |_master, slave|
        output = StringIO.new
        Termvas::Terminal.new(input: slave, output: output, pastes: true).open.close
        expect(output.string.scan(/\e\[\?2004[hl]/)).to eq(["\e[?2004h", "\e[?2004l"])
      end
    end

    it "is shared with the terminal when the program copies" do
      output = StringIO.new
      backend = Termvas::Backend.new(4, 4, protocol: :blocks, output: output, input: StringIO.new, alt_screen: false)
      expect(backend.clipboard_text).to be_nil
      backend.clipboard_text = "é\n"

      expect(output.string).to end_with("\e]52;c;w6kK\a")
      expect(backend.clipboard_text).to eq("é\n")
    end
  end

  it "asks for key releases on the alternate screen and stops before leaving it" do
    PTY.open do |_master, slave|
      output = StringIO.new
      Termvas::Terminal.new(input: slave, output: output, key_releases: true).open.close
      expect(output.string.scan(/\e\[(?:\?1049[hl]|\?1004[hl]|[<>]\d*u)/)).to eq(["\e[?1049h", "\e[>31u", "\e[?1004h", "\e[?1004l", "\e[<u", "\e[?1049l"])

      output = StringIO.new
      Termvas::Terminal.new(input: slave, output: output).open.close
      expect(output.string).not_to match(/\e\[[<>]\d*u|1004/)
    end
  end

  it "parses UTF-8 text split across reads" do
    parser = Termvas::InputParser.new
    first, second = "あé😀".b.unpack("a2a*")

    expect(parser.feed(first)).to eq([])
    expect(parser.feed(second).map { |event| event[:char] }).to eq(%w[あ é 😀])
    expect(parser.feed("\xE3\xFFx".b).map { |event| event[:char] }).to eq(["x"])
  end

  it "reports control and alt modifiers on characters" do
    events = Termvas::InputParser.new.feed("\x01\ex\e\e[A")

    expect(events[0]).to include(key: :a, modifiers: [:control])
    expect(events[1]).to include(key: :x, char: "x", modifiers: [:alt])
    expect(events.drop(2).map { |event| event[:key] }).to eq(%i[escape up])
  end

  it "delivers a lone escape key without waiting for another key" do
    backend = Termvas::Backend.new(1, 1, protocol: :blocks, output: StringIO.new, input: StringIO.new("\e"), alt_screen: false)
    events = []
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    while events.empty? && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      events = backend.poll_events
      sleep 0.01
    end

    expect(events.map { |event| event[:key] }).to eq([:escape])
  ensure
    backend&.close
  end

  it "maps terminal mouse cells into the displayed image" do
    input = Class.new do
      def initialize
        @bytes = "\e[<0;2;1M\e[<0;5;1M"
      end
      def winsize = [2, 4]
      def read_nonblock(_size, exception:) = @bytes.tap { @bytes = nil }
      def tty? = false
    end.new
    output = StringIO.new
    backend = Termvas::Backend.new(4, 2, protocol: :blocks, max_fps: nil, output: output, input: input, alt_screen: false)
    backend.set_pixels([255, 255, 255, 255].pack("C4") * 8)

    expect(backend.poll_events).to eq([{ type: :mouse_press, x: 1.0, y: 0.0, button: 0, button_name: :left, modifiers: [] }])
  ensure
    backend&.close
  end

  it "reads terminal size in columns and rows" do
    input = Struct.new(:winsize).new([24, 80])

    expect(Termvas::Terminal.new(input: input, alt_screen: false).size).to eq([80, 24])
  end

  it "falls back to a default size when input is not a terminal" do
    socket, peer = UNIXSocket.pair

    expect(Termvas::Terminal.new(input: socket, env: {}).size).to eq([80, 24])
  ensure
    socket&.close
    peer&.close
  end

  it "leaves the terminal to the parent when a forked process ends" do
    skip "needs fork" unless Process.respond_to?(:fork)

    script = <<~RUBY
      terminal = Termvas::Terminal.new(input: File.open(File::NULL)).open
      Process.wait(fork { exit })
      terminal.write("still open")
      terminal.close
    RUBY
    output, status = Open3.capture2(Gem.ruby, "-I#{File.expand_path("../lib", __dir__)}", "-rtermvas", "-e", script)
    expect(status).to be_success
    expect(output).to end_with("\e[?25lstill open\e[0m\e[?25h\e[?1049l")
  end

  it "stops looped playback on Ctrl-C" do
    root = File.expand_path("..", __dir__)
    Dir.mktmpdir do |directory|
      path = File.join(directory, "frame.png")
      File.binwrite(path, Tessel::PNG.encode(Tessel::Image.new(2, 2)))
      command = [Gem.ruby, "-I#{root}/lib", "#{root}/exe/termvas", "play", path, "--loop", "--protocol", "blocks"]
      PTY.spawn(*command) do |output, input, pid|
        Timeout.timeout(20) do
          screen = +""
          screen << output.readpartial(4096) until screen.include?("\e[48;")
          input.write("\x03")
          _, status = Process.wait2(pid)
          expect(status.exitstatus).to eq(0)
        end
      rescue Timeout::Error
        Process.kill(:KILL, pid)
        raise
      end
    end
  end

  it "plays the images that follow each other in the standard input" do
    root = File.expand_path("..", __dir__)
    images = [40, 80, 120].map { |red| Tessel::Image.new(2, 2, fill: [red, 0, 0]) }
    ppm = images.map { |image| Tessel::PPM.encode(image) }
    ppm[1] = ppm[1].sub("\n", "\n# a comment with 12 34\n")
    play = lambda do |input, *options|
      output, error, status = Open3.capture3(Gem.ruby, "-I#{root}/lib", "#{root}/exe/termvas", "play", "-", "--protocol", "blocks", *options, stdin_data: input, binmode: true)
      [output.scan(/48;2;(\d+);0;0/).flatten.map(&:to_i).uniq, error, status.success?]
    end

    # A busy computer skips images that are late.
    expect(play.call(ppm.join, "--fps", "4")).to eq([[40, 80, 120], "", true])
    expect(play.call(images.map { |image| Tessel::PNG.encode(image) }.join, "--fps", "4")).to eq([[40, 80, 120], "", true])
    expect(play.call(ppm.join[0...-1], "--fps", "4")).to eq([[40, 80], "termvas: standard input: the last image is incomplete\n", false])
    expect(play.call("")).to eq([[], "termvas: standard input: no images\n", false])
    expect(play.call("P6 99999999999 99999999999 255\n")).to eq([[], "termvas: standard input: an image is too large\n", false])
    expect(play.call("P6 0 0 255\n")[1]).to eq("termvas: standard input: invalid PPM dimensions\n")
    expect(play.call("GIF89a")[1]).to include("needs PNG or PPM images")
    expect(play.call(ppm.join, "--loop")[1]).to include("no --loop")
  end

  it "reads the keys from the terminal while the standard input has images" do
    root = File.expand_path("..", __dir__)
    Dir.mktmpdir do |directory|
      path = File.join(directory, "frames.ppm")
      File.binwrite(path, Tessel::PPM.encode(Tessel::Image.new(2, 2, fill: "#280000")) * 500)
      PTY.spawn("#{[Gem.ruby, "-I#{root}/lib", "#{root}/exe/termvas", "play", "-", "--fps", "5", "--protocol", "blocks"].shelljoin} < #{path.shellescape}") do |output, input, pid|
        Timeout.timeout(20) do
          screen = +""
          screen << output.readpartial(4096) until screen.include?("\e[48;")
          input.write("q")
          # The program waits until the terminal has shown everything.
          begin
            output.readpartial(4096) while true
          rescue EOFError, Errno::EIO
            _, status = Process.wait2(pid)
          end
          expect(status.exitstatus).to eq(0)
        end
      rescue Timeout::Error
        Process.kill(:KILL, pid)
        raise
      end
    end
  end

  it "pauses playback, shows single frames, and quits" do
    root = File.expand_path("..", __dir__)
    Dir.mktmpdir do |directory|
      reds = [40, 80, 120, 160]
      reds.each { |red| File.binwrite(File.join(directory, "#{red}.png"), Tessel::PNG.encode(Tessel::Image.new(2, 2, fill: [red, 0, 0, 255]))) }
      command = [Gem.ruby, "-I#{root}/lib", "#{root}/exe/termvas", "play", directory, "--loop", "--fps", "20", "--protocol", "blocks"]
      PTY.spawn({ "COLORTERM" => "truecolor" }, *command) do |output, input, pid|
        Timeout.timeout(20) do
          # The colors that appear until nothing more comes for a while, which is ten frames long.
          shown = lambda do
            screen = +""
            screen << output.readpartial(4096) while output.wait_readable(0.5)
            screen.scan(/48;2;(\d+)/).flatten.map(&:to_i)
          end
          screen = +""
          screen << output.readpartial(4096) until screen.include?("48;2;160")
          input.write(" ")
          paused = shown.call.last || screen.scan(/48;2;(\d+)/).last.first.to_i
          expect(shown.call).to eq([])

          [1, 1, -1, -1, -1].each do |step|
            input.write(step.positive? ? "\e[C" : "\e[D")
            paused = reds.rotate(step)[reds.index(paused)]
            expect(shown.call.uniq).to eq([paused])
          end

          input.write(" ")
          screen = +""
          screen << output.readpartial(4096) until reds.all? { |red| screen.include?("48;2;#{red};") }
          input.write("q")
          expect(Process.wait2(pid).last.exitstatus).to eq(0)
        end
      rescue Timeout::Error
        Process.kill(:KILL, pid)
        raise
      end
    end
  end

  it "steps back to the last frame of the file before, and stops at both ends" do
    root = File.expand_path("..", __dir__)
    Dir.mktmpdir do |directory|
      paths = [40, 80, 120].map do |red|
        File.join(directory, "#{red}.png").tap { |path| File.binwrite(path, Tessel::PNG.encode(Tessel::Image.new(2, 2, fill: [red, 0, 0, 255]))) }
      end
      command = [Gem.ruby, "-I#{root}/lib", "#{root}/exe/termvas", "play", *paths, "--fps", "0.1", "--protocol", "blocks"]
      PTY.spawn({ "COLORTERM" => "truecolor" }, *command) do |output, input, pid|
        Timeout.timeout(20) do
          screen = +""
          screen << output.readpartial(4096) until screen.include?("48;2;40")
          shown = %w[C C C D D D].map do |key|
            input.write("\e[#{key}")
            screen = +""
            screen << output.readpartial(4096) while output.wait_readable(0.4)
            screen[/48;2;(\d+)/, 1]&.to_i
          end
          expect(shown).to eq([80, 120, nil, 80, 40, nil])
          input.write("q")
          expect(Process.wait2(pid).last.exitstatus).to eq(0)
        end
      rescue Timeout::Error
        Process.kill(:KILL, pid)
        raise
      end
    end
  end

  it "prints an inline image below the existing text" do
    output = StringIO.new
    input = Struct.new(:winsize).new([4, 4])
    backend = Termvas::Backend.new(2, 8, protocol: :blocks, max_fps: nil, inline: true, output: output, input: input)
    white = "\xFF".b * 64
    backend.set_pixels(white)
    first = output.string.dup
    backend.set_pixels("\0".b * 64)
    backend.close

    expect(first).to start_with("\r\n\n\e[2A\e7\e8\e[48;2;255")
    expect(first).to end_with("\e8\e[2B")
    expect(output.string.delete_prefix(first)).to match(/\A\e8\e\[48;2;0;0;0m.*\e8\e\[2B\z/m)
  end

  it "keeps earlier inline Kitty images" do
    identifiers = Array.new(2) do
      output = StringIO.new
      backend = Termvas::Backend.new(1, 1, protocol: :kitty, tmux: false, inline: true, output: output, input: StringIO.new)
      backend.set_pixels("\0".b * 4)
      output.string[/i=(\d+)/, 1]
    end

    expect(identifiers.uniq.length).to eq(2)
  end

  it "reads the terminal size from the output when the input is redirected" do
    PTY.open do |_master, slave|
      slave.winsize = [20, 50, 500, 360]
      terminal = Termvas::Terminal.new(input: StringIO.new, output: slave, env: {})

      expect([terminal.size, terminal.cell_size]).to eq([[50, 20], [10, 18]])
    end
  end

  def run_command(*arguments, load_path: [], stdin_data: "", protocol: "blocks")
    env = { "TERMVAS_PROTOCOL" => protocol, "TERM_PROGRAM" => nil, "STY" => nil, "TMUX" => nil, "KITTY_WINDOW_ID" => nil, "TERM" => "xterm" }
    paths = [File.expand_path("../lib", __dir__), *load_path].map { |path| "-I#{path}" }
    Open3.capture3(env, Gem.ruby, *paths, File.expand_path("../exe/termvas", __dir__), *arguments, stdin_data: stdin_data, binmode: true)
  end

  it "views a photo upright" do
    skip "needs Tessel 0.4" unless Tessel::Image.method_defined?(:upright)

    Dir.mktmpdir do |directory|
      # A red and a blue pixel side by side, which the Exif data turns by 90 degrees.
      png = Tessel::PNG.encode(Tessel::Image.from_rgba(2, 1, [255, 0, 0, 255, 0, 0, 255, 255].pack("C*")))
      exif = "MM\0*".b + [8, 1, 0x112, 3, 1, 6, 0].pack("NnnnNnn")
      chunk = [exif.bytesize].pack("N") + "eXIf" + exif + [Zlib.crc32("eXIf".b + exif)].pack("N")
      path = File.join(directory, "photo.png")
      File.binwrite(path, png.byteslice(0, 33) + chunk + png.byteslice(33..))

      output, _, status = run_command("view", path)
      expect(status).to be_success
      expect(output.scan(/[34]8;2;[\d;]+m/).uniq.sort).to eq(["38;2;255;0;0m", "48;2;0;0;255m"])
    end
  end

  it "views a JPEG photo as large as its PNG version, upright and on its side" do
    skip "needs Tessel 0.6" unless Tessel.respond_to?(:size)

    Dir.mktmpdir do |directory|
      photo = Tessel::Image.new(400, 200, fill: "#3366cc")
      jpeg = Tessel::JPEG.encode(photo)
      exif = "Exif\0\0MM\0*".b + [8, 1, 0x112, 3, 1, 6, 0].pack("NnnnNnn")
      turned = jpeg.sub("\xFF\xD8".b) { "\xFF\xD8\xFF\xE1".b + [exif.bytesize + 2].pack("n") + exif }
      paths = { "a.jpg" => jpeg, "b.jpg" => turned, "a.png" => Tessel::PNG.encode(photo), "b.png" => Tessel::PNG.encode(photo.rotate(90)) }
      paths.each { |name, bytes| File.binwrite(File.join(directory, name), bytes) }
      [%w[--columns 30], %w[--grid 2 --columns 30]].each do |options|
        cells = at_once(paths.keys) { |name| [name, run_command("view", File.join(directory, name), *options).first.force_encoding("UTF-8").sub(/\A[ab]\.\w+ *$/, "").gsub(/\e\[[\d;]*m/, "")] }.to_h
        expect(cells["a.jpg"]).to eq(cells["a.png"])
        expect(cells["b.jpg"]).to eq(cells["b.png"])
        expect(cells["a.jpg"]).not_to eq(cells["b.jpg"])
      end
      cells = at_once(paths.keys) { |name| [name, run_command("play", File.join(directory, name)).first.gsub(/\e\[[\d;]*m/, "")] }.to_h
      expect(cells["a.jpg"]).to eq(cells["a.png"])
      expect(cells["b.jpg"]).to eq(cells["b.png"])
    end
  end

  it "plays the frames of a GIF or APNG file for their own time" do
    Dir.mktmpdir do |directory|
      File.write(File.join(directory, "flipbook.rb"), <<~RUBY)
        module Flipbook
          Error = Class.new(StandardError)
          Animation = Struct.new(:frames, :delays)
          def self.read_animation(_path, max_total_pixels:)
            colors = [[200, 0, 0, 255], [0, 200, 0, 255], [0, 0, 200, 255]]
            Animation.new(colors.map { |color| Tessel::Image.new(1, 2, fill: color) }, [Rational(1, 100), Rational(2, 5), Rational(1, 100)])
          end
        end
      RUBY
      gif = File.join(directory, "a.gif")
      apng = File.join(directory, "a.png")
      File.binwrite(gif, "GIF89a")
      File.binwrite(apng, "\x89PNG\r\n\x1a\n\0\0\0\x08acTL".b)

      [gif, apng].each do |path|
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        output, error, status = run_command("play", path, load_path: [directory])

        expect([error, status.success?]).to eq(["", true])
        expect(output.scan(/48;2;[\d;]+/)).to eq(["48;2;200;0;0", "48;2;0;200;0", "48;2;0;0;200"])
        expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be >= 0.42
      end
      expect(run_command("view", gif, load_path: [directory]).first.scan(/48;2;[\d;]+/)).to eq(["48;2;200;0;0"])
      File.write(File.join(directory, "flipbook.rb"), <<~RUBY)
        module Flipbook
          Error = Class.new(StandardError)
          def self.each_frame(_path)
            yield Tessel::Image.new(1, 2, fill: "#00c800")
            raise "read more than the first frame"
          end
        end
      RUBY
      expect(run_command("view", gif, load_path: [directory]).first.scan(/48;2;[\d;]+/)).to eq(["48;2;0;200;0"])
    end
  end

  it "plays a GIF with a Flipbook that does not report delays" do
    Dir.mktmpdir do |directory|
      File.write(File.join(directory, "flipbook.rb"), <<~RUBY)
        module Flipbook
          Error = Class.new(StandardError)
          def self.read(_path) = Array.new(2) { |index| Tessel::Image.new(1, 2, fill: [index * 90, 0, 0, 255]) }
        end
      RUBY
      gif = File.join(directory, "a.gif")
      apng = File.join(directory, "a.png")
      File.binwrite(gif, "GIF89a")
      File.binwrite(apng, "\x89PNG\r\n\x1a\n\0\0\0\x08acTL".b)

      expect(run_command("play", gif, "--fps", "100", load_path: [directory]).first.scan(/48;2;[\d;]+/)).to eq(["48;2;0;0;0", "48;2;90;0;0"])
      expect(run_command("play", apng, load_path: [directory])[1]).to eq("termvas: #{apng}: APNG files need a Flipbook newer than 0.4.1\n")
    end
  end

  it "views several images with their names, a folder, and standard input" do
    Dir.mktmpdir do |directory|
      red, blue = { "a.png" => [200, 0, 0], "b.png" => [0, 0, 200] }.map do |name, color|
        File.join(directory, name).tap { |path| Tessel::Image.new(1, 2, fill: [*color, 255]).write(path) }
      end
      shown = ->(output) { output.scan(%r{/\S+\.png$|48;2;[\d;]+}) }
      both = [red, "48;2;200;0;0", blue, "48;2;0;0;200"]

      expect(shown.call(run_command("view", red, blue).first)).to eq(both)
      expect(shown.call(run_command("view", directory).first)).to eq(both)
      expect(shown.call(run_command("view", red).first)).to eq(["48;2;200;0;0"])
      expect(shown.call(run_command("view", "-", stdin_data: File.binread(blue)).first)).to eq(["48;2;0;0;200"])
      expect(run_command("view", "-", stdin_data: "text")[1]).to start_with("termvas: ")
    end
  end

  it "takes the images of a folder in the order of their numbers" do
    Dir.mktmpdir do |directory|
      %w[f10.png f9.png F2.PNG .hidden.png].each { |name| File.binwrite(File.join(directory, name), Tessel::PNG.encode(Tessel::Image.new(1, 2))) }

      expect(run_command("view", directory).first.scan(/\w+\.png$/i)).to eq(%w[F2.PNG f9.png f10.png])
    end
  end

  it "views images with quadrants unless a protocol is chosen, in a grid at the same size" do
    Dir.mktmpdir do |directory|
      image = Tessel::Image.new(4, 4, fill: "#c80000")
      image.fill_rect(1, 1, 1, 1, "#0000c8")
      paths = %w[a.png b.png].map { |name| File.join(directory, name).tap { |path| image.write(path) } }
      shapes = ->(*arguments, **options) { run_command("view", *arguments, **options).first.force_encoding("UTF-8")[/\e8.*/m].delete("\r").gsub(/\e(?:\[[\d;]*[A-Za-z]|\d)/, "").lines.map(&:chomp).first(2) }

      expect(shapes.call(paths[0], protocol: nil)).to eq([" ▄  ", "    "])
      expect(shapes.call(paths[0], "--grid", "1", protocol: nil).map { |line| line[0, 4] }).to eq([" ▄  ", "    "])
      large = Tessel::Image.new(160, 8, fill: "#c80000")
      80.times { |x| large.fill_rect(x * 2 + 1, 0, 1, 8, "#0000c8") }
      large.write(paths[1])
      expect(shapes.call(paths[1], protocol: nil).first).to match(/\A(?:▌{80}|▐{80})\z/)
      expect(shapes.call(paths[1], "--grid", "2", protocol: nil).first).to match(/\A.{39} +\z/)
      expect(shapes.call(paths[1]).first).to eq(" " * 80)
      expect(shapes.call(paths[1], "--protocol", "blocks", protocol: nil).first).to eq(" " * 80)
    end
  end

  it "views images side by side with their names" do
    Dir.mktmpdir do |directory|
      { "a-long-name.png" => [40, 4, 200, 0, 0], "b.png" => [2, 2, 0, 200, 0], "\u65E5\u672C\u8A9E\u306E\u540D.png" => [1, 2, 0, 0, 200] }.each do |name, (width, height, *color)|
        Tessel::Image.new(width, height, fill: [*color, 255]).write(File.join(directory, name))
      end
      output, _, status = run_command("view", directory, "--grid", "2", "--columns", "20")
      expect(status).to be_success
      lines = output.force_encoding("UTF-8").lines.map(&:chomp)
      # The names are cut to the width of a column, in which these characters take two places.
      expect(lines[0]).to eq("a-long-na b.png")
      expect(lines[2]).to end_with("\u65E5\u672C\u8A9E\u306E")
      # The first image shrinks to 9 columns, a gap of one follows, and the second keeps its 2 pixels.
      cells = lines[2].scan(/(38|48);2;([\d;]+)m|([\u2580 ])/).slice_when { |_, (code)| code }.map { |(_, color), *shown| [color, shown.length] }
      expect(cells).to eq([["200;0;0", 0], ["0;0;0", 10], ["0;200;0", 2], ["0;0;0", 8]])

      expect(run_command("view", directory, "--grid", "0")[1]).to eq("termvas: grid must be positive\n")
      expect(run_command("view", directory, "--grid", "50", "--columns", "60")[1]).to eq("termvas: the terminal is too narrow for 50 images side by side\n")
      expect(run_command("play", directory, "--grid", "2")[1]).to include("invalid option")
    end
  end

  it "views a transparent image over the given background" do
    Dir.mktmpdir do |directory|
      path = File.join(directory, "clear.png")
      File.binwrite(path, Tessel::PNG.encode(Tessel::Image.new(1, 2, fill: [200, 0, 0, 0])))

      expect(run_command("view", path, "--background", "#ffcc00").first).to include("8;2;255;204;0m")
      expect(run_command("view", path, "--background", "whitish")[1]).to start_with("termvas: color must be")
    end
  end

  it "names Flipbook when it cannot play a GIF" do
    Dir.mktmpdir do |directory|
      File.write(File.join(directory, "flipbook.rb"), "raise LoadError, 'cannot load such file -- flipbook'")
      File.binwrite(File.join(directory, "a.gif"), "GIF89a")
      _, error, status = run_command("play", File.join(directory, "a.gif"), load_path: [directory])

      expect(status).not_to be_success
      expect(error).to eq("termvas: #{File.join(directory, "a.gif")}: GIF and APNG files need Flipbook; run `gem install flipbook`\n")
    end
  end

  it "explains files that it cannot show" do
    Dir.mktmpdir do |directory|
      missing = File.join(directory, "missing.png")

      expect(run_command("view", missing)[1]).to eq("termvas: No such file or directory - #{missing}\n")
      expect(run_command("view", directory)[1]).to eq("termvas: no images in #{directory}\n")

      broken, *images = %w[a.png b.png c.png].map { |name| File.join(directory, name) }
      File.write(broken, "text")
      images.each { |path| Tessel::Image.new(2, 2, fill: "#ff0000").write(path) }
      [[], %w[--grid 2], %w[--grid 1]].each do |options|
        output, error, status = run_command("view", directory, *options, "--protocol", "blocks")
        expect(images.map { |path| output.include?(File.basename(path)) }).to eq([true, true])
        expect([error, status.exitstatus]).to eq(["termvas: #{broken}: unknown image format\n", 1])
      end
      expect(run_command("view", "-", stdin_data: "text")[1]).to eq("termvas: standard input: unknown image format\n")
      expect(run_command("play", broken)[1]).to eq("termvas: #{broken}: unknown image format\n")
    end
  end

  it "prints its version" do
    expect(run_command("--version").first).to eq("#{Termvas::VERSION}\n")
    expect(run_command("-v")).to eq(run_command("--version"))
    expect(run_command("help")).to eq(run_command("--help"))
  end

  it "prints its usage" do
    root = File.expand_path("..", __dir__)
    usage = IO.popen([Gem.ruby, "-I#{root}/lib", "#{root}/exe/termvas", "--help"], &:read)

    expect(usage).to start_with("usage: termvas")
    expect(Process.last_status).to be_success
  end

  def spawn_backend(body)
    script = <<~RUBY
      require "termvas/rbgl"
      backend = Termvas::Backend.new(80, 80, protocol: :blocks, max_fps: nil)
      frames = [0, 255].map { |value| ([value, 0, 0, 255] * 6400).pack("C*") }
      #{body}
    RUBY
    PTY.spawn(Gem.ruby, "-I#{File.expand_path("../lib", __dir__)}", "-e", script) do |output, input, pid|
      Timeout.timeout(20) { yield output, input, pid }
    rescue Timeout::Error
      Process.kill(:KILL, pid)
      raise
    end
  end

  def drain(output)
    screen = "".b
    loop { screen << output.readpartial(4096) }
  rescue EOFError, Errno::EIO
    screen
  end

  it "puts back the terminal mode that it found" do
    PTY.open do |_master, slave|
      mode = -> { IO.popen(%w[stty -a], in: slave, &:read).split.reject { |flag| flag.end_with?("pendin") } }
      before = mode.call
      Termvas::Terminal.new(input: slave, output: StringIO.new).open.close

      expect(mode.call).to eq(before)
    end
  end

  it "restores the terminal when a signal interrupts a frame" do
    spawn_backend("frames.cycle { |frame| backend.set_pixels(frame) }") do |output, _input, pid|
      sleep 0.05 until output.wait_readable
      sleep 1
      Process.kill(:TERM, pid)
      expect(drain(output)).to end_with("\e[<u\e[0m\e[?25h\e[?1000l\e[?1003l\e[?1006l\e[?1049l".b)
      expect(Process.wait2(pid).last.exitstatus).to eq(143)
    end
  end

  it "leaves the terminal to the shell while playback is suspended" do
    root = File.expand_path("..", __dir__)
    Dir.mktmpdir do |directory|
      path = File.join(directory, "frame.png")
      File.binwrite(path, Tessel::PNG.encode(Tessel::Image.new(2, 2)))
      PTY.spawn({ "ENV" => nil, "TERM" => "dumb" }, "/bin/sh", "-i") do |output, input, pid|
        screen = "".b
        wait_for = ->(text) { screen << output.readpartial(4096) until screen.slice!(/.*?#{Regexp.escape(text.b)}/mn) }
        Timeout.timeout(20) do
          input.puts([Gem.ruby, "-I#{root}/lib", "#{root}/exe/termvas", "play", path, "--loop", "--protocol", "blocks"].join(" "))
          wait_for.call("\e[48;")
          input.write("\x1A")
          wait_for.call("\e[?1049l")
          input.puts("echo shell-$((40 + 2)); fg")
          ["shell-42", "\e[?1049h", "\e[2J", "\e[48;"].each(&wait_for)
          input.write("\e[122;5:3u\x03")
          wait_for.call("\e[?1049l")
          input.puts("echo status-$?")
          wait_for.call("status-0")
          input.puts("exit")
          drain(output)
        end
      ensure
        begin
          Process.kill(:KILL, pid)
        rescue Errno::ESRCH
          nil
        end
      end
    end
  end

  it "selects half blocks inside tmux unless a protocol is forced" do
    env = { "KITTY_WINDOW_ID" => "1" }

    expect(Termvas::Detector.protocol(env)).to eq(:kitty)
    expect(Termvas::Detector.protocol(env.merge("TMUX" => "/tmp/tmux,1,0"))).to eq(:blocks)
    expect(Termvas::Detector.protocol(env.merge("STY" => "1.ttys001"))).to eq(:blocks)
    expect(Termvas::Detector.protocol(env.merge("TMUX" => "/tmp/tmux,1,0", "TERMVAS_PROTOCOL" => "kitty"))).to eq(:kitty)
  end

  it "estimates cell pixels and accepts environment overrides" do
    terminal = Termvas::Terminal.new(env: { "TERMVAS_CELL_WIDTH" => "10", "TERMVAS_CELL_HEIGHT" => "20" })
    expect(terminal.cell_size).to eq([10, 20])
    expect(Termvas::Terminal.new(env: { "TERMVAS_CELL_WIDTH" => "0" }, input: StringIO.new).cell_size).to eq([8, 16])
  end

  it "uses the cell size that the terminal reports" do
    PTY.open do |_master, slave|
      slave.winsize = [20, 50, 500, 360]

      expect(Termvas::Terminal.new(input: slave, env: {}).cell_size).to eq([10, 18])
      expect(Termvas::Terminal.new(input: slave, env: { "TERMVAS_CELL_WIDTH" => "7" }).cell_size).to eq([7, 18])
    end
  end

  it "fits image protocols to the terminal area in pixels" do
    input = Struct.new(:winsize).new([5, 10])
    output = StringIO.new
    backend = Termvas::Backend.new(320, 64, protocol: :kitty, tmux: false, output: output, input: input, alt_screen: false)
    backend.set_pixels("\0".b * (320 * 64 * 4))

    expect(output.string).to include("s=80,v=16,")
  ensure
    backend&.close
  end

  it "enlarges small frames by a whole number" do
    size = lambda do |protocol, enlarge, width: 20, height: 9|
      input = Struct.new(:winsize).new([5, 10])
      backend = Termvas::Backend.new(width, height, protocol: protocol, tmux: false, output: StringIO.new, input: input, alt_screen: false, smooth: true, enlarge: enlarge)
      backend.set_pixels("\xFF".b * (width * height * 4))
      backend.instance_variable_get(:@previous_size)
    ensure
      backend&.close
    end

    # The terminal has 80 x 64 pixels above its last row, or 10 x 10 half blocks.
    expect(size.call(:kitty, true)).to eq([80, 36])
    expect(size.call(:kitty, 3)).to eq([60, 27])
    expect(size.call(:kitty, false)).to eq([20, 9])
    expect(size.call(:kitty, true, width: 160)).to eq([80, 4])
    expect(size.call(:blocks, true, width: 4, height: 3)).to eq([8, 6])
    [0, 1.5, "2"].each { |value| expect { size.call(:kitty, value) }.to raise_error(ArgumentError, /enlarge/) }
    expect { Termvas::Backend.new(1, 1, fit: :none, enlarge: true, output: StringIO.new, input: StringIO.new) }.to raise_error(ArgumentError, /enlarge/)
  end

  describe "quadrants" do
    # Returns the colors of the four pixels of each character, by row.
    def read_cells(output)
      front = back = nil
      output.dup.force_encoding("UTF-8").delete_prefix("\e[H").split("\r\n").map do |line|
        line.scan(/\e\[(\d+);2;([\d;]+)m|([^\e\[\dm;])/).filter_map do |place, color, shape|
          place == "38" ? front = color.split(";").map(&:to_i) : back = color.split(";").map(&:to_i) if color
          next unless shape

          Array.new(4) { |bit| " ▘▝▀▖▌▞▛▗▚▐▜▄▙▟█".index(shape)[bit] == 1 ? front : back }
        end
      end
    end

    it "shows every arrangement of two colors exactly" do
      red, blue = [200, 10, 20], [30, 40, 220]
      cells = Array.new(16) { |shape| Array.new(4) { |bit| shape[bit] == 1 ? red : blue } }
      pixels = [0, 2].flat_map { |half| cells.flat_map { |cell| cell[half, 2] } }.flat_map { |color| [*color, 255] }.pack("C*")
      output = Termvas::Encoders::Quadrants.encode(pixels, 32, 2, truecolor: true)
      expect(read_cells(output)).to eq([cells])
      expect(output.scan(/\e\[[34]8/).length).to be <= 5
      expect(Termvas::Encoders::Quadrants.encode(pixels, 32, 2, truecolor: false)).to match(/\e\[48;5;\d+m/)
      expect { Termvas::Encoders::Quadrants.encode(pixels, 64, 1) }.to raise_error(ArgumentError, /even/)
    end

    it "averages the pixels that share a color, and draws clear ones over the background" do
      encode = ->(*colors) { read_cells(Termvas::Encoders::Quadrants.encode(colors.flatten.pack("C*"), 2, 2, truecolor: true, background: [0, 0, 100])).flatten(1) }
      expect(encode.call([250, 0, 0, 255], [240, 0, 0, 255], [10, 0, 0, 255], [21, 9, 0, 255])).to eq([[[245, 0, 0], [245, 0, 0], [16, 5, 0], [16, 5, 0]]])
      expect(encode.call([200, 0, 0, 0], [0, 0, 0, 0], [200, 0, 0, 255], [200, 0, 0, 255])).to eq([[[0, 0, 100], [0, 0, 100], [200, 0, 0], [200, 0, 0]]])
    end

    it "sends only the characters that changed" do
      first = "\xFF".b * (6 * 4 * 4)
      second = first.dup.tap { |bytes| bytes[(6 * 3 + 5) * 4, 3] = "\0\0\0" }
      expect(Termvas::Encoders::Quadrants.encode(second, 6, 4, previous: first, truecolor: true)).to eq("\e[H\r\n\e[2C\e[38;2;255;255;255m\e[48;2;0;0;0m▛\e[0m\r\n")
      expect(Termvas::Encoders::Quadrants.encode(first, 6, 4, previous: first)).to eq("\e[H\r\n\r\n")
    end

    it "keeps the size of half blocks and maps the mouse to the pixels of the frame" do
      input = StringIO.new("\e[<0;3;2M")
      output = StringIO.new
      backend = Termvas::Backend.new(4, 4, protocol: :quadrants, output: output, input: input, alt_screen: false)
      backend.set_pixels(Array.new(16) { |index| [index * 10, 0, 0, 255] }.flatten.pack("C*"))
      expect(read_cells(output.string[/\e\[H.*/m].sub(/\e\[\?.*/m, "")).map(&:length)).to eq([4, 4])
      expect(backend.poll_events.map { |event| event.to_h.values_at(:type, :x, :y) }).to eq([[:mouse_press, 2.0, 2.0]])
    ensure
      backend&.close
    end
  end

  it "limits the size of a frame to a number of columns and rows" do
    size = lambda do |protocol, inline: false, **limits|
      input = Object.new.tap { |terminal| terminal.define_singleton_method(:winsize) { [20, 40] } }
      backend = Termvas::Backend.new(400, 400, protocol: protocol, tmux: false, output: StringIO.new, input: input, alt_screen: false, inline: inline, **limits)
      backend.set_pixels("\0" * 640_000)
      backend.instance_variable_get(:@previous_size)
    ensure
      backend&.close
    end

    cell_width, cell_height = Termvas::Terminal.new(input: StringIO.new, output: StringIO.new).cell_size
    expect([size.call(:blocks), size.call(:blocks, max_columns: 10), size.call(:blocks, max_rows: 4)]).to eq([[40, 40], [10, 10], [8, 8]])
    expect(size.call(:blocks, max_columns: 99, max_rows: 99)).to eq([40, 40])
    expect(size.call(:kitty, max_columns: 5)).to eq([5 * cell_width] * 2)
    [false, true].each { |inline| expect(size.call(:kitty, inline: inline, max_rows: 3)).to eq([3 * cell_height] * 2) }
    expect(size.call(:blocks, enlarge: true, max_rows: 4)).to eq([8, 8])
    [0, 1.5, "2"].each { |value| expect { size.call(:blocks, max_rows: value) }.to raise_error(ArgumentError, /max_rows must be/) }
    expect { size.call(:blocks, fit: :none, max_columns: 2) }.to raise_error(ArgumentError, /max_columns needs fit/)
  end

  it "limits the size of an image on the command line" do
    Dir.mktmpdir do |directory|
      path = File.join(directory, "wide.png")
      Tessel::Image.new(60, 60, fill: "#ff0000").write(path)

      expect(run_command("view", path, "--columns", "12").first.scan(/m( +)\e/).flatten).to eq([" " * 12] * 6)
      expect(run_command("view", path, "--rows", "3").first.scan(/m( +)\e/).flatten).to eq([" " * 6] * 3)
      expect(run_command("view", path, "--rows", "0")[1]).to eq("termvas: max_rows must be a positive integer\n")
    end
  end

  it "enlarges an image on the command line" do
    root = File.expand_path("..", __dir__)
    Dir.mktmpdir do |directory|
      path = File.join(directory, "icon.png")
      Tessel::Image.new(2, 2, fill: "#ff0000").write(path)
      env = { "COLUMNS" => "7", "LINES" => "24", "TERM_PROGRAM" => nil, "STY" => nil }
      output, = Open3.capture2(env, Gem.ruby, "-I#{root}/lib", "#{root}/exe/termvas", "view", path, "--enlarge", "--protocol", "blocks", stdin_data: "")

      expect(output.scan(/m( +)\e/).flatten).to eq([" " * 6] * 3)
    end
  end

  it "maps the mouse to framebuffer pixels when the frame is scaled" do
    { blocks: [40.0, 32.0], kitty: [50.0, 40.0] }.each do |protocol, position|
      input = Class.new do
        def initialize = @bytes = "\e[<0;6;3M\e[<0;11;3m"
        def winsize = [5, 10]
        def tty? = false
        def read_nonblock(_size, exception:) = @bytes.tap { @bytes = nil }
      end.new
      backend = Termvas::Backend.new(80, 80, protocol: protocol, output: StringIO.new, input: input, alt_screen: false)
      backend.set_pixels("\0".b * (80 * 80 * 4))
      press, release = backend.poll_events

      expect([press.type, press.x, press.y]).to eq([:mouse_press, *position])
      expect(release.type).to eq(:mouse_release)
      backend.close
    end
  end

  describe "mouse positions in pixels" do
    # Yields a backend that draws an 80x80 frame at half size, a method that types terminal input, and the output.
    def with_terminal(protocol: :kitty)
      PTY.open do |master, slave|
        slave.winsize = [6, 10, 80, 96]
        output = StringIO.new
        backend = Termvas::Backend.new(80, 160, protocol: protocol, tmux: false, output: output, input: slave, alt_screen: false)
        backend.set_pixels("\0".b * (80 * 160 * 4))
        type = lambda do |bytes|
          master.write(bytes)
          IO.select([slave], nil, nil, 5)
          backend.poll_events
        end
        yield backend, type, output
      ensure
        backend&.close
      end
    end

    it "turns them on when the terminal has them" do
      with_terminal do |backend, type, output|
        expect(backend.poll_events).to eq([])
        expect(output.string).to end_with("\e[?1016$p")
        expect(type.call("\e[<0;3;2M").first.to_h).to include(type: :mouse_press, x: 32.0, y: 32.0)

        expect(type.call("\e[?1016;2$y")).to eq([])
        expect(output.string).to end_with("\e[?1016h\e[?1016$p")
        events = type.call("\e[<35;2;1M\e[?1016;1$y\e[<32;12;8M\e[<32;13;8M")

        expect(events.map { |event| [event[:x], event[:y]] }).to eq([[16.0, 0.0], [22.0, 14.0], [24.0, 14.0]])
        expect(events.last.to_h.keys).to contain_exactly(:x, :y, :modifiers, :type, :button)
        backend.close
        expect(output.string).to include("\e[?1016l\e[?1000l")
      end
    end

    it "keeps cells when the terminal does not know the mode" do
      with_terminal do |backend, type, output|
        backend.poll_events
        expect(type.call("\e[?1016;0$y\e[<0;3;2M").first.to_h).to include(x: 32.0, y: 32.0)
        backend.close
        expect(output.string).not_to match(/1016[hl]/)
      end
    end

    it "does not ask for them with half blocks" do
      with_terminal(protocol: :blocks) do |backend, _type, output|
        backend.poll_events
        expect(output.string).not_to include("1016")
      end
    end

    it "reads negative positions and reports only releases outside the image" do
      parser = Termvas::InputParser.new
      expect(parser.feed("\e[<32;-")).to eq([])
      expect(parser.feed("5;3Mq").map { |event| event.values_at(:x, :y, :key) }).to eq([[-6, 2, nil], [nil, nil, :q]])

      with_terminal do |backend, type, _output|
        backend.poll_events
        events = type.call("\e[?1016;1$y\e[<32;-5;3M\e[<0;-5;3m")
        expect(events.map(&:type)).to eq([:mouse_release])
      end
    end
  end

  it "presents changed frames through an rbgl window" do
    output = StringIO.new
    backend = Termvas::Backend.new(1, 2, protocol: :blocks, max_fps: nil, output: output, input: StringIO.new, alt_screen: false)
    window = RBGL::GUI::Window.new(width: 1, height: 2, backend: backend)
    first = [255, 0, 0, 255, 0, 0, 255, 255].pack("C*")
    second = [0, 255, 0, 255, 0, 0, 255, 255].pack("C*")
    window.set_pixels(first)
    window.set_pixels(first)
    window.set_pixels(second)
    expect(output.string.scan("▀").length).to eq(2)
    expect(output.string).to include("38;2;0;255;0")
  ensure
    window&.close
  end

  it "dispatches input to rbgl window handlers" do
    backend = Termvas::Backend.new(4, 2, protocol: :blocks, output: StringIO.new, input: StringIO.new("a\e[<0;2;1M"), alt_screen: false)
    window = RBGL::GUI::Window.new(width: 4, height: 2, backend: backend)
    received = []
    window.on(:key_press) { |event| received << event.key }
    window.on(:mouse_press) { |event| received << event.button }
    window.step(0)

    expect(received).to eq([:a, 0])
  ensure
    window&.close
  end

  it "keeps Hash access on polled events" do
    backend = Termvas::Backend.new(1, 1, protocol: :blocks, output: StringIO.new, input: StringIO.new("a"), alt_screen: false)
    event = backend.poll_events.first

    expect(event[:type]).to eq(:key_press)
    expect(event.key?(:modifiers)).to be(false)
    expect(event.fetch(:char)).to eq("a")
    expect(event.to_h).to eq(type: :key_press, key: :a, char: "a")
  ensure
    backend&.close
  end

  it "keeps the framebuffer size when the terminal is resized" do
    backend = Termvas::Backend.new(8, 4, protocol: :blocks, output: StringIO.new, input: StringIO.new, alt_screen: false)
    window = RBGL::GUI::Window.new(width: 8, height: 4, backend: backend)
    backend.instance_variable_get(:@terminal).instance_variable_set(:@resized, true)

    expect(window.poll_events_raw).to eq([{ type: :resize, width: 8, height: 4, columns: 80, rows: 24 }])
    expect([window.width, window.height]).to eq([8, 4])
  ensure
    window&.close
  end

  it "quantizes arbitrary colors before Sixel encoding" do
    pixels = [200, 30, 40, 255].pack("C*")
    expect(Termvas::Encoders::Sixel.encode(pixels, 1, 1)).to include("@")
  end

  it "uses tessel for median cut Sixel quantization" do
    bytes = [255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 255, 255].pack("C*")
    output = Termvas::Encoders::Sixel.encode(bytes, 2, 2, quantize: :median_cut)

    expect(output).to include("#0;2;")
  end

  it "wraps Kitty output for tmux passthrough" do
    output = StringIO.new
    terminal = Termvas::Terminal.new(output: output, alt_screen: false, tmux: true)
    terminal.write("\e_Ga=T;payload\e\\")

    expect(output.string).to eq("\ePtmux;\e\e\e_Ga=T;payload\e\e\\\e\\")
  end

  it "wraps each Kitty chunk separately and leaves cursor movement to tmux" do
    output = StringIO.new
    Termvas::Terminal.new(output: output, alt_screen: false, tmux: true).write("\e[H\e_Gm=1;a\e\\\e_Gm=0;b\e\\")

    expect(output.string).to start_with("\e[H\ePtmux;")
    expect(output.string.scan("\ePtmux;").length).to eq(2)
  end

  it "repeats only the chunk flags in Kitty continuation chunks" do
    output = Termvas::Encoders::Kitty.encode(Random.new(1).bytes(64 * 64 * 4), 64, 64, id: 9)
    first, *rest = output.scan(/\e_G([^;]*);/).flatten

    expect(first).to eq("a=T,f=32,s=64,v=64,i=9,q=2,m=1,o=z")
    expect(rest.uniq).to eq(["q=2,m=1", "q=2,m=0"])
  end

  it "compresses Kitty frames more over SSH" do
    disc = Array.new(64) { |y| Array.new(64) { |x| [y * 3, (x - 32)**2 + (y - 32)**2 < 400 ? 200 : 40, 90, 255] } }
    bytes = disc.flatten.pack("C*")
    local, remote = [false, true].map do |over_ssh|
      Termvas::Encoders::Kitty.encode(bytes, 64, 64, remote: over_ssh).scan(/;([^\e]*)\e/).join.unpack1("m0")
    end

    expect(Zlib::Inflate.inflate(remote)).to eq(bytes)
    expect(remote.bytesize).to be < local.bytesize
    expect(Termvas::Detector.remote?("SSH_CONNECTION" => "192.0.2.1 50000 192.0.2.2 22")).to be(true)
    expect(Termvas::Detector.remote?({})).to be(false)
  end

  it "defines only the colors that a Sixel frame uses" do
    colors = [[255, 0, 0, 255], [0, 0, 255, 255]]
    output = Termvas::Encoders::Sixel.encode(colors.flatten.pack("C*"), 2, 1)
    defined = output.scan(/#(\d+);2;(\d+;\d+;\d+)/).to_h

    expect(defined.values).to contain_exactly("100;0;0", "0;0;100")
    expect(output.scan(/#(\d+)[^;\d]/).flatten).to match_array(defined.keys)
  end

  it "encodes only the Sixel bands that changed since the previous frame" do
    first = Array.new(18) { |y| [y * 10, 0, 0, 255] * 4 }
    second = first.dup.tap { |rows| rows[7] = [0, 0, 255, 255] * 4 }
    first, second = [first, second].map { |rows| rows.flatten.pack("C*") }
    bands = {}
    Termvas::Encoders::Sixel.encode(first, 4, 18, bands: bands)
    expected = Termvas::Encoders::Sixel.encode(second, 4, 18)

    expect(Termvas::Encoders::Sixel).to receive(:encode_band).once.and_call_original
    expect(Termvas::Encoders::Sixel.encode(second, 4, 18, bands: bands)).to eq(expected)
  end

  it "draws the same Sixel frame after the terminal size changed" do
    input = Struct.new(:winsize).new([2, 4])
    draw = lambda do |*sizes|
      output = StringIO.new
      backend = Termvas::Backend.new(64, 64, protocol: :sixel, max_fps: nil, output: output, input: input, alt_screen: false)
      sizes.each do |size|
        input.winsize = size
        output.truncate(0)
        output.rewind
        backend.set_pixels("\xFF".b * (64 * 64 * 4))
      end
      output.string[/\ePq.*?\e\\/m].tap { backend.close }
    end

    expect(draw.call([2, 4], [5, 8], [3, 4])).to eq(draw.call([3, 4]))
  end

  it "declares square pixels in Sixel output" do
    expect(Termvas::Encoders::Sixel.encode("\0".b * 24, 3, 2)).to start_with("\ePq\"1;1;3;2#0;2;")
  end

  it "draws every image-protocol frame at the top left" do
    %i[kitty sixel iterm2].each do |protocol|
      output = StringIO.new
      backend = Termvas::Backend.new(2, 2, protocol: protocol, max_fps: nil, tmux: false, output: output, input: StringIO.new, alt_screen: false)
      frames = [255, 0].map do |value|
        output.truncate(0)
        output.rewind
        backend.set_pixels([value].pack("C") * 16)
        output.string.dup
      end
      expect(frames).to all(start_with("\e[H"))
      backend.close
    end
  end

  it "fills the last terminal row without scrolling" do
    input = Struct.new(:winsize).new([2, 4])
    output = StringIO.new
    backend = Termvas::Backend.new(4, 4, protocol: :blocks, output: output, input: input, alt_screen: false)
    backend.set_pixels("\xFF".b * 64)
    expect(output.string.scan("\r\n").length).to eq(1)
    backend.close
    expect(output.string.scan("\r\n").length).to eq(2)
  end

  it "repaints the whole frame after a terminal resize" do
    output = StringIO.new
    backend = Termvas::Backend.new(2, 2, protocol: :blocks, max_fps: nil, output: output, input: StringIO.new, alt_screen: false)
    pixels = "\xFF".b * 16
    backend.set_pixels(pixels)
    backend.instance_variable_get(:@terminal).instance_variable_set(:@resized, true)
    backend.poll_events
    backend.set_pixels(pixels)

    expect(output.string.scan("  \e[0m").length).to eq(2)
    expect(output.string).to include("\e[2J")
  ensure
    backend&.close
  end

  it "redraws a still image when the terminal size changes or the program reuses its buffer" do
    input = Struct.new(:winsize).new([4, 8])
    output = StringIO.new
    backend = Termvas::Backend.new(16, 16, protocol: :blocks, max_fps: nil, output: output, input: input, alt_screen: false)
    pixels = "\xFF".b * 16 * 16 * 4
    draw = lambda do
      output.truncate(0)
      output.rewind
      backend.set_pixels(pixels)
      output.string.scan(/[▀▄ ]/).length
    end

    expect([draw.call, draw.call]).to eq([32, 0])
    input.winsize = [2, 4]
    expect([draw.call, draw.call]).to eq([8, 0])
    pixels.setbyte(0, 0)
    expect([draw.call, draw.call]).to eq([1, 0])
  ensure
    backend&.close
  end

  it "enables and restores SGR mouse tracking for TTY input" do
    input = StringIO.new
    raw = false
    input.define_singleton_method(:tty?) { true }
    input.define_singleton_method(:raw!) { raw = true }
    input.define_singleton_method(:cooked!) { raw = false }
    output = StringIO.new
    terminal = Termvas::Terminal.new(input: input, output: output, alt_screen: false)
    terminal.open.close

    expect(raw).to be(false)
    expect(output.string).to include("\e[?1000h\e[?1003h\e[?1006h")
    expect(output.string).to include("\e[?1000l\e[?1003l\e[?1006l")
  end

  it "restores the terminal when input requests close" do
    output = StringIO.new
    backend = Termvas::Backend.new(1, 1, protocol: :blocks, output: output, input: StringIO.new("\x03"), alt_screen: true)

    backend.poll_events
    backend.close

    expect(output.string).to include("\e[?1049l")
    expect(output.string.scan("\e[?1049l").length).to eq(1)
  end

  it "throttles changed frames when max_fps is set" do
    output = StringIO.new
    backend = Termvas::Backend.new(1, 1, protocol: :blocks, max_fps: 1, output: output, input: StringIO.new, alt_screen: false)
    red = [255, 0, 0, 255].pack("C4")
    blue = [0, 0, 255, 255].pack("C4")

    backend.set_pixels(red)
    first = output.string
    backend.set_pixels(blue)

    expect(output.string).to eq(first)
  ensure
    backend&.close
  end

  it "reports a pending terminal resize once" do
    output = StringIO.new
    backend = Termvas::Backend.new(8, 4, protocol: :blocks, output: output, input: StringIO.new, alt_screen: false)
    backend.instance_variable_get(:@terminal).instance_variable_set(:@resized, true)

    expect(backend.poll_events).to eq([{ type: :resize, width: 8, height: 4, columns: 80, rows: 24 }])
    expect(backend.poll_events).to eq([])
  ensure
    backend&.close
  end
end
